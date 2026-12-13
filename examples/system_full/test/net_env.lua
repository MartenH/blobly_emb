-- net_env.lua: sysgen's gen-net.env beside system.toml — the addresses of the last generation (the
-- segment subnet, or BLOB_NET_SUBNET), which the flashed images must match — as a table of
-- NAME = value; `make -C examples/system_full gen` writes it. A test beside this file loads it:
--   local net = dofile((debug.getinfo(1, "S").source:match("^@(.*)[/\\]") or ".") .. "/net_env.lua")
local dir = (debug.getinfo(1, "S").source:match("^@(.*)[/\\]") or ".") .. "/.."
local f = assert(io.open(dir .. "/gen-net.env"),
  "no gen-net.env beside system.toml — run: make -C examples/system_full gen")
local env = {}
for line in f:lines() do
  local k, v = line:match("^([%w_]+)=(.*)$")
  if k then env[k] = v end
end
f:close()
return env
