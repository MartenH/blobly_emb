-- @project diag_bench.blobnet
-- Signals across the domain node's two cores (docs/xcore.md), read off the compute bus — each
-- CM7 -> CM4 shape once, each echoed back by the CM4's DynamicsModel:
--   DynCmd (DynCmdFrame 0x124, from this script as the tester) is PROTECTED (E2E Profile 1, Data ID
--     0x56, 300 ms timeout): the CM7 comm thread checks every frame and hands the value DOWN to the
--     CM4 with its receive status. The CM4 sends it back as DynEcho (0x129) while the status is ok,
--     and 0xFFFFFF00 | status otherwise — so a timeout and a corrupt frame are seen ON THE CM4.
--   HostLedLevel (HostLedFrame 0x127) is read by PowertrainCtrl on the CM7 and by the CM4: one lean
--     decode feeds both, and the CM4 sends it back as DynLed (0x12B).
--   PtState is a CM7 FB output (seq = its tick count, inv = the complement, two lanes of one
--     channel); the CM4 reports DynPt = seq when the lanes agree, 0xFFFFFFFF when they tore,
--     0 before the first publish (0x12A).
--   DynKept is a persisted signal the CM4 WRITES: a DynCmd of 0xFE000000 | v sets it to v, the CM7's
--     journal keeps it (from the CM4's up channel) and restores it down a channel before the CM4
--     starts; the CM4 reports it as DynKeptOut (0x12C), and the CM7 serves it as live DID 0xF1A2
--     (read from the CM4's up channel).
--   DynCmdRejected (U1101-00) is a fault the CM4 TESTS: a DynCmd of 0xFD...... fails it. The CM4
--     debounces it; the CM7's fault memory keeps it, serves 0x19 / 0x14 / 0x85, and freezes 0xF1A2
--     in its snapshot. A clear goes back DOWN to the CM4 as a new generation.
--   DynLedCap is a PARAMETER (DID 0x0130, 0x2E in extended + level 1): the CM7's journal keeps it
--     and its publish point hands it down, at the restore and on every 0x2E; the CM4 caps DynLed
--     at it. The suite leaves it uncoded-equivalent (1000).
-- On the bench (the flashed board on the CANsub), and in CI on the PC: `make -C
-- examples/system_full/nodes/domain linux`.
--
-- Not the watch project (../system_full.blobnet): its tester simulation transmits tester frames
-- with a cycle (HostLedFrame among them), which would fight the values this script sends.
-- diag_bench.blobnet transmits nothing of its own on compute.
--
-- Prerequisites: BOTH banks flashed from ONE build — domain (bank 1) and domain_m4 (bank 2,
-- 0x08100000). The layout id gates every cross-core channel, so a mismatched pair shows as the
-- first test failing (DynPt never advances: the CM4's frames go out at their initial payload),
-- never as wrong values:
--   make -C examples/system_full/nodes/domain    flash SERIAL=<H755 sn>
--   make -C examples/system_full/nodes/domain_m4 flash SERIAL=<H755 sn>
-- After flashing with `st-flash --connect-under-reset`, clear the core-reset vector catch before
-- the reset test (the note in diag_nodes.lua), or 0x11 parks the CM7 at its reset vector.
--   BLOBLY_NET=/path/to/blobly_net; v -enable-globals \
--     run $BLOBLY_NET/cmd/script/run.v examples/system_full/test/xcore_domain.lua
-- Recorded in requirements/verifications.toml, not tagged here: a bench script never runs in
-- trace-check, so a tag would only ever read pending. An owner reset beside a LIVE satellite (the
-- nonce and the gate retracting) is not reachable here — 0x11 resets both cores — and is proven on
-- the host against a fake SRAM4 (tools/xioc/xcore_down_test.v).

local CH = "compute"
-- DynEcho when the CM4 has no good command: 0xFFFFFF00 | the RxStatus it was handed
local TIMEOUT, INTEGRITY = 0xFFFFFF02, 0xFFFFFF03

local function drain()
  while bus.recv(CH, 0) do end
end
local function value(id, signal, ms)
  local f = expect(CH, id, ms or 500)
  return decode(CH, f.id, f.data, f.ext)[signal], f
end
-- nonzero, below the fault and latch commands (0xFD......, 0xFE......) and the status codes, and
-- different every run, so nothing left from an earlier run can pass
local function fresh()
  return (math.floor(now_ms()) * 2654435761) % 0xFCFFFFFF + 1
end
-- the protected command, sent every 50 ms (inside the 300 ms timeout), E2E stamped per frame
local function commander(x)
  return bus.send_message_cyclic(CH, "DynCmdFrame", { DynCmd = x }, 50)
end

-- the CM4's frames go out from boot like any other (the initial payload until its first value), so
-- what shows the CM4 running is DynPt ADVANCING: it carries the CM7's tick through the CM4, and only
-- a running CM4 of the same build (the layout gate) moves it
test("xcore: the CM4 is up and both banks are one build", function()
  local a = value(0x12A, "DynPt", 1000)
  sleep_ms(500)
  drain()
  local b = value(0x12A, "DynPt", 1000)
  check.truthy(b > a and b ~= 0xFFFFFFFF, string.format("DynPt %d then %d: the CM4 is not running, or the banks are from different builds (flash both)", a, b))
end)

test("xcore: a protected bus command crosses to the CM4 and back", function()
  local x = fresh()
  drain()
  local t0 = now_ms()
  local s = commander(x)
  expect_signal(CH, 0x129, "DynEcho", x, 1000)
  log(string.format("DynCmd 0x%08X echoed within %.1f ms", x, now_ms() - t0))
  local y = (x ~ 0x5A5A5A5A) % 0xFCFFFFFF + 1
  s:update({ DynCmd = y })
  expect_signal(CH, 0x129, "DynEcho", y, 1000)
  s:stop()
end)

test("xcore: the CM7's timeout reaches the CM4 when the sender stops", function()
  local x = fresh()
  local s = commander(x)
  -- the echo of THIS command: DynEchoFrame goes out from boot, so a bare frame proves nothing
  expect_signal(CH, 0x129, "DynEcho", x, 1000)
  sleep_ms(200)
  s:stop()
  local t0 = now_ms()
  expect_signal(CH, 0x129, "DynEcho", TIMEOUT, 1500)
  log(string.format("timeout seen on the CM4 %.0f ms after the last command (deadline 300 ms)", now_ms() - t0))
end)

test("xcore: a corrupt frame reaches the CM4 as an integrity failure", function()
  local x = fresh()
  local s = commander(x)
  expect_signal(CH, 0x129, "DynEcho", x, 1000)
  s:stop()
  -- protected properly, then the CRC byte inverted: wrong by construction
  local f = e2e.p01_protect(string.pack("<I4", x) .. "\0\0\0\0", 0x56, 4, 5, 0)
  local bad = f:sub(1, 4) .. string.char(f:byte(5) ~ 0xFF) .. f:sub(6)
  local b = bus.send_cyclic(CH, 0x124, bad, 50)
  expect_signal(CH, 0x129, "DynEcho", INTEGRITY, 1000)
  b:stop()
end)

test("xcore: one lean decode feeds the CM7 and the CM4", function()
  local v = math.floor(now_ms()) % 999 + 1
  local s = bus.send_message_cyclic(CH, "HostLedFrame", { HostLedLevel = v }, 100)
  expect_signal(CH, 0x12B, "DynLed", v, 1000)
  s:stop()
end)

-- DynLedCap, a parameter the CM7 journal keeps, coded with 0x2E and handed down by its one publish
-- point: the CM4 holds DynLed to it from its next dispatch (apply = next_dispatch), and keeps it
-- through a reset. That the restore publishes before the CM4 is released is the generator's, pinned
-- by xcore_down_gen_test.v: no frame shows it, since HostLedLevel reaches the CM4 only once the
-- comm thread runs, after the restore in either order.
local CAP_DID, NO_CAP = 0x0130, 1000
local function coder()
  local d = uds.open(CH, { tx = 0x7B0, rx = 0x7B8 })
  d:session(0x03)
  d:security_access(1) -- the domain's bench key is blobly_net's reference key
  return d
end
local function u16(v) return frombytes({ (v >> 8) & 0xFF, v & 0xFF }) end
-- run `body` and leave the cap uncoded-equivalent whatever happens: it survives resets, and a cap
-- left coded would fail the DynLed tests of this and every later run
local function with_cap(body)
  local ok, e = pcall(body)
  coder():write_did(CAP_DID, u16(NO_CAP))
  if not ok then error(e, 0) end
end

test("xcore: a parameter coded on the CM7 reaches the CM4 at once", function()
  local l = bus.send_message_cyclic(CH, "HostLedFrame", { HostLedLevel = 777 }, 100)
  with_cap(function()
    local d = coder()
    d:write_did(CAP_DID, u16(NO_CAP))
    expect_signal(CH, 0x12B, "DynLed", 777, 1000)
    d:write_did(CAP_DID, u16(300))
    local t0 = now_ms()
    expect_signal(CH, 0x12B, "DynLed", 300, 1000)
    log(string.format("DynLed held to the coded cap %.1f ms after the 0x2E answer (DynLedFrame every 100 ms)", now_ms() - t0))
    check.equal(tohex(d:read_did(CAP_DID)), tohex(u16(300)))
  end)
  expect_signal(CH, 0x12B, "DynLed", 777, 1000)
  l:stop()
end)

test("xcore: a coded parameter holds on the CM4 through a reset", function()
  local l = bus.send_message_cyclic(CH, "HostLedFrame", { HostLedLevel = 900 }, 20)
  with_cap(function()
    local d = coder()
    d:write_did(CAP_DID, u16(250))
    expect_signal(CH, 0x12B, "DynLed", 250, 1000)
    check.equal(tohex(d:raw("\x11\x01")), "51 01")
    sleep_ms(2500)
    drain()
    -- 900 would be the default cap: the journal's value did not reach the CM4
    local seen = 0
    for _ = 1, 20 do
      local v = value(0x12B, "DynLed", 1000)
      check.truthy(v <= 250, "DynLed " .. v .. " after the reset: the CM4 runs on the default cap")
      if v == 250 then seen = seen + 1 end
    end
    check.truthy(seen > 0, "DynLed never reached the restored cap")
  end)
  l:stop()
end)

-- DynKept, written by the CM4 and journalled by the CM7: latched from a command, kept by the CM4
-- once the command stops, and back from the first CM4 frame after a reset (0x11 flushes the
-- journal before it resets, then the restore goes down before the CM4 is released)
test("xcore: a value the CM4 persists holds through a reset", function()
  local k = (math.floor(now_ms()) * 2654435761) % 0xFFFFFF + 1 -- 24 bits, different every run
  local s = commander(0xFE000000 | k)
  expect_signal(CH, 0x12C, "DynKeptOut", k, 1000)
  s:stop()
  sleep_ms(500) -- past the command's 300 ms timeout: the CM4 keeps what it latched
  drain()
  check.equal((value(0x12C, "DynKeptOut", 1000)), k, "DynKeptOut once the command stopped")
  local d = uds.open(CH, { tx = 0x7B0, rx = 0x7B8 })
  d:session(0x03)
  check.equal(tohex(d:raw("\x11\x01")), "51 01")
  sleep_ms(2500)
  drain()
  for _ = 1, 10 do
    check.equal((value(0x12C, "DynKeptOut", 1000)), k, "DynKeptOut after the reset: the journal's value did not reach the CM4")
  end
end)

-- seq is the CM7 FB tick (50 ms), so it rises ~20 a second; 0xFFFFFFFF would be a read that mixed
-- two publishes across the channel lanes
test("xcore: a CM7 FB output crosses to the CM4, both lanes together", function()
  drain()
  local first, f1 = value(0x12A, "DynPt")
  local last, fl = first, f1
  local n = 1
  while fl.t_ms - f1.t_ms < 2000 do
    check.truthy(last ~= 0xFFFFFFFF, "torn PtState lanes (DynPt 0xFFFFFFFF)")
    local v, f = value(0x12A, "DynPt")
    check.truthy(v >= last, string.format("DynPt went back: %d after %d", v, last))
    last, fl, n = v, f, n + 1
  end
  check.truthy(last ~= 0xFFFFFFFF, "torn PtState lanes (DynPt 0xFFFFFFFF)")
  local rate = (last - first) * 1000 / (fl.t_ms - f1.t_ms)
  log(string.format("DynPt %d -> %d over %d frames: %.1f per second", first, last, n, rate))
  check.between(rate, 17, 23, "PtState.seq per second (the CM7 50 ms tick)")
end)

-- SRAM4 is retained through a reset: a CM7 boot that skipped re-arming the owner window would
-- leave the old gate open and the old values in it, and the rebooted CM4 would echo what nobody
-- sent since
test("xcore: a reset does not bring back the retained values", function()
  local z = fresh()
  local s = commander(z)
  local l = bus.send_message_cyclic(CH, "HostLedFrame", { HostLedLevel = 777 }, 100)
  expect_signal(CH, 0x129, "DynEcho", z, 1000)
  expect_signal(CH, 0x12B, "DynLed", 777, 1000)
  s:stop()
  l:stop()
  local d = uds.open(CH, { tx = 0x7B0, rx = 0x7B8 })
  d:session(0x03)
  check.equal(tohex(d:raw("\x11\x01")), "51 01")
  sleep_ms(2500)
  drain()
  -- the new boot arms the 300 ms deadline at once, so with nothing sent since the CM4 holds
  -- timeout — never the command the window held before the reset
  for _ = 1, 10 do
    check.equal((value(0x129, "DynEcho", 1000)), TIMEOUT, "DynEcho after the reset, nothing sent since")
  end
  check.equal((value(0x12B, "DynLed", 1000)), 0, "DynLed right after the reset, nothing sent since")
  -- and the gate the new boot opened carries a new command
  s = commander(z)
  expect_signal(CH, 0x129, "DynEcho", z, 1000)
  s:stop()
end)

-- DynCmdRejected, a fault DynamicsModel tests on the CM4 (REQ-PLACE-008), and live DID 0xF1A2 on a
-- value the CM4 writes (REQ-PLACE-009). The CM4 debounces (3 failing 5 ms dispatches); the CM7's
-- fault memory turns its reports into the DTC's status and freezes 0xF1A2 at the first failure.
local DTC, DTC_CODE, KEPT_DID = "U1101-00", 0xD10100, 0xF1A2
local REJECT = 0xFD000001
local function diag() return uds.open(CH, { tx = 0x7B0, rx = 0x7B8 }) end
local function u32be(v) return frombytes({ (v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF }) end
-- a clean slate: cleared, then long enough for the CM4 to apply the clear and pass its test
local function clean(d)
  d:clear_dtcs()
  sleep_ms(400)
  check.dtc(d, DTC, { testFailed = false, confirmedDTC = false, pendingDTC = false,
    testFailedSinceLastClear = false })
end
-- DynKept latched to `k` (and so DynKeptOut and 0xF1A2), the command then stopped
local function keep(k)
  local s = commander(0xFE000000 | k)
  expect_signal(CH, 0x12C, "DynKeptOut", k, 1000)
  s:stop()
end

test("xcore: a live DID reads a value the CM4 writes", function()
  local k = (math.floor(now_ms()) * 2654435761) % 0xFFFFFF + 1
  keep(k)
  local d = diag()
  check.equal(tohex(d:read_did(KEPT_DID)), tohex(u32be(k)), "0xF1A2 against the DynKeptOut on the bus")
  local k2 = (k ~ 0x00A5A5A5) % 0xFFFFFF + 1
  keep(k2)
  check.equal(tohex(d:read_did(KEPT_DID)), tohex(u32be(k2)), "0xF1A2 after DynKept changed")
end)

test("xcore: a fault the CM4 tests confirms in the CM7's fault memory, frozen with a CM4 value", function()
  local d = diag()
  clean(d)
  local k = (math.floor(now_ms()) * 2654435761) % 0xFFFFFF + 1
  keep(k)
  local s = commander(REJECT)
  local t0 = now_ms()
  sleep_ms(300)
  local r = check.dtc(d, DTC, { testFailed = true, confirmedDTC = true, pendingDTC = true,
    testFailedThisOperationCycle = true, testFailedSinceLastClear = true })
  log(string.format("%s status 0x%02X within %.0f ms of the first rejected command", DTC, r.status, now_ms() - t0))
  check.snapshot(d, DTC, { [KEPT_DID] = u32be(k) })
  -- the command stops, times out, and the CM4's test passes again: the history stays
  s:stop()
  sleep_ms(800)
  check.dtc(d, DTC, { testFailed = false, confirmedDTC = true, testFailedSinceLastClear = true })
  d:clear_dtcs(DTC_CODE)
  sleep_ms(400)
  check.dtc(d, DTC, { testFailed = false, confirmedDTC = false, testFailedSinceLastClear = false })
end)

-- the clear reaches the CM4 as a new generation, which its debounce starts over from: reports of
-- the old one cannot bring the DTC back, so the DTC returns only if the generation came down. (That
-- the 0x14 cleared it is the test above's; read here at once, the restarted debounce — three 5 ms
-- dispatches — may already have qualified again.)
test("xcore: a fault cleared while the CM4 fails it returns by failing again", function()
  local d = diag()
  clean(d)
  local s = commander(REJECT)
  sleep_ms(300)
  check.dtc(d, DTC, { testFailed = true, confirmedDTC = true })
  d:clear_dtcs()
  sleep_ms(300) -- still failing: the restarted debounce qualifies again
  check.dtc(d, DTC, { testFailed = true, confirmedDTC = true, testFailedSinceLastClear = true })
  s:stop()
  sleep_ms(800)
  clean(d)
end)

test("xcore: with DTC setting off (0x85) the CM4's failures are not recorded", function()
  local d = diag()
  clean(d)
  d:session(0x03)
  d:dtc_setting(false)
  local s = commander(REJECT)
  -- whatever a check says, setting back on and the default session: a board left with setting off
  -- records nothing for every later run
  local ok, e = pcall(function()
    sleep_ms(1000)
    check.dtc(d, DTC, { testFailed = false, confirmedDTC = false, testFailedSinceLastClear = false })
  end)
  s:stop()
  sleep_ms(800) -- timed out and passing again before setting resumes: nothing is replayed
  d:dtc_setting(true)
  d:session(0x01)
  if not ok then error(e, 0) end
  sleep_ms(300)
  check.dtc(d, DTC, { confirmedDTC = false, testFailedSinceLastClear = false })
end)
