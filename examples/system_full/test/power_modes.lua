-- @project diag_bench.blobnet
-- @verifies SYS-REQ-PWR-004, SYS-REQ-PWR-020, SYS-REQ-PWR-026, SYS-REQ-PWR-027
-- The power master's modes on the wire (docs/vehicle-power.md): this script, as the tester, sends
-- the bench stand-in PowerInput (PowerInputFrame 0x113: a request in bits 0..7, a count in bits
-- 8..31) and reads the mode h735_node sends as PowerMode (0x110) on can_net (the mode in bits 0..7,
-- the reasons held in bits 8..15): the daily cycle, the after-run, an unlock during it, the
-- charging, remote and diagnostics reasons, who keeps each network awake, the wake record, the
-- programming handoff refused outside the parked modes, the nodes named for keeping a released
-- network awake, PowerStatus on eth_net, and a receiver that loses the power-mode frame.
-- The comfort time (60 s) is left to ecu/power's unit tests.
-- Bench only (h735_node flashed, can_net on the CANsub), so not in CI. diag_bench.blobnet's workshop
-- NM node keeps can_net awake, so PowerMode is on the wire in ParkedSleep too. No other tester may
-- address the nodes meanwhile: h755_node sends an NM frame with each answer, and past a release the
-- master names it.
--   make -C examples/system_full/nodes/h735_node flash SERIAL=<H735 sn>
--   BLOBLY_NET=/path/to/blobly_net; v -enable-globals \
--     run $BLOBLY_NET/cmd/script/run.v examples/system_full/test/power_modes.lua

local CH = "can_net"
local SLEEP, AWAKE, COMFORT, IGNITION, DRIVING = 0, 1, 2, 3, 4
local OPEN, LOCK, PUSH, PLUG, PULL, MOVE, STOP = 1, 2, 3, 4, 5, 6, 7
local AFTER_RUN_MS = 5000

-- a count the master has not taken: nonzero, different every run, counted up per request. The
-- master keeps the latest frame of its 20 ms period, so the next request waits out two of them.
local count = math.floor(now_ms()) % 0xFFFF00 + 1
local function request(r)
  count = count + 1
  bus.send_message(CH, "PowerInputFrame", { PowerInput = count * 256 + r })
  sleep_ms(50)
end
local function word()
  while bus.recv(CH, 0) do end
  local f = expect(CH, 0x110, 500)
  return decode(CH, f.id, f.data, f.ext).PowerMode
end
local function mode() return word() % 256 end
local CHARGING, REMOTE = 1, 2 -- a reason's bit, in bits 8..15 of the frame
local function reasons() return math.floor(word() / 256) % 256 end
-- waits about `ms` for the mode: a wait's bound, not a timing check
local function becomes(want, ms)
  local t0, m = now_ms(), nil
  repeat
    m = mode()
    if m == want then return end
  until now_ms() - t0 > ms
  check.equal(m, want, "PowerMode")
end
-- holds `want` for `ms`
local function stays(want, ms)
  local t0 = now_ms()
  repeat
    check.equal(mode(), want, "PowerMode")
  until now_ms() - t0 > ms
end
-- any mode to ParkedSleep, the charge plug out and the car standing
local function park()
  request(PULL)
  request(STOP)
  for _ = 1, 4 do
    local m = mode()
    if m == DRIVING then request(STOP); becomes(IGNITION, 500)
    elseif m == IGNITION then request(PUSH); becomes(COMFORT, 500)
    elseif m == COMFORT then request(LOCK); becomes(AWAKE, 500)
    end
  end
  becomes(SLEEP, AFTER_RUN_MS + 1000)
end

test("the daily cycle: unlock, start, drive, stop, ignition off, lock", function()
  park()
  request(OPEN); becomes(COMFORT, 500)
  request(PUSH); becomes(IGNITION, 500)
  request(MOVE); becomes(DRIVING, 500)
  request(STOP); becomes(IGNITION, 500)
  request(PUSH); becomes(COMFORT, 500)
  request(LOCK); becomes(AWAKE, 500)
end)

