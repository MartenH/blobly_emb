-- @project diag_bench.blobnet
-- The power master's modes on the wire (docs/vehicle-power.md): this script, as the tester, sends
-- the bench stand-in PowerInput (PowerInputFrame 0x113: a request in bits 0..7, a count in bits
-- 8..31) and reads the mode sysnode sends as PowerMode (0x110) on compute: the daily cycle, the
-- after-run, an unlock during it, and the charging reason. The comfort time (60 s) is left to
-- ecu/power's unit tests.
-- Bench only (sysnode flashed, compute on the CANsub), so not in CI. diag_bench.blobnet's workshop
-- NM node keeps compute awake, so PowerMode is on the wire in ParkedSleep too.
--   make -C examples/system_full/nodes/sysnode flash SERIAL=<H735 sn>
--   BLOBLY_NET=/path/to/blobly_net; v -enable-globals \
--     run $BLOBLY_NET/cmd/script/run.v examples/system_full/test/power_modes.lua

local CH = "compute"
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
local function mode()
  while bus.recv(CH, 0) do end
  local f = expect(CH, 0x110, 500)
  return decode(CH, f.id, f.data, f.ext).PowerMode
end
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
  stays(AWAKE, AFTER_RUN_MS + 1500)
  request(PULL)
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
