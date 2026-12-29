-- @project diag_bench.blobnet
-- The gateway's CAN shell on can_net: each command a raw frame on 0x7F4, its answer ISO-TP on 0x7F5,
-- our flow control on 0x7F6 (nodes/h735_node/ecu.toml [shell]). Bench only, so not in CI.

test("h735_node shell answers", function()
  local tp = isotp.open("can_net", { tx = 0x7F6, rx = 0x7F5 })
  -- a piece of each answer, matched as plain text (nm answers its state, normal_operation and the rest)
  local want = { help = "nm req|rel", uptime = "up ", nm = "_", ps = "comm", watch = "gateway" }
  for _, cmd in ipairs({ "help", "uptime", "nm", "ps", "watch" }) do
    bus.send("can_net", 0x7F4, cmd)
    local r = tp:recv(1500)
    print("> " .. cmd .. "\n" .. (r or "(no answer)"))
    check.truthy(r ~= nil and r:find(want[cmd], 1, true) ~= nil, cmd .. " answered")
  end
  tp:close()
end)