test("the after-run ends in ParkedSleep, and an unlock during it is Comfort", function()
  park()
  request(OPEN); becomes(COMFORT, 500)
  request(LOCK); becomes(AWAKE, 500)
  request(OPEN); becomes(COMFORT, 500)
  request(LOCK); becomes(AWAKE, 500)
  stays(AWAKE, AFTER_RUN_MS - 1500)
  becomes(SLEEP, 2500)
end)

test("a frame sent twice is one request", function()
  park()
  request(OPEN); becomes(COMFORT, 500)
  -- the same count again, as a start press: not taken
  bus.send_message(CH, "PowerInputFrame", { PowerInput = count * 256 + PUSH })
  stays(COMFORT, 500)
end)

test("the charge plug holds ParkedAwake until it is pulled", function()
  park()
  request(PLUG); becomes(AWAKE, 500)
  check.equal(reasons(), CHARGING, "the reasons in the frame")
  stays(AWAKE, AFTER_RUN_MS + 1500)
  request(PULL)
  check.equal(reasons(), 0, "the reasons in the frame")
  stays(AWAKE, AFTER_RUN_MS - 1500)
  becomes(SLEEP, 2500)
end)

test("a lock and a start press while driving change nothing", function()
  park()
  request(OPEN); becomes(COMFORT, 500)
  request(PUSH); becomes(IGNITION, 500)
  request(MOVE); becomes(DRIVING, 500)
  request(LOCK); stays(DRIVING, 300)
  request(PUSH); stays(DRIVING, 300)
  park()
end)

-- SYS-REQ-PWR-026: h735_node, h755_node and h723_node refuse the programming handoff (0x10 02) with
-- conditionsNotCorrect in Comfort, Ignition and Driving, its gates met (the extended session, and level
-- 1 at h735_node). Asked in no parked
-- mode, since there it is granted and the node resets into its bootloader. DoIP's diagnostic power
-- mode (0x4003), "not ready" there too, is not asked here: blobly_net's scripts send no 0x4003
-- (requirements/verifications.toml, doip-power-mode-on-target-system-full).
test("the programming handoff is refused outside the parked modes", function()
  park()
  local testers = {}
  local function refused()
    sleep_ms(200) -- a mode frame, and the 50 ms handler that reads it
    for _, d in ipairs(testers) do
      check.nrc(0x22, function() d:raw("\x10\x02") end)
    end
  end
  local ok, err = pcall(function()
    request(OPEN); becomes(COMFORT, 500)
    testers[1] = uds.open("h735_node_ip")
    testers[2] = uds.open(CH, { tx = 0x7B0, rx = 0x7B8 })          -- h755_node
    testers[3] = uds.open("canfd_net", { tx = 0x7C0, rx = 0x7C8 }) -- h723_node
    for _, d in ipairs(testers) do
      d:session(0x03)
      d:keep_alive(2000)
    end
    testers[1]:security_access(1)
    refused()
    request(PUSH); becomes(IGNITION, 500); refused()
    request(MOVE); becomes(DRIVING, 500); refused()
  end)
  for _, d in ipairs(testers) do
    pcall(function() d:keep_alive(0) end)
    pcall(function() d:session(0x01) end)
    pcall(function() d:close() end)
  end
  park()
  if not ok then error(err, 0) end
end)

