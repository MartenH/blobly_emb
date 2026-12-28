-- @project s32k358_threadx.blobnet
-- examples/s32k358_threadx on the FRDM-A-S32K358, from its J15 bus: the CpuLoad cadence, CM7_2's
-- three signals (which CM7_0 sends), one of them the turns made over CM7_2's own bus, the diagnostic server (ecu.toml [isotp]: request 0x7C0, response
-- 0x7C8) and the shell (in 0x7F0, out 0x7F1, flow control 0x7F2). Bench only: bus_bench.sh runs it, with the board flashed and J15 on
-- BLOB_S32K358_CAN. The last two tests restart the image.
-- No @verifies tag here: tools/trace would read one as a host test.

local CH = "CAN"
local CPU_LOAD = 0x7E0
local SAT_LOAD = 0x201
local XCORE = 0x202
local BUS = 0x203

local function diag()
  return uds.open(CH, { tx = 0x7C0, rx = 0x7C8 })
end

-- the next 11-bit frame of id within ms, or nil
local function next_frame(id, ms)
  local deadline = now_ms() + ms
  while now_ms() < deadline do
    local f = bus.recv(CH, math.max(1, math.floor(deadline - now_ms())))
    if f and f.id == id and not f.ext then return f end
  end
  return nil
end

local function next_cpuload(ms)
  return next_frame(CPU_LOAD, ms)
end

-- XcoreFrame decoded, twice, a second apart: CM7_2's SatCheck judging CM7_0's OwnBeat every 1 ms,
-- with both directions' bad reads in XcoreBad
local function xcore_judged(what)
  local a = next_frame(XCORE, 1000)
  check.truthy(a ~= nil, "an XcoreFrame within 1 s " .. what)
  local b = a
  for _ = 1, 10 do
    b = next_frame(XCORE, 1000)
    check.truthy(b ~= nil, "XcoreFrame every 100 ms " .. what)
  end
  local sa, sb = decode(CH, a.id, a.data), decode(CH, b.id, b.data)
  local dt = b.t_ms - a.t_ms
  check.between(sb.XcoreSeen - sa.XcoreSeen, dt * 0.9, dt * 1.1, "CM7_2 judged CM7_0's OwnBeat once per ms " .. what)
  check.equal(sb.XcoreBad, 0, "no torn read in either direction " .. what)
end

-- BusFrame decoded: the turns CM7_2 and CM7_0 made over CM7_2's own bus, and what went wrong with an answer
local function turns(what)
  local f = next_frame(BUS, 1000)
  check.truthy(f ~= nil, "a BusFrame within 1 s " .. what)
  return decode(CH, f.id, f.data)
end

-- twice, a second apart: a turn takes a few of the 10 ms the frames and the blocks go by
local function turning(what)
  local a = turns(what)
  local b = a
  for _ = 1, 10 do b = turns(what) end
  check.truthy(b.BusTurns - a.BusTurns >= 20, "the turns over CM7_2's bus go on " .. what .. ": " .. a.BusTurns .. " to " .. b.BusTurns)
  check.equal(b.BusBad, 0, "no answer late, damaged or lost " .. what)
end

test("CpuLoad on 0x7E0 once a second", function()
  while bus.recv(CH, 0) do end
  local first = next_cpuload(3000)
  check.truthy(first ~= nil, "a CpuLoad frame within 3 s")
  local last = first
  for i = 1, 5 do
    local f = next_cpuload(3000)
    check.truthy(f ~= nil, "CpuLoad frame " .. (i + 1))
    check.between(f.t_ms - last.t_ms, 950, 1050, "the interval before CpuLoad frame " .. (i + 1))
    last = f
  end
  local s = decode(CH, last.id, last.data)
  check.between(s.Load_Core0, 1, 100, "core 0's load (the Load FB runs every 1 ms)")
end)

test("CM7_2's signals reach the bus, nothing torn between the cores", function()
  while bus.recv(CH, 0) do end
  local a = next_frame(SAT_LOAD, 1000)
  check.truthy(a ~= nil, "a SatLoadFrame within 1 s")
  local b = a
  for _ = 1, 20 do
    b = next_frame(SAT_LOAD, 1000)
    check.truthy(b ~= nil, "SatLoadFrame every 100 ms")
  end
  local sa, sb = decode(CH, a.id, a.data), decode(CH, b.id, b.data)
  local dt = b.t_ms - a.t_ms
  check.between((sb.SatCount - sa.SatCount) * 10, dt * 0.9, dt * 1.1, "SatLoad on CM7_2 counts once per 10 ms")
  xcore_judged("while running")
end)

test("CM7_2's own bus carries turns between the cores", function()
  while bus.recv(CH, 0) do end
  turning("while running")
end)

