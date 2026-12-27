-- @project diag_bench.blobnet
-- The domain node's CAN shell on compute (nodes/domain/ecu.toml [shell]): each command a raw frame on
-- 0x7F0, its answer ISO-TP on 0x7F1, our flow control on 0x7F2. `bulkperf` has the CM4 fill blocks one
-- after another for 0.2 s, twice as long as the watchdog lets a thread of either core be silent there
-- (docs/watchdog.md), so the node must still be up afterwards.
-- On the bench (the flashed board on the CANsub; both banks flashed from one build, as xcore_domain.lua
-- says), and in CI on the PC: `make -C examples/system_full/nodes/domain linux`.

local CH = "compute"

local function shell(cmd, ms)
  local tp = isotp.open(CH, { tx = 0x7F2, rx = 0x7F1 })
  bus.send(CH, 0x7F0, cmd)
  local r = tp:recv(ms or 1500)
  tp:close()
  check.truthy(r ~= nil, cmd .. " answered")
  return r
end
-- seconds since the node started
local function uptime()
  local r = shell("uptime")
  local m, sec = r:match("up (%d+)m (%d+)s")
  check.truthy(m ~= nil, "uptime answered: " .. r)
  return tonumber(m) * 60 + tonumber(sec)
end

test("shell: the built-in commands answer", function()
  -- a piece of each answer, matched as plain text
  for cmd, want in pairs({ help = "bulkperf", ps = "detail", watch = "(core 1)" }) do
    local r = shell(cmd)
    log("> " .. cmd .. "\n" .. r)
    check.truthy(r:find(want, 1, true) ~= nil, cmd .. " answered: " .. r)
  end
end)

test("shell: bulkperf bursts for 0.2 s, and the node stays up", function()
  local before, t0 = uptime(), now_ms()
  for _ = 1, 3 do
    local r = shell("bulkperf", 3000)
    log("> bulkperf\n" .. r)
    check.truthy((tonumber(r:match("(%d+) blk in")) or 0) > 0, "blocks went through: " .. r)
  end
  sleep_ms(1500) -- long enough that a node that restarted would show it
  local after, passed = uptime(), (now_ms() - t0) / 1000
  check.truthy(after >= before + math.floor(passed) - 1,
    string.format("up %d s, and %.1f s later up %d s: it did not restart", before, passed, after))
end)