-- The wake record (DID 0x0110 at h735_node, read over DoIP on eth_net in the default session, which wakes
-- nothing): the master's last four wakes, newest first, two bytes each — the networks woken (bit 4
-- can_net, bit 5 canfd_net) and the source, then the active waker's NM node id.
local COMPUTE, EDGE = 1, 2
local W_ACCESS, W_REMOTE, W_CHARGING = 2, 3, 6
local H735_NODE_NID, MP257_NODE_NID = 0x11, 0x14
-- the newest record, as a 16-bit value: the networks and the source in the high byte, the waker low
local function newest_record()
  local g = uds.open("h735_node_ip")
  local ok, d = pcall(function() return g:read_did(0x0110) end)
  pcall(function() g:close() end)
  if not ok then error(d, 0) end
  check.equal(#d, 8, "the wake record's size (is h735_node's image current?)")
  return d:byte(1) * 256 + d:byte(2)
end
local function newest_wake(nets, source, waker, what)
  local r = newest_record()
  local hi, lo = r // 256, r % 256
  check.equal(string.format("nets %d, source %d, waker 0x%02X", hi // 16, hi % 16, lo),
    string.format("nets %d, source %d, waker 0x%02X", nets, source, waker), "the newest wake: " .. what)
end

-- Tables B and C by who sends NM frames: the bench's workshop node lets both networks go, so the
-- ECUs alone keep the car awake, and takes them again at the end. A node that stops requesting
-- leaves the listener's keepers its NM timeout later, which KEEPERS_MS allows for.
local KEEPERS_MS = 5000
-- the workshop node lets both networks go once the listener has heard them awake, so a reading
-- from before the workshop's last request is not taken for the networks asleep
local function let_go()
  nm.expect_state(CH, "awake", KEEPERS_MS); nm.expect_state("canfd_net", "awake", KEEPERS_MS)
  nm.release(CH); nm.release("canfd_net")
  nm.expect_asleep(CH, 5000); nm.expect_asleep("canfd_net", 5000)
end
test("each network is kept awake by the nodes the mode and the reason name", function()
  park()
  nm.listen(CH); nm.listen("canfd_net")
  local ok, err = pcall(function()
    let_go()
    -- the charge plug: the master wakes can_net and h755_node holds it from then; canfd_net sleeps on
    request(PLUG)
    nm.expect_state(CH, "awake", KEEPERS_MS, { "h755_node" })
    newest_wake(COMPUTE, W_CHARGING, H735_NODE_NID, "the charge plug")
    check.equal(nm.reading("canfd_net", 300).state, "asleep", "canfd_net while charging")
    -- the plug out: the after-run keeps can_net, which is awake, and wakes no other
    request(PULL)
    nm.expect_state(CH, "awake", KEEPERS_MS, { "h735_node" })
    check.equal(nm.reading("canfd_net", 300).state, "asleep", "canfd_net in the after-run")
    nm.expect_asleep(CH, AFTER_RUN_MS + 4000)
    -- Comfort: the master on both, the access node on canfd_net
    request(OPEN)
    nm.expect_state(CH, "awake", KEEPERS_MS, { "h735_node" })
    nm.expect_state("canfd_net", "awake", KEEPERS_MS, { "h735_node", "h723_node" })
    newest_wake(COMPUTE | EDGE, W_ACCESS, H735_NODE_NID, "an unlock")
    -- Ignition: the powertrain node too
    request(PUSH)
    nm.expect_state(CH, "awake", KEEPERS_MS, { "h735_node", "h755_node" })
    -- ignition off and a lock: the after-run keeps both, then both sleep
    request(PUSH); request(LOCK)
    nm.expect_state(CH, "awake", KEEPERS_MS, { "h735_node" })
    nm.expect_state("canfd_net", "awake", KEEPERS_MS, { "h735_node" })
    nm.expect_asleep(CH, AFTER_RUN_MS + 4000); nm.expect_asleep("canfd_net", 4000)
  end)
  pcall(nm.request, CH); pcall(nm.request, "canfd_net")
  if not ok then error(err, 0) end
end)

-- Table C's remote reason: this script stands in for the connected unit, NM node 0x14 (mp257_node), and
-- sends its NM frame (0x514: the NID, then the control bit vector, with the active wake-up bit as
-- the node that woke can_net) every 500 ms. While it requests
-- can_net the master holds ParkedAwake with the remote reason and wakes nothing; the reason ends on
-- the ready-to-sleep bit, or on the NM timeout once the frame stops, and the after-run follows.
local MP257_NODE_ASKS, MP257_NODE_READY = "\20\16\0\0\0\0\0\0", "\20\24\0\0\0\0\0\0"
test("the connected unit's request holds ParkedAwake for the remote reason", function()
  park()
  nm.listen(CH); nm.listen("canfd_net")
  local mp257_node
  local ok, err = pcall(function()
    let_go()
    -- ended by the ready-to-sleep bit
    mp257_node = bus.send_cyclic(CH, 0x514, MP257_NODE_ASKS, 500)
    nm.expect_state(CH, "awake", KEEPERS_MS, { "mp257_node" })
    becomes(AWAKE, 500)
    check.equal(reasons(), REMOTE, "the reasons in the frame")
    check.equal(nm.reading("canfd_net", 300).state, "asleep", "canfd_net for the remote reason")
    newest_wake(COMPUTE, W_REMOTE, MP257_NODE_NID, "the connected unit's NM frame")
    stays(AWAKE, AFTER_RUN_MS + 1500)
    mp257_node:update(MP257_NODE_READY)
    nm.expect_state(CH, "awake", KEEPERS_MS, { "h735_node" })
    check.equal(reasons(), 0, "the reasons in the frame")
    mp257_node:stop(); mp257_node = nil
    nm.expect_asleep(CH, AFTER_RUN_MS + 4000)
    check.equal(nm.reading("canfd_net", 300).state, "asleep", "canfd_net in the after-run")
    -- ended by silence: the after-run's keep holds can_net as its NM times out
    mp257_node = bus.send_cyclic(CH, 0x514, MP257_NODE_ASKS, 500)
    nm.expect_state(CH, "awake", KEEPERS_MS, { "mp257_node" })
    becomes(AWAKE, 500)
    check.equal(reasons(), REMOTE, "the reasons in the frame")
    mp257_node:stop(); mp257_node = nil
    nm.expect_state(CH, "awake", KEEPERS_MS, { "h735_node" })
    check.equal(reasons(), 0, "the reasons in the frame")
    nm.expect_asleep(CH, AFTER_RUN_MS + 4000)
  end)
  if mp257_node then pcall(function() mp257_node:stop() end) end
  pcall(nm.request, CH); pcall(nm.request, "canfd_net")
  if not ok then error(err, 0) end
end)

-- Table C's diagnostics reason: a DoIP tester (this script, on eth_net) holds h735_node in its extended
-- session, kept alive with tester present. h735_node's diagnostic hold wakes can_net and keeps it up,
-- and the master holds ParkedAwake with the diagnostics reason, requesting nothing for it; the
-- session's end ends the reason, and the after-run follows.
local DIAGNOSTICS = 4
test("a diagnostic session at the master holds ParkedAwake for the diagnostics reason", function()
  park()
  nm.listen(CH); nm.listen("canfd_net")
  local g
  local ok, err = pcall(function()
    let_go()
    g = uds.open("h735_node_ip")
    g:session(0x03)
    g:keep_alive(2000)
    nm.expect_state(CH, "awake", KEEPERS_MS, { "h735_node" })
    becomes(AWAKE, 500)
    check.equal(reasons(), DIAGNOSTICS, "the reasons in the frame")
    check.equal(nm.reading("canfd_net", 300).state, "asleep", "canfd_net for a session at the master")
    stays(AWAKE, AFTER_RUN_MS + 1500)
    check.equal(reasons(), DIAGNOSTICS, "the reasons in the frame")
    g:keep_alive(0)
    g:session(0x01)
    sleep_ms(300)
    check.equal(reasons(), 0, "the reasons in the frame")
    stays(AWAKE, AFTER_RUN_MS - 1500)
    nm.expect_asleep(CH, AFTER_RUN_MS + 4000)
  end)
  if g then
    pcall(function() g:keep_alive(0) end)
    pcall(function() g:session(0x01) end)
    pcall(function() g:close() end)
  end
  pcall(nm.request, CH); pcall(nm.request, "canfd_net")
  if not ok then error(err, 0) end
end)

-- SYS-REQ-PWR-020: the nodes still requesting a network the master released are named at DID
-- 0x0111 (can_net) and 0x0112 (canfd_net) once the release is older than the sleep bound (4350 ms), a
-- bit per NM node id, read as a big-endian u64; the judgment ends once nobody requests the network,
-- within the bound (naming nobody) or past it.
-- First a release the ECUs alone follow, which names nobody; then the workshop node (NID 0x3F)
-- wakes both networks after that judgment, and is not named, and holds them through the next
-- release, and is named, on both: not yet 3650 ms after ParkedSleep was seen (past the NM timings,
-- 3350 ms, short of the bound), and within 2 s after. The names stay through the next unlock. h735_node's own request past a release (its shell's nm req) names h735_node. Read in the
-- default session, so the read holds nothing.
local BOUND_MS = 4350 -- h735_node's sig.nm_sleep_ms (200 + 3000 + 150) and 1000 ms: a copy for the bench
local WORKSHOP, NOBODY = "80 00 00 00 00 00 00 00", "00 00 00 00 00 00 00 00"
local WORKSHOP_AND_H735 = "80 00 00 00 00 02 00 00" -- 0x3F and 0x11
-- a command to h735_node's CAN shell on can_net (0x7F4, its answer ISO-TP on 0x7F5, our flow control
-- on 0x7F6: test/shell_h735_node.lua)
local function shell(cmd)
  local tp = isotp.open(CH, { tx = 0x7F6, rx = 0x7F5 })
  local ok, r = pcall(function() bus.send(CH, 0x7F4, cmd); return tp:recv(1500) end)
  tp:close()
  if not ok then error(r, 0) end
  check.truthy(r ~= nil, "h735_node's shell answered " .. cmd)