test("UDS: tester present and the sessions", function()
  local d = diag()
  d:tester_present()
  check.truthy(#d:session(0x03) >= 4, "0x10 03 answered with its timing")
  check.truthy(#d:session(0x01) >= 4, "0x10 01 answered with its timing")
end)

test("UDS: the identification DIDs (multi-frame answers)", function()
  local d = diag()
  check.equal(d:read_did(0xF190), "BLOBLY-S32K358-FRDM")
  check.equal(d:read_did(0xF189), "s32k358_threadx")
  check.nrc(0x31, function() d:read_did(0x0001) end)
end)

-- no security level is configured (a level needs [nvm]), so the service is not there to refuse a
-- key: serviceNotSupported, in the default and the extended session
test("UDS: 0x27 is refused", function()
  local d = diag()
  check.nrc(0x11, function() d:raw(fromhex("27 01")) end)
  d:session(0x03)
  check.nrc(0x11, function() d:raw(fromhex("27 01")) end)
  d:session(0x01)
end)

test("shell answers over CAN", function()
  local tp = isotp.open(CH, { tx = 0x7F2, rx = 0x7F1 })
  local want = { help = "ps", ps = "comm", uptime = "up " }
  for _, cmd in ipairs({ "help", "ps", "uptime" }) do
    bus.send(CH, 0x7F0, cmd)
    local r = tp:recv(1500)
    print("> " .. cmd .. "\n" .. (r or "(no answer)"))
    check.truthy(r ~= nil and r:find(want[cmd], 1, true) ~= nil, cmd .. " answered")
  end
  tp:close()
end)

-- CM7_0's diagnostic server holds the bus CM7_2 drives too. Held in both directions, there is no answer and no
-- turn on it, and none is called late: CM7_2 holds its receive deadlines as well.
test("UDS: 0x28 silences both cores' buses", function()
  local d = diag()
  d:session(0x03)
  while bus.recv(CH, 0) do end
  local before = turns("before 0x28")
  check.equal(before.BusBad, 0, "none went wrong before 0x28")
  check.equal(tohex(d:raw(fromhex("28 03 01"))), "68 03")
  bus.recv(CH, 100) -- one that was on its way
  while bus.recv(CH, 0) do end
  check.truthy(next_frame(BUS, 1500) == nil, "CM7_0 sends no BusFrame for 1.5 s")
  check.equal(tohex(d:raw(fromhex("28 00 01"))), "68 00")
  local after = turns("after 0x28")
  check.truthy(after.BusTurns - before.BusTurns <= 40, "no turn meanwhile: " .. before.BusTurns .. " to " .. after.BusTurns)
  local on = turns("on again")
  for _ = 1, 5 do on = turns("on again") end
  check.truthy(on.BusTurns > after.BusTurns + 5, "then they go on: " .. after.BusTurns .. " to " .. on.BusTurns)
  check.equal(on.BusBad, 0, "none called late")
  print("turns: " .. before.BusTurns .. " before 0x28, " .. after.BusTurns .. " after it, then " .. on.BusTurns)
end)

test("UDS: 0x11 is answered, both images restart and answer again", function()
  local d = diag()
  check.equal(tohex(d:raw(fromhex("11 01"))), "51 01")
  -- the frames stop while the chip resets and the clock comes up, then CpuLoad is back
  while bus.recv(CH, 0) do end
  check.truthy(next_cpuload(5000) ~= nil, "CpuLoad again within 5 s of the reset")
  diag():tester_present()
  -- a functional reset stops CM7_2: CM7_0 started it again, and the cores joined
  xcore_judged("after the reset")
  turning("after the reset")
end)

-- 0x10 02 from the extended session hands the ECU to its boot manager, which answers on the same
-- connection. What tells it from the application: no CpuLoad, and 0x29 and the erase routine are
-- there to refuse (no challenge source on this board: 0x22; locked: 0x33), where the application
-- serves neither.
test("UDS: 0x10 02 hands over to the boot manager, which refuses the download and returns on 0x11", function()
  local d = diag()
  check.nrc(0x7E, function() d:raw(fromhex("10 02")) end)
  d:session(0x03)
  check.equal(tohex(d:raw(fromhex("10 02"))):sub(1, 5), "50 02")
  while bus.recv(CH, 0) do end
  check.truthy(next_cpuload(2500) == nil, "no CpuLoad for 2.5 s: the application is not running")
  local b = diag()
  b:tester_present()
  check.equal(tohex(b:raw(fromhex("10 02"))):sub(1, 5), "50 02")
  check.nrc(0x22, function() b:raw(fromhex("29 01")) end)
  check.nrc(0x33, function() b:raw(fromhex("31 01 FF 00")) end)
  check.equal(tohex(b:raw(fromhex("11 01"))), "51 01")
  check.truthy(next_cpuload(5000) ~= nil, "CpuLoad again within 5 s of the boot manager's reset")
  diag():tester_present()
  xcore_judged("after the return from the boot manager")
  turning("after the return from the boot manager")
end)
