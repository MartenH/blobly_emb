-- @project s32k358_app.blobnet
-- examples/s32k358_app on the FRDM-A-S32K358, heard from its J15 bus: the generated superloop's
-- CpuLoad telemetry (ecu.toml [telemetry], period_ms 1000) on 0x7E0, decoded through bus.dbc.
-- Bench only: bus_bench.sh runs it, with the board flashed and J15 on BLOB_S32K358_CAN. Every frame
-- a script reads is RX: a script handle never hears its own sends, and this script sends nothing.
-- No @verifies tag here: tools/trace would read one as a host test; the bench check in
-- requirements/verifications.toml links this to its requirement.

local CH = "CAN"
local CPU_LOAD = 0x7E0
local WINDOW_MS = 10000
local PERIOD_MS, TOLERANCE_MS = 1000, 50 -- ecu.toml's period, within 5%

-- every 11-bit 0x7E0 frame heard within ms, as { t_ms, data } in arrival order
local function collect(ms)
  local got, deadline = {}, now_ms() + ms
  while now_ms() < deadline do
    local f = bus.recv(CH, math.max(1, math.floor(deadline - now_ms())))
    if f and f.id == CPU_LOAD and not f.ext then got[#got + 1] = f end
  end
  return got
end

test("cpuload: CpuLoad on 0x7E0 once a second, decoded by bus.dbc", function()
  while bus.recv(CH, 0) do end
  local frames = collect(WINDOW_MS)
  check.truthy(#frames >= 8, string.format("%d CpuLoad frame(s) in %d ms, want at least 8", #frames, WINDOW_MS))
  for i = 2, #frames do
    local gap = frames[i].t_ms - frames[i - 1].t_ms
    check.between(gap, PERIOD_MS - TOLERANCE_MS, PERIOD_MS + TOLERANCE_MS,
      string.format("interval %d of the CpuLoad frames (%.1f ms)", i - 1, gap))
  end
  for _, f in ipairs(frames) do
    check.equal(#f.data, 8, "a CpuLoad frame is 8 bytes (bus.dbc)")
    local s = decode(CH, f.id, f.data)
    check.truthy(s.Load_Core0 ~= nil, "bus.dbc decodes Load_Core0")
    check.between(s.Load_Core0, 1, 100, "core 0's load (the Load FB runs every 1 ms)")
    for c = 1, 7 do
      check.equal(s["Load_Core" .. c], 0, "core " .. c .. " (a single-core image reports only core 0)")
    end
  end
  log(string.format("%d CpuLoad frames, core 0 at %s%%", #frames,
    table.concat((function()
      local l = {}
      for _, f in ipairs(frames) do l[#l + 1] = tostring(decode(CH, f.id, f.data).Load_Core0) end
      return l
    end)(), " ")))
end)