end
local function hex(d)
  return (d:gsub(".", function(ch) return string.format("%02X ", ch:byte()) end)):sub(1, -2)
end
-- both networks' keepers, read at `at` (now_ms) or now on a connection opened before
local function keepers(at)
  local g = uds.open("h735_node_ip")
  local ok, c, e = pcall(function()
    if at then sleep_ms(math.max(0, at - now_ms())) end
    return g:read_did(0x0111), g:read_did(0x0112)
  end)
  pcall(function() g:close() end)
  if not ok then error(c, 0) end
  return hex(c) .. " / " .. hex(e)
end
local function both(k) return k .. " / " .. k end
-- waits about `ms` for both networks' keepers to read `want`
local function keepers_become(want, ms, what)
  local t0, k = now_ms(), nil
  repeat
    k = keepers()
    if k == both(want) then return end
    sleep_ms(250)
  until now_ms() - t0 > ms
  check.equal(k, both(want), "the keepers of can_net / canfd_net: " .. what)
end
test("a node that keeps a network awake past the sleep bound is named", function()
  park()
  nm.listen(CH); nm.listen("canfd_net")
  local ok, err = pcall(function()
    let_go()
    request(OPEN); becomes(COMFORT, 500)
    request(LOCK)
    local locked = now_ms()
    nm.expect_asleep(CH, AFTER_RUN_MS + 4000); nm.expect_asleep("canfd_net", 4000)
    -- the networks sleep before the bound has passed: wait out the release and the bound
    sleep_ms(math.max(0, locked + AFTER_RUN_MS + BOUND_MS + 500 - now_ms()))
    check.equal(keepers(), both(NOBODY), "the keepers of a release the ECUs follow")
    -- woken after the judgment: not named
    nm.request(CH); nm.request("canfd_net")
    nm.expect_state(CH, "awake", KEEPERS_MS); nm.expect_state("canfd_net", "awake", KEEPERS_MS)
    check.equal(keepers(), both(NOBODY), "the keepers once the workshop node woke both")
    -- held through the next release: named once the bound has passed
    request(OPEN); becomes(COMFORT, 500)
    request(LOCK); becomes(AWAKE, 500); becomes(SLEEP, AFTER_RUN_MS + 1000)
    local released = now_ms()
    check.equal(keepers(released + BOUND_MS - 700), both(NOBODY), "the keepers short of the bound")
    keepers_become(WORKSHOP, 2000, "the workshop node")
    request(OPEN); becomes(COMFORT, 500)
    check.equal(keepers(), both(WORKSHOP), "the keepers in Comfort")
    -- the master's own request past the release (the shell's nm req, on both networks): named too
    shell("nm req")
    request(LOCK); becomes(AWAKE, 500); becomes(SLEEP, AFTER_RUN_MS + 1000)
    keepers_become(WORKSHOP_AND_H735, BOUND_MS + 2000, "the workshop node and h735_node")
  end)
  pcall(shell, "nm rel")
  pcall(nm.request, CH); pcall(nm.request, "canfd_net")
  if not ok then error(err, 0) end
