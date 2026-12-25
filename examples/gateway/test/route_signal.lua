-- Signal routes: the value goes through the destination frame's PRODUCER, so it TRANSCODES
-- (factor 0.1 -> 1) and RATE-ADAPTS (a 20 ms source re-emitted at the destination's 100 ms
-- cadence). EngineData (0x120) in on CAN1=vcan0; ClusterSpeed (0x220) and the 29-bit ClusterRpm
-- (0x18FF0200) out on CAN2=vcan1.
-- @verifies REQ-TOPO-006, REQ-TOPO-008

test("signal route: transcode 100@0.1 -> 10@1 (value preserved across the factor)", function()
  local src  = fromhex("64 00 00 00 00 00 00 00")  -- Speed raw 100 (=10.0 km/h) at bit 0, x0.1
  local want = fromhex("00 0A 00 00 00 00 00 00")  -- raw 10 (=10.0 km/h) at bit 8 of ClusterSpeed, x1
  local got = nil
  for _ = 1, 200 do -- a frame still carrying an earlier script's value may come first
    bus.send("CAN1", 0x120, src)
    local f = bus.recv("CAN2", 20)
    if f and f.id == 0x220 then
      got = f.data
      if got == want then break end
    end
  end
  check.truthy(got ~= nil, "0x220 (ClusterSpeed) appeared on can1")
  check.equal(got, want)
end)

test("signal route: rate-adapts (dest emits at its 100 ms cadence, not on receipt)", function()
  -- drive the source FAST (~every 10 ms) for ~600 ms; a rate-adapting producer emits
  -- the dest at 100 ms (~6 frames), an on-receipt forwarder would emit ~60.
  local src = fromhex("64 00 00 00 00 00 00 00")
  -- drain any backlog first
  while bus.recv("CAN2", 0) do end
  local count = 0
  for _ = 1, 60 do
    bus.send("CAN1", 0x120, src)
    local f = bus.recv("CAN2", 0)
    while f do
      if f.id == 0x220 then count = count + 1 end
      f = bus.recv("CAN2", 0)
    end
    sleep_ms(10)
  end
  check.truthy(count >= 4 and count <= 10,
    "dest re-emits at ~100 ms cadence (~6 frames in ~600 ms), not on receipt (got " .. count .. ")")
end)

test("signal route into an EXTENDED (29-bit) destination frame (ClusterRpm 0x18FF0200)", function()
  local src  = fromhex("00 00 D0 07 00 00 00 00")  -- Rpm raw 2000 (0x07D0) at bit 16 of EngineData
  local want = fromhex("D0 07 00 00 00 00 00 00")  -- Rpm 2000 at bit 0 of ClusterRpm
  local got = nil
  for _ = 1, 200 do
    bus.send("CAN1", 0x120, src)
    local f = bus.recv("CAN2", 20)
    if f and f.id == 0x18FF0200 and f.ext then
      got = f.data
      if got == want then break end
    end
  end
  check.truthy(got ~= nil, "ClusterRpm (0x18FF0200, extended id) appeared on can1")
  check.equal(got, want)
end)
