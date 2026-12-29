-- Integration test: queued signals in the `service` example (Dispatcher, Worker) on vcan0.
-- Every Command frame asks for a number of steps, and every step is an event the worker takes once.
local CH = "CAN1"

-- The newest StepProgress frame heard within ms, or nil.
local function progress(ms)
  local last = nil
  for _ = 1, ms / 10 do
    sleep_ms(10)
    while true do
      local f = bus.recv(CH, 0)
      if not f then break end
      if f.id == 0x111 then last = decode(CH, f.id, f.data) end
    end
  end
  return last
end

test("frames sent back to back are each one event", function()
  local before = progress(200)
  check.truthy(before, "no StepProgress frame: is bin/app running on vcan0?")
  for _ = 1, 10 do
    bus.send_message(CH, "CommandFrame", { Command = 3 })
  end
  local after = progress(500)
  check.equal((after.StepsDone - before.StepsDone) % 65536, 30, "steps done")
  check.equal(after.StepsLost, before.StepsLost, "steps lost")
  check.equal(after.OutOfOrder, 0, "steps out of order")
end)

test("what a queue cannot hold is counted", function()
  local before = progress(200)
  -- 40 at once into a queue of 32; the loss is reported with the next event that gets in
  bus.send_message(CH, "CommandFrame", { Command = 40 })
  sleep_ms(50)
  bus.send_message(CH, "CommandFrame", { Command = 1 })
  local after = progress(500)
  check.equal((after.StepsDone - before.StepsDone) % 65536, 33, "steps done")
  check.equal(after.StepsLost - before.StepsLost, 8, "steps lost")
end)
