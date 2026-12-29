-- @project diag_bench.blobnet
-- The programming handoff and the field update on the target (docs/bootloader.md P3 and "The DoIP
-- binding", docs/diagnostics.md §3.1): each system_full node runs behind its bootloader ([boot]), and
-- its application's 0x10 02 hands the ECU over — answered 50 02, then the boot request cell and the
-- reset — to a boot manager that answers on the SAME ids and bus, already in the programming session
-- it was promised. A [doip] node's bootloader is its DoIP entity too: asked over DoIP, the tester's
-- TCP connection dies with the reset, it reconnects to the same address and logical address, and the
-- session is its own (REQ-BOOT-019). Bench only (the flashed boards on the CANsub and the LAN); needs
-- blobly_net's Lua `flash.program` (net #388).
--   BOOT_PHASE=flash     (default) per node: app → 0x10 03 (→ 0x27 where the node gates it) →
--                        0x10 02 → the boot answers on the app's ids (over DoIP: after the tester
--                        reconnects) → 0x29 challenge with no second 0x10 02 → flash.program over
--                        THAT connection (0x29, erase, transfer, check + mark, reset) → the new image
--                        runs and its version DID 0xF195 is BOOT_VERSION. The image is
--                        nodes/<node>/build/<node>.img, built first with
--                        `make -C nodes/<node> image SW_VERSION=$BOOT_VERSION` (boot_bench.sh does both)
--   BOOT_PHASE=roundtrip the handoff, then 0x11 from the boot back to the application (no flash)
-- BOOT_NODES (comma-separated, default every entry) picks the entries: a node over CAN by its name,
-- over DoIP as <name>-doip (h735_node-doip).
--   BLOBLY_NET=/path/to/blobly_net; BOOT_VERSION=<n> v -enable-globals \
--     run $BLOBLY_NET/cmd/script/run.v \
--     examples/system_full/test/boot_handoff.lua

local all = {
  { name = "h755_node", bus = "can_net", req = 0x7B0, rsp = 0x7B8, ident = "BLOBLY-DOMAIN-H755" },
  -- a [doip] node: its "0x10 02" row needs level 1 (REQ-NET-012), earned here over CAN
  { name = "h735_node", bus = "can_net", req = 0x7A0, rsp = 0x7A8, ident = "BLOBLYSYSNODEH735", level = 1 },
  -- canfd_net: the boot opens it in FD as the application does, and answers at the
  -- node's TX_DL 64 ([isotp] tx_dl) as the application does
  -- its [isotp] max_message is 4095, so its bootloader takes 4064 bytes of data per block (REQ-BOOT-020)
  { name = "h723_node", bus = "canfd_net", req = 0x7C0, rsp = 0x7C8, ident = "BLOBLY-ZONE_A-H723", block = 4064, tx_dl = 64 },
  -- h735_node's bootloader over DoIP (diag_bench.blobnet's h735_node_ip): the handoff needs this network
  -- tester's own level 1 (REQ-NET-012), and the session it opens is the network's
  { name = "h735_node-doip", node = "h735_node", doip = "h735_node_ip", ident = "BLOBLYSYSNODEH735", level = 1 },
}