end)

-- PowerStatus on eth_net (system.toml PowerStatusEvent 0x8021, each second and on a change), heard in
-- the multicast group h735_node sends it to: `compute` u32 LE @0 and `edge` u32 LE @5 (the nodes requesting each network,
-- bit n NM node n), demand @4, keep @9 (bit 0 can_net, bit 1 canfd_net), mode @10, reasons @11, the
-- newest wake record u16 LE @12 (test/eth_net_layout_test.v pins them, and the group). The group is joined on the interface that
-- holds the tester's address (sysgen's gen-net.env). A WSL bench hears it only once the firewall lets
-- its port in: the rule is in system_full.blobnet.
local STATUS_GROUP, STATUS_PORT = "239.77.0.1", 30490
local function status_group()
  local net = dofile((debug.getinfo(1, "S").source:match("^@(.*)[/\\]") or ".") .. "/net_env.lua")
  assert(net.TESTER_NODE_ADDR, "no TESTER_NODE_ADDR in gen-net.env, regenerate it: make -C examples/system_full gen")
  return { port = STATUS_PORT, group = STATUS_GROUP, group_iface = net.TESTER_NODE_ADDR }
end
local function status_of(p)
  local b = { string.byte(p, 1, 14) }
  local function u32(i) return b[i] + b[i + 1] * 256 + b[i + 2] * 65536 + b[i + 3] * 16777216 end
  return { compute = u32(1), demand = b[5], edge = u32(6), keep = b[10], mode = b[11], reasons = b[12],
    wake = b[13] + b[14] * 256 }
