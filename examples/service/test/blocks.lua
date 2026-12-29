-- Integration test: the pool in the `service` example (Packer, Checker, Reporter) on vcan0.
-- An Order frame asks for blocks, which cross from one service to the other through four buffers.
local CH = "CAN1"

-- The newest BlockProgress frame heard within ms, with the newest Beat (JobProgress carries it).
local function progress(ms)
  local last, beat
  for _ = 1, ms / 10 do
    sleep_ms(10)
    while true do
      local f = bus.recv(CH, 0)
      if not f then break end
      if f.id == 0x112 then last = decode(CH, f.id, f.data) end
      if f.id == 0x110 then beat = decode(CH, f.id, f.data).Beat end
    end
  end
  check.truthy(last and beat, "no BlockProgress frame: is bin/app running on vcan0?")
  last.Beat = beat
  return last
end

test("ordered blocks arrive whole, more of them than the pool holds", function()
  local before = progress(200)
  bus.send_message(CH, "OrderFrame", { Order = 1000 })
  local now
  for _ = 1, 40 do
    now = progress(200)
    if (now.BlocksGood - before.BlocksGood) % 65536 >= 1000 then break end
  end
  check.equal((now.BlocksGood - before.BlocksGood) % 65536, 1000, "whole blocks")
  check.equal(now.BlocksBad, before.BlocksBad, "bad blocks")
  check.truthy(now.Beat ~= before.Beat, "the FB kept running")
end)
