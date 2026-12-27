-- @project diag_bench.blobnet
-- The gateway's CAN shell on compute: each command a raw frame on 0x7F4, its answer ISO-TP on 0x7F5,
-- our flow control on 0x7F6 (nodes/sysnode/ecu.toml [shell]). Bench only, so not in CI.

test("sysnode shell answers", function()
  local tp = isotp.open("compute", { tx = 0x7F6, rx = 0x7F5 })
  -- a piece of each answer, matched as plain text (nm answers its state, normal_operation and the rest)
  local want = { help = "nm req|rel", uptime = "up ", nm = "_", ps = "comm", watch = "gateway" }
  for _, cmd in ipairs({ "help", "uptime", "nm", "ps", "watch" }) do
    bus.send("compute", 0x7F4, cmd)
    local r = tp:recv(1500)
    print("> " .. cmd .. "\n" .. (r or "(no answer)"))
    check.truthy(r ~= nil and r:find(want[cmd], 1, true) ~= nil, cmd .. " answered")
  end
  tp:close()
end)