end
-- the first PowerStatus within about `ms` that `want` accepts
local function status_until(want, ms, what)
  local group, t0, last, size = status_group(), now_ms(), nil, nil
  repeat
    local heard = someip.listen(1200, group)
    for _, m in ipairs(heard) do
      if m.method == 0x8021 and #m.payload ~= 14 then size = #m.payload end
      if m.method == 0x8021 and #m.payload == 14 then
        last = status_of(m.payload)
        if want(last) then return last end
      end
    end
  until now_ms() - t0 > ms
  check.truthy(false, "PowerStatus never showed " .. what .. (last and string.format(
    " (last: mode %d, reasons %d, demand %d, keep %d, can_net 0x%X, canfd_net 0x%X, wake 0x%04X)", last.mode,
    last.reasons, last.demand, last.keep, last.compute, last.edge, last.wake) or size and string.format(
    " (heard a %d-byte PowerStatus, not 14: is h735_node's image current?)", size) or " (none heard)"))
end
local H755_NODE_NID, H723_NODE_NID = 0x12, 0x13
test("PowerStatus on eth_net says the mode, the master's demand, who requests each network and the last wake", function()
  park()
  local s = status_until(function(t) return t.mode == SLEEP end, 3000, "ParkedSleep")
  check.equal(s.demand, 0, "the demand in ParkedSleep")
  check.equal(s.keep, 0, "the keep in ParkedSleep")
  request(OPEN); becomes(COMFORT, 500)
  -- Comfort: the access node (h723_node) requests canfd_net
  s = status_until(function(t) return t.mode == COMFORT and t.edge & (1 << H723_NODE_NID) ~= 0 end,
    KEEPERS_MS, "h723_node requesting canfd_net in Comfort")
  check.equal(s.demand, 3, "the demand in Comfort: both networks")
  -- Ignition: the powertrain node (h755_node) requests can_net
  request(PUSH); becomes(IGNITION, 500)
  status_until(function(t) return t.mode == IGNITION and t.compute & (1 << H755_NODE_NID) ~= 0 end,
    KEEPERS_MS, "h755_node requesting can_net in Ignition")
  -- ignition off and a lock: the after-run keeps both networks and requests none
  request(PUSH); request(LOCK); becomes(AWAKE, 500)
  s = status_until(function(t) return t.mode == AWAKE end, 3000, "the after-run")
  check.equal(s.demand, 0, "the demand in the after-run")
  check.equal(s.keep, 3, "the keep in the after-run: both networks")
  check.equal(s.reasons, 0, "the reasons in the after-run")
  -- nothing wakes in the after-run, so the status's wake is the record's newest
  check.equal(string.format("0x%04X", s.wake), string.format("0x%04X", newest_record()),
    "PowerStatus's wake against DID 0x0110")
  check.truthy(s.wake ~= 0, "a wake since power-on")
  becomes(SLEEP, AFTER_RUN_MS + 1000)
end)

