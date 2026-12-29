-- @project diag_bench.blobnet
-- UDS on the target beyond h755_node (docs/diagnostics.md): the gateway (h735_node, H735) on
-- can_net, and h723_node (H723) on the EDGE bus — CAN-FD, carrying ISO-TP at TX_DL 64 — each
-- serving ISO 14229 from its ThreadX comm thread while it keeps routing and transmitting. The same
-- checks run on both; diag_h755_node.lua is the full set, this proves the server and the board seam
-- (TRNG seed, reset, the 0x27 state kept in the NvM journal) on two more chips. Bench only (the
-- flashed boards on the CANsub). The failed-key count outlives a power cycle too: a completed run
-- leaves nothing counted, but a run aborted mid-test leaves its count stored, and the next start
-- answers the first seed 0x37 for 3 s.
--   BLOBLY_NET=/path/to/blobly_net; v -enable-globals \
--     run $BLOBLY_NET/cmd/script/run.v examples/system_full/test/diag_nodes.lua
-- A node that never comes back from 0x11 may be held by its probe, not by its firmware: run
-- scripts/stlink_release.sh <sn> (docs/lifecycle.md "With a debugger attached"); `make flash` does.

local nodes = {
  { name = "h735_node", bus = "can_net", req = 0x7A0, rsp = 0x7A8, ident = "BLOBLYSYSNODEH735", can = { "can_net", "canfd_net" } },
  { name = "h723_node", bus = "canfd_net", req = 0x7C0, rsp = 0x7C8, ident = "BLOBLY-ZONE_A-H723", can = { "canfd_net" } },
}

local function diag(n) return uds.open(n.bus, { tx = n.req, rx = n.rsp }) end
local wrong = function(seed) return seed end
-- A seed request is answered with a seed every time: the board seam redraws after the TRNG's
-- occasional health-test flag (boards/common/diag_board.c), so NO retry here — a single "no seed"
-- (NRC 0x22) is a failure, and catching it would hide the very regression this suite guards.
local function seeded(fn) return fn() end

