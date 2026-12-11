-- Bench suite for telem's E2E-protected SOME/IP receive path (REQ-E2E-002 on eth, emb #299), driven
-- by blobly_net over the LAN — telem (the NUCLEO-H723) at TELEM_ADDR, this host at the bench
-- tester's endpoint TESTER_ADDR:TESTER_PORT, telem's peer (it accepts and answers only that
-- endpoint). The addresses are sysgen's gen-net.env beside system.toml — the last generation's
-- (the segment subnet, or BLOB_NET_SUBNET), which the flashed images must match; `make -C
-- examples/system_full gen` writes it:
--
--   BLOBLY_NET=/path/to/blobly_net; v -enable-globals \
--     run $BLOBLY_NET/cmd/script/run.v examples/system_full/test/telem_e2e.lua
--
-- Give the board ~15 s after a flash or reset: NetX and the PHY link come up first, and a run
-- before that hears nothing at all. The first leg SENDS before anything listens, which a WSL
-- bench needs: the Windows firewall drops an unsolicited inbound datagram until the host has
-- sent to that endpoint once.
--
-- The wire is system.toml's tel segment. BenchCmdSafe 0x8011: level@0, counter@1, CRC@2, Data ID
-- 0x22, AUTOSAR E2E Profile 1, 500 ms timeout. BenchSafeStatus 0x8005 carries back
-- { level@0, missed@1 (u16 LE), verdict@3 }: verdict 1 ok, 2 timeout, 3 integrity; missed = the
-- frames the E2E sequence showed missing.
local function net_env()
  local dir = (debug.getinfo(1, "S").source:match("^@(.*)[/\\]") or ".") .. "/.."
  local f = assert(io.open(dir .. "/gen-net.env"),
    "no gen-net.env beside system.toml — run: make -C examples/system_full gen")
  local env = {}
  for line in f:lines() do
    local k, v = line:match("^([%w_]+)=(.*)$")
    if k then env[k] = v end
  end
  f:close()
  return env
end
local net = net_env()
local to = assert(net.TELEM_ADDR, "no TELEM_ADDR in gen-net.env, regenerate it: make -C examples/system_full gen") .. ":" .. net.TELEM_PORT
local ctr = 0
local function safe(level, corrupt, skip)
  ctr = (ctr + 1 + (skip or 0)) % 15
  local f = e2e.p01_protect(string.char(level, 0, 0), 0x22, 2, 1, ctr)
  if corrupt then f = f:sub(1, 2) .. string.char(string.byte(f, 3) ~ 0xFF) end
  return { service = 0x0100, method = 0x8011, payload = f }
end
-- the newest BenchSafeStatus heard so far: an event-mode frame is sent only on CHANGE, so a
-- window after an unchanged status hears nothing new
local cur_lvl, cur_st, cur_lost
local function note(heard)
  for _, m in ipairs(heard) do
    if m.method == 0x8005 then
      cur_lvl, cur_st = string.byte(m.payload, 1), string.byte(m.payload, 4)
      cur_lost = string.byte(m.payload, 2) + 256 * string.byte(m.payload, 3)
    end
  end
end
local function status_after(msgs, window)
  if msgs then
    note(someip.send(to, msgs, { window_ms = window }))
  else
    note(someip.listen(window, { port = tonumber(net.TESTER_PORT) })) -- silence: send nothing, just hear
  end
  return cur_lvl, cur_st
end

test("a protected command reads ok", function()
  local lvl, st
  for _ = 1, 5 do lvl, st = status_after(safe(42), 150) end
  check.equal(st, 1, "status"); check.equal(lvl, 42, "level")
end)

test("a silent sender reads timeout, its value withheld", function()
  local lvl, st = status_after(nil, 900) -- nothing sent for 900 ms > the 500 ms timeout
  check.equal(st, 2, "status"); check.equal(lvl, 0, "the stale level was withheld")
end)

test("a corrupt frame reads integrity, and a good one ok again", function()
  local _, st = status_after(safe(42, true), 300)
  check.equal(st, 3, "status after a corrupt frame")
  local lvl, st2 = status_after(safe(77), 300)
  check.equal(st2, 1, "status after a good frame"); check.equal(lvl, 77)
end)

test("a counter gap is reported as lost frames, the value still ok", function()
  status_after(safe(50), 300)
  local before = cur_lost
  local lvl, st = status_after(safe(51, false, 3), 300) -- three frames missing from the sequence
  check.equal(st, 1, "a lost frame is usable"); check.equal(lvl, 51)
  check.equal(cur_lost - before, 3, "lost frames counted")
end)
