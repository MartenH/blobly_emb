-- A signal route onto a bus on ANOTHER core: EngineData (0x120) on can0 (core 0) -> RemoteSpeed
-- (0x225) on can2 (core 1). can0's bridge hands the decoded value over in a signal cell, and
-- can2's bridge composes and sends the frame. CAN1 = vcan0 (inject), CAN3 = vcan2 (read).
-- @verifies REQ-TOPO-010

test("cross-core route: the value crosses, transcoded into the other bus's frame", function()
  local src  = fromhex("64 00 00 00 00 00 00 00")  -- Speed raw 100 (=10.0 km/h) at bit 0, x0.1
  local want = fromhex("00 0A 00 00 00 00 00 00")  -- raw 10 (=10.0 km/h) at bit 8 of RemoteSpeed, x1
  local got = nil
  for _ = 1, 200 do -- a frame still carrying an earlier script's value may come first
    bus.send("CAN1", 0x120, src)
    local f = bus.recv("CAN3", 20)
    if f and f.id == 0x225 then
      got = f.data
      if got == want then break end
    end
  end
  check.truthy(got ~= nil, "0x225 (RemoteSpeed) appeared on can2")
  check.equal(got, want)
end)

-- the cell gives the last value again for as long as it is read: only a NEW one may keep the
-- destination alive, so a source that stops silences it (its deadline is three source cycles, 60 ms)
test("cross-core route: a source that stops silences the destination", function()
  sleep_ms(300)
  while bus.recv("CAN3", 0) do end
  check.truthy(bus.recv("CAN3", 300) == nil, "RemoteSpeed went on after EngineData stopped")
end)