local phase = os.getenv("BOOT_PHASE") or "flash"
local want = os.getenv("BOOT_NODES")
local nodes = {}
for _, n in ipairs(all) do
  if not want or want == "" or ("," .. want .. ","):find("," .. n.name .. ",", 1, true) then
    nodes[#nodes + 1] = n
  end
end

-- BOOT_RECORD=<file.log>: the CAN buses the chosen nodes are on, recorded to a candump log through
-- the whole run, in this process (the CANsub serves one client per channel); afterwards the log is
-- searched for requests on a node's ids that this run did not send. ISO-TP's normal addressing has
-- room for ONE tester per id pair: another tester's Single Frame aborts a multi-frame request the
-- ECU is receiving (ISO 15765-2), and its answer lands where this run's Flow Control or answer is
-- awaited — emb#407, where blobly_gw's otad read F181/F190/F195 on can_net at every server poll (120 s)
local rec_path = os.getenv("BOOT_RECORD")
local rec = nil
local rec_buses = {}
-- record.start resolves a relative path against this script's directory and io.lines against the
-- working directory: rec_file is the one file both name — the script's directory as it was given
-- to the runner (its chunk name, relative to the working directory when the runner's was) joined
-- to the relative path, which is where record.start writes
local rec_file = rec_path
if rec_path and rec_path ~= "" and not rec_path:match("^/") and not rec_path:match("^%a:[/\\]") then
  local src = debug.getinfo(1, "S").source
  local dir = src:match("^@(.*)[/\\]") or "."
  rec_file = dir .. "/" .. rec_path
end
if rec_path and rec_path ~= "" then
  local seen = {}
  for _, n in ipairs(nodes) do
    if n.bus and not seen[n.bus] then
      seen[n.bus] = true
      rec_buses[#rec_buses + 1] = n.bus
    end
  end
  if #rec_buses > 0 then rec = record.start(rec_buses, rec_path) end
end

-- a node's connection; over DoIP uds.open hands back the channel's one connection, probing it and
-- reconnecting into the same handle when it is dead — which is how a tester follows the ECU across
-- the resets of a handoff
local function diag(n)
  if n.doip then return uds.open(n.doip) end
  return uds.open(n.bus, { tx = n.req, rx = n.rsp })
end

-- the longest the bootloader may take to answer after the handoff: over CAN clocks and the bus, a
-- few ms; over DoIP the PHY's auto-negotiation, NetX and the announcements, a few s — and the
-- tester's probe of the dead connection on top
local function up_tries(n) return n.doip and 60 or 20 end

local function be32(s)
  local b = { string.byte(s, 1, 4) }
  return ((b[1] * 256 + b[2]) * 256 + b[3]) * 256 + b[4]
end

-- the bootloader comes up a few ms after the reset (clocks, CAN): ask its identification until it
-- answers — F180, which only the boot serves
local function boot_up(d, n)
  local t0 = os.time()
  for _ = 1, up_tries(n) do
    local ok, v = pcall(function()
      if n.doip then d = diag(n) end -- the same handle, reconnected
      return d:read_did(0xF180)
    end)
    if ok then
      log(string.format("%s: the bootloader answered ~%d s after the handoff", n.name, os.time() - t0))
      return v
    end
    sleep_ms(100)
  end
  error("the bootloader never answered F180 on the application's ids")
end

-- the application, waited for: a node a previous test just reset is still coming up, and over DoIP
-- its listener opens only after the boot announcements (driver/eth/doip_netx.c)
local function app_up(n)
  for _ = 1, up_tries(n) do
    local ok, d = pcall(function()
      local c = diag(n)
      c:read_did(0xF190)
      return c
    end)
    if ok then return d end
    sleep_ms(100)
  end
  error("the application did not answer before the handoff")
end

local function handoff(n)
  local d = app_up(n)
  d:session(0x01)
  local ver = be32(d:read_did(0xF195))
  check.equal(d:read_did(0xF190), n.ident, "the application answers before the handoff")
  check.nrc(0x7E, function() d:session(0x02) end) -- never from default
  d:session(0x03)
  if n.level then
    check.nrc(0x33, function() d:session(0x02) end) -- its row needs the level
    d:security_access(n.level)
  end
  local params = d:session(0x02)
  check.truthy(#params >= 4, "50 02 carries its P2/P2*")
  local bl = boot_up(d, n)
  log(string.format("%s: app image v%d handed off; bootloader %s", n.name, ver, tohex(bl)))
  check.equal(be32(d:read_did(0xF195)), ver, "the boot reports the image it was handed off from")
  if n.doip then
    check.equal(d:read_did(0xF190), n.ident, "the boot answers the VIN its DoIP entity announces")
  end
  -- the session survives the handoff: 0x29 at once, no second 0x10 02
  if n.bus then
    -- this script's handle reads the bus from here: nothing an earlier answer left queued
    for _ = 1, 100000 do
      if not bus.recv(n.bus, 0) then break end
    end
  end
  local ch = d:raw("\x29\x01")
  check.equal(tohex(ch:sub(1, 2)), "69 01")
  check.equal(#ch, 34, "a 32-byte challenge")
  if n.bus then
    -- on the wire the bootloader answers at the node's TX_DL ([isotp] tx_dl, BOOT_TX_DL;
    -- REQ-CAN-TP-026): at 64 the 34 bytes behind the escape in one 48-byte frame, at 8 a first frame
    local f = expect(n.bus, n.rsp, 1000)
    local dl = n.tx_dl or 8
    if dl > 8 then
      check.equal(#f.data, 48, "the challenge behind the escape: one 48-byte frame at TX_DL " .. dl)
      check.equal(f.data:byte(1), 0x00, "the escape")
    else
      check.equal(#f.data, 8, "the challenge's first frame: 8 bytes at TX_DL 8")
      check.equal(f.data:byte(1), 0x10, "a first frame")
    end
    check.equal(f.data:byte(2), 34, "the length, in the second byte")
  end
  return d
end

-- the application again, after a reset: its identity first (it may take a moment to come up)
local function app_back(d, n)
  for _ = 1, up_tries(n) do
    local ok, v = pcall(function()
      if n.doip then d = diag(n) end
      return d:read_did(0xF190)
    end)
    if ok then
      check.equal(v, n.ident)
      return
    end
    sleep_ms(100)
  end
  error("the application never came back after the reset")
end

for _, n in ipairs(nodes) do
  if phase == "flash" then
    test(n.name .. ": 0x10 02 hands over, the bootloader flashes the new image, and it runs", function()
      local want_ver = tonumber(os.getenv("BOOT_VERSION") or "")
      check.truthy(want_ver ~= nil, "BOOT_VERSION names the version built into the image")
      local d = handoff(n)
      local node = n.node or n.name
      local r = flash.program(d, { image = "../nodes/" .. node .. "/build/" .. node .. ".img" })
      check.equal(r.auth, "authenticated", "the boot required the 0x29 proof")
      check.truthy(r.wrapped, "the signed container went as it is")
      -- the blocks the boot advertised: its connection's maximum message, in whole flash words
      -- (512 bytes of data at the default 520, REQ-BOOT-020)
      local block = n.block or 512
      check.equal(r.blocks, math.floor((r.bytes + block - 1) / block), "TransferData blocks of " .. block .. " bytes")
      app_back(d, n)
      check.equal(be32(d:read_did(0xF195)), want_ver, "the image-version DID is the flashed image's")
    end)
  elseif phase == "roundtrip" then
    test(n.name .. ": the handoff, and 0x11 from the boot back to the application", function()
      local d = handoff(n)
      d:reset(1)
      app_back(d, n)
    end)
  else
    error("BOOT_PHASE " .. phase .. ": flash | roundtrip")
  end
end

if rec then
  local c = rec:stop()
  log(string.format("recorded %d frames (%d ours, %d theirs, %d missed, %d dropped) to %s",
    c.frames, c.ours, c.theirs, c.missed, c.dropped, rec_file))
  test("no other tester sent on the nodes' request ids during the run", function()
    local req = {}
    for _, n in ipairs(nodes) do
      if n.bus then req[n.bus .. " " .. string.format("%03X", n.req)] = true end
    end
    local count, first, last = 0, nil, nil
    for line in io.lines(rec_file) do
      -- (t) <bus> <id>#<body> R: a frame this run did not send, whatever its body says — classic
      -- data (`#<data>`), CAN-FD (`##<flags><data>`, h723_node's canfd_net) or remote (`#R<n>`)
      local bus, id = line:match("^%(%S+%) (%S+) (%x+)#%S* R$")
      if bus and req[bus .. " " .. id] then
        count = count + 1
        first = first or line
        last = line
      end
    end
    check.truthy(count == 0, string.format("%d frames on a node's request id came from another tester " ..
      "(first %s, last %s): stop it for the bench (blobly_gw: otad), whatever the transfers did",
      count, tostring(first), tostring(last)))
  end)
end
