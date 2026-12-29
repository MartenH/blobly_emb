-- Integration test: a service in the `service` example (Digester, Reporter) on vcan0. Every Job
-- frame asks for work that outlasts the FB's period; the FB's JobProgress frames must keep coming.
local CH = "CAN1"

-- Every JobProgress frame heard within ms.
local function progress(ms)
  local heard = {}
  for _ = 1, ms / 10 do
    sleep_ms(10)
    while true do
      local f = bus.recv(CH, 0)
      if not f then break end
      if f.id == 0x110 then heard[#heard + 1] = decode(CH, f.id, f.data) end
    end
  end
  return heard
end

test("a job is done once, without waiting for the timeout", function()
  local before = progress(200)
  check.truthy(#before > 0, "no JobProgress frame: is bin/app running on vcan0?")
  bus.send_message(CH, "JobFrame", { Job = 1 })
  local after = progress(200)
  check.equal((after[#after].JobsDone - before[#before].JobsDone) % 65536, 1, "jobs done")
end)

test("the FB keeps its period while jobs run", function()
  local before = progress(200)
  for _ = 1, 4 do bus.send_message(CH, "JobFrame", { Job = 40000 }) end
  local during = progress(500)
  local beats = (during[#during].Beat - during[1].Beat) % 65536
  check.truthy(beats > 25, "the FB ran " .. beats .. " times in 500 ms")
  local last = during[#during]
  for _ = 1, 40 do
    if (last.JobsDone - before[#before].JobsDone) % 65536 >= 4 then break end
    local more = progress(500)
    last = more[#more]
  end
  check.equal((last.JobsDone - before[#before].JobsDone) % 65536, 4, "jobs done")
  check.equal(last.JobsLost, before[#before].JobsLost, "jobs lost")
end)