-- SYS-REQ-PWR-027 (Q7): a receiver judges the power-mode frame by a 300 ms deadline, and past it
-- stops requesting its network by the mode. The master is halted in Ignition, so its power-mode
-- frames and its NM frames stop together: h755_node and h723_node stop requesting at the deadline, and
-- with the workshop node released nobody requests either network, so both sleep by NM's own
-- timers. A receiver that kept requesting by its last mode would hold them awake for ever.
-- Runs only when BLOB_H735_NODE_HALT names a command that halts h735_node's core (openocd's `halt`
-- through the H735's ST-Link, say) and BLOB_H735_NODE_RESET one that resets it
-- (st-flash --serial <H735 sn> reset). It runs last: after the reset, h735_node answers on eth_net only
-- once its ARP query for the tester is answered, which on a WSL bench takes seconds.
test("a receiver that loses the power-mode frame stops requesting its network", function()
  local halt, reset = os.getenv("BLOB_H735_NODE_HALT"), os.getenv("BLOB_H735_NODE_RESET")
  if halt == nil or halt == "" or reset == nil or reset == "" then
    log("skipped: set BLOB_H735_NODE_HALT and BLOB_H735_NODE_RESET to commands that halt and reset h735_node")
    return
  end
  park()
  nm.listen(CH); nm.listen("canfd_net")
  -- once the halt command has run, the reset runs too, whatever either says
  local halting, reset_ok = false, true
  local ok, err = pcall(function()
    let_go()
    request(OPEN); becomes(COMFORT, 500)
    request(PUSH); becomes(IGNITION, 500)
    nm.expect_state(CH, "awake", KEEPERS_MS, { "h735_node", "h755_node" })
    nm.expect_state("canfd_net", "awake", KEEPERS_MS, { "h735_node", "h723_node" })
    halting = true
    check.truthy(os.execute(halt), "the halt command failed: " .. halt)
    -- the deadline, then NM's timeout and wait-sleep from the last NM frame, and a margin
    nm.expect_asleep(CH, 5000); nm.expect_asleep("canfd_net", 5000)
  end)
  if halting then
    reset_ok = os.execute(reset)
    sleep_ms(2000) -- h735_node boots and sends the mode it kept
  end
  pcall(nm.request, CH); pcall(nm.request, "canfd_net")
  if not ok then error(err, 0) end
  check.truthy(reset_ok, "the reset command failed, h735_node may be halted: " .. reset)
  -- reset in Ignition, h735_node keeps it (SYS-REQ-PWR-004, Q15); the bench is left parked either way
  local kept, why = pcall(becomes, IGNITION, 500)
  local parked, perr = pcall(park)
  if not kept then error(why, 0) end
  if not parked then error(perr, 0) end
end)