for _, n in ipairs(nodes) do
  test(n.name .. ": tester present, the extended session, and constant DIDs multi-frame", function()
    local d = diag(n)
    d:tester_present()
    check.truthy(#d:session(0x03) >= 4, "session answered with its P2/P2* timing")
    d:session(0x01)
    check.equal(d:read_did(0xF190), n.ident)
    check.equal(d:read_did(0xF189), "system_full")
  end)

  -- what the CAN driver counted on each bus since start: the receive overruns and the recoveries from
  -- bus-off, u32 big-endian. A bench whose bus was disturbed since then has some, so they are shown,
  -- and only their shape is checked
  test(n.name .. ": the CAN driver's counts are read", function()
    for i, name in ipairs(n.can) do
      local rec = diag(n):read_did(0x0121 + i)
      check.equal(#rec, 8)
      log(string.format("%s %s: %d receive overruns, %d recoveries from bus-off", n.name, name,
        string.unpack(">I4I4", rec)))
    end
  end)

  -- a functional request (0x7DF, the can_net nodes' and h723_node's) is answered on the physical id
  test(n.name .. ": a functional TesterPresent is answered", function()
    diag(n):tester_present()
    while bus.recv(n.bus, 0) do end
    bus.send(n.bus, 0x7DF, "\x02\x3E\x00\x00\x00\x00\x00\x00")
    local f = expect(n.bus, n.rsp, 300)
    check.equal(tohex(f.data:sub(1, 3)), "02 7E 00")
  end)

  test(n.name .. ": what the target does not serve is refused, not faked", function()
    local d = diag(n)
    d:session(0x01)
    -- programming is the bootloader handoff ([boot]): never from default (boot_handoff.lua)
    check.nrc(0x7E, function() d:session(0x02) end)
    check.nrc(0x31, function() d:read_did(0xABCD) end)
    d:session(0x01)
    -- 0x28 gates the target's application frames since R5, in a non-default session; h735_node's
    -- service table leaves it out
    check.nrc(n.name == "h735_node" and 0x11 or 0x7F, function() d:raw("\x28\x01\x01") end)
    if n.name == "h735_node" then
      -- h735_node's [uds] service table: ECUReset only in the extended session (0x7F here, where
      -- h723_node, on the default table, would reset)
      check.nrc(0x7F, function() d:raw("\x11\x01") end)
    end
  end)

  -- 0x27 through the board seam (boards/common/diag_board.c): this chip's TRNG, the reference key
  test(n.name .. ": 0x27 unlocks a gated DID; seeds differ; relocked by the session", function()
    local d = diag(n)
    d:session(0x03)
    check.nrc(0x33, function() d:write_did(0x0102, "\x11") end)
    local s1 = seeded(function() return d:raw("\x27\x01") end):sub(3)
    local s2 = seeded(function() return d:raw("\x27\x01") end):sub(3)
    check.equal(#s1, 4)
    check.truthy(s1 ~= s2, "two seeds differ: " .. tohex(s1) .. " / " .. tohex(s2))
    seeded(function() d:security_access(0x01) end)
    d:write_did(0x0102, "\x11")
    check.equal(tohex(d:read_did(0x0102)), "11")
    d:session(0x01)
    d:session(0x03)
    check.nrc(0x33, function() d:write_did(0x0102, "\x22") end)
    d:session(0x01)
  end)

  -- security_attempts = 3, security_delay_ms = 3000; the lockout is kept across the node's own
  -- restart (the NvM journal, written before the 0x36 leaves), and 0x11 is answered before the reset
  test(n.name .. ": wrong keys lock 0x27 out, and the lockout runs on through ECUReset", function()
    local d = diag(n)
    d:session(0x03)
    check.nrc(0x35, function() seeded(function() d:security_access(0x01, wrong) end) end)
    check.nrc(0x35, function() seeded(function() d:security_access(0x01, wrong) end) end)
    check.nrc(0x36, function() seeded(function() d:security_access(0x01, wrong) end) end)
    if n.name == "h735_node" then
      -- h735_node gates ECUReset behind level 1 (REQ-NET-012), which the lockout forbids: refused.
      -- Its lockout running on through a reset is doip_h735_node.lua's (a DoIP unlock earned first)
      check.nrc(0x33, function() d:raw("\x11\x01") end)
      sleep_ms(3200)
      d:tester_present()
      seeded(function() d:security_access(0x01) end)
      d:session(0x01)
      return
    end
    check.equal(tohex(d:raw("\x11\x01")), "51 01")
    sleep_ms(2000)
    check.nrc(0x31, function() d:write_did(0x0102, "\x01") end) -- default session after the restart
    d:session(0x03)
    check.nrc(0x37, function() d:raw("\x27\x01") end)
    sleep_ms(3200)
    d:tester_present()
    seeded(function() d:security_access(0x01) end)
    d:session(0x01)
  end)
end

-- h723_node's live DID answers what it transmits: SteeringAngle, u32 LE in SteeringFrame (0x132, an
-- FD frame on canfd_net every 50 ms), u32 big-endian in the DID. SteerSensor steps 5 degrees a frame
-- and wraps at 360, so the DID lies within the frames around it give or take one step — sampled
-- again while the window spans the wrap (or the button's jump), so the slack stays one step and a
-- DID stuck at 0, or reading another cell, cannot pass.
test("h723_node: the live DID answers the SteeringAngle it transmits", function()
  local d = diag(nodes[2])
  local function wire()
    local f = expect("canfd_net", 0x132, 500)
    local b = { string.byte(f.data, 1, 4) }
    return b[1] + b[2] * 256 + b[3] * 65536 + b[4] * 16777216
  end
  local before, now, after, step
  for _ = 1, 5 do
    while bus.recv("canfd_net", 0) do end
    local prev = wire()
    before = wire()
    local v = d:read_did(0xF1A0)
    after = wire()
    check.equal(#v, 4)
    local b = { string.byte(v, 1, 4) }
    now = ((b[1] * 256 + b[2]) * 256 + b[3]) * 256 + b[4]
    step = math.max(math.abs(before - prev), math.abs(after - before))
    if step <= 10 then break end
  end
  log(string.format("SteeringAngle: wire %d, DID %d, wire %d (step %d)", before, now, after, step))
  check.truthy(step <= 10, "SteeringAngle never held a small enough step to bracket")
  check.between(now, math.min(before, after) - step, math.max(before, after) + step,
    "the DID follows the transmitted value")
end)
