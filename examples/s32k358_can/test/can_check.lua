-- @project s32k358_can.blobnet
-- examples/s32k358_can on the FRDM-A-S32K358, asked from its J15 bus what the FlexCAN driver
-- promises (driver/can/can_port.h): the image echoes frames, sends a heartbeat on 0x6F3 and answers
-- commands on 0x6F0 (main.v's header gives the protocol). Bench only: can_bench.sh runs it, with
-- the board flashed and J15 on BLOB_S32K358_CAN. With BLOB_S32K358_SHORT set (can_bench.sh
-- --busoff) the last two tests ask for CANH to be shorted to CANL on J15, by hand.
-- No @verifies tag here: tools/trace would read one as a host test; the bench checks in
-- requirements/verifications.toml link these to their requirements.

local CH = "CAN"
local CTL, STATUS, BURST, BEAT = 0x6F0, 0x6F1, 0x6F2, 0x6F3

-- every frame queued now, read away
local function drain()
  while bus.recv(CH, 0) do end
end

-- the status bytes (main.v: command, mode, rx_overruns, busoff_recoveries, flags, g_can_fault)
local function parse_status(f)
  local d = f.data
  return { op = d:byte(1), fd = d:byte(2) == 1, overruns = u16be(d, 3), recoveries = u16be(d, 5),
           flags = d:byte(7), can_fault = d:byte(8), frame = f }
end

-- the first 0x6F1 frame answering command op within ms, every other frame skipped
local function answer(op, ms)
  local deadline = now_ms() + ms
  while now_ms() < deadline do
    local f = bus.recv(CH, math.max(1, math.floor(deadline - now_ms())))
    if f and f.id == STATUS and not f.ext and f.data:byte(1) == op then return f end
  end
  error(string.format("no answer to command 0x%02X on 0x%03X within %d ms", op, STATUS, ms), 0)
end

-- a command, classic and zero-padded to 8 bytes (the image reads its control frame in either mode)
local function send_command(op, args)
  local payload = string.char(op) .. (args or "")
  bus.send(CH, CTL, payload .. string.rep("\0", 8 - #payload), { format = "classic" })
end

local function command(op, args, ms)
  send_command(op, args)
  return parse_status(answer(op, ms or 1000))
end

-- a payload of n bytes, each its index plus seed
local function pattern(n, seed)
  local t = {}
  for i = 1, n do t[i] = (i - 1 + seed) % 256 end
  return frombytes(t)
end

-- sends one frame and expects its echo: id + 1, the same width and payload, and the format the
-- image's channel sends in
local function echoes(id, ext, data, format, want_fd)
  drain()
  bus.send(CH, id, data, { ext = ext, format = format })
  local mask = ext and 0x1FFFFFFF or 0x7FF
  local f = expect(CH, (id + 1) & mask, 500, { ext = ext })
  local what = string.format("%s id 0x%X, %d bytes, sent %s", ext and "29-bit" or "11-bit", id, #data, format)
  check.equal(f.ext, ext, what .. ": the echo keeps the width")
  check.equal(tohex(f.data), tohex(data), what .. ": the echo keeps the payload")
  check.equal(f.fd, want_fd, what .. ": the echo is " .. (want_fd and "CAN-FD" or "classic"))
  if want_fd then check.truthy(f.brs, what .. ": the CAN-FD echo switches its bit rate") end
end

test("the node is alive: 0x6F3 every 100 ms, counting", function()
  drain()
  local n, prev, steps = 0, nil, 0
  local t0 = now_ms()
  while now_ms() - t0 < 2000 do
    local f = bus.recv(CH, 50)
    if f and f.id == BEAT and not f.ext then
      n = n + 1
      local c = f.data:byte(1)
      if prev and c == (prev + 1) % 256 then steps = steps + 1 end
      prev = c
    end
  end
  -- 20 sent; an adapter may hand frames over in batches (a CANsub held some for 0.4 s)
  check.between(n, 16, 24, "0x6F3 frames in 2 s")
  check.equal(steps, n - 1, "each 0x6F3 counts one past the last")
end)

test("open classic: the status says so, and nothing is wrong on the board", function()
  local s = command(0x01)
  check.equal(s.fd, false, "the image opened FlexCAN0 classic")
  check.equal(s.can_fault, 0, "g_can_fault (board.c CAN_FAULT_*)")
end)

test("classic: 11- and 29-bit frames come back with id + 1, width and payload kept", function()
  command(0x01)
  for _, n in ipairs({ 0, 1, 7, 8 }) do
    echoes(0x123, false, pattern(n, 0x10), "classic", false)
    echoes(0x1234567, true, pattern(n, 0x20), "classic", false)
  end
  echoes(0x7FE, false, pattern(8, 0x30), "classic", false)
  echoes(0x1FFFFFFE, true, pattern(8, 0x40), "classic", false)
  echoes(0x000, false, pattern(8, 0x50), "classic", false)
  echoes(0x00000000, true, pattern(8, 0x60), "classic", false)
end)

test("CAN-FD: 11- and 29-bit frames come back as CAN-FD, width and payload kept", function()
  local s = command(0x02)
  check.equal(s.fd, true, "the image opened FlexCAN0 in CAN-FD mode")
  local ok, err = pcall(function()
    for _, n in ipairs({ 8, 12, 16, 20, 24, 32, 48, 64 }) do
      echoes(0x2A0, false, pattern(n, n), "fd_brs", true)
      echoes(0x18DA00F1, true, pattern(n, n + 1), "fd_brs", true)
    end
    -- a classic frame reaches a CAN-FD channel too, and its echo goes out in the channel's format
    echoes(0x2A2, false, pattern(8, 0x70), "classic", true)
    echoes(0x18DA00F3, true, pattern(8, 0x71), "classic", true)
  end)
  command(0x01)
  if not ok then error(err, 0) end
end)

test("tx_idle is the wire: false right after the last send, true once it is out", function()
  command(0x01)
  drain()
  send_command(0x05, string.char(8))
  local idx = {}
  local deadline = now_ms() + 2000
  local reply
  while now_ms() < deadline and not reply do
    local f = bus.recv(CH, 50)
    if f and not f.ext and f.id == BURST then idx[#idx + 1] = f.data:byte(1) end
    if f and not f.ext and f.id == STATUS and f.data:byte(1) == 0x05 then reply = f end
  end
  check.truthy(reply ~= nil, "the burst's answer on 0x6F1")
  local d = reply.data
  local took = (d:byte(5) << 24) | (d:byte(6) << 16) | (d:byte(7) << 8) | d:byte(8)
  log(string.format("burst: %d sent, tx_idle %d just after the last send, %d at the end, %d us until idle",
    d:byte(2), d:byte(3), d:byte(4), took))
  check.equal(d:byte(2), 8, "frames the image sent")
  check.equal(#idx, 8, "0x6F2 frames heard before the answer")
  for i = 1, #idx do check.equal(idx[i], i - 1, "0x6F2 frames in the order sent") end
  check.equal(d:byte(3), 0, "tx_idle just after the last send (the frame is still in the controller)")
  check.equal(d:byte(4), 1, "tx_idle once the controller is done")
  -- an 8-byte classic frame is at least 108 bits on the wire: 216 us at 500 kbit/s
  check.truthy(took >= 216, string.format("tx_idle came %d us after the last send, under one frame's time", took))
end)

test("a burst faster than the drain is counted in rx_overruns", function()
  command(0x01)
  local before = command(0x03).overruns
  drain()
  -- the image reads nothing for 1.5 s; 64 frames are three times its enhanced Rx FIFO
  send_command(0x04, string.char(0x05, 0xDC))
  for i = 0, 63 do bus.send(CH, 0x300, pattern(8, i), { format = "classic" }) end
  local s = parse_status(answer(0x04, 5000))
  log(string.format("rx_overruns %d before the burst, %d after", before, s.overruns))
  check.truthy(s.overruns > before, "rx_overruns rose: the frames the FIFO could not hold are counted")
  sleep_ms(200)
  drain()
end)

if os.getenv("BLOB_S32K358_SHORT") then
  -- the next heartbeat gap of gap_ms within ms; returns the time of the last heartbeat before it
  local function await_gap(gap_ms, ms)
    local deadline = now_ms() + ms
    local last = now_ms()
    while now_ms() < deadline do
      local f = bus.recv(CH, 20)
      if f and f.id == BEAT and not f.ext then last = f.t_ms end
      if now_ms() - last >= gap_ms then return last end
    end
    error(string.format("0x%03X never paused for %d ms within %d ms: no short seen", BEAT, gap_ms, ms), 0)
  end

  test("bus-off: a short on J15 is recovered from and counted", function()
    command(0x01)
    local before = command(0x03).recoveries
    log(">>> short CANH to CANL on J15 for about a second, then remove it (60 s to start)")
    await_gap(300, 60000)
    log(">>> short seen; remove it")
    local back = expect(CH, BEAT, 30000, { ext = false })
    check.truthy(back ~= nil, "the heartbeat came back")
    local after = command(0x03).recoveries
    log(string.format("busoff_recoveries %d before the short, %d after", before, after))
    check.truthy(after >= before + 1, "busoff_recoveries rose")
  end)

  test("a deliberate close is not undone by recovery", function()
    command(0x01)
    command(0x06, string.char(1))
    log(">>> short CANH to CANL on J15 again, and remove it within 4 s")
    local last = await_gap(300, 60000)
    log(">>> short seen; remove it within 4 s")
    -- the image closes 50 ms after a frame first stays pending in the short (the next heartbeat
    -- at the latest, so within ~150 ms), stays closed 5 s and opens again: its first frame
    -- after the gap must be that answer, and nothing it had pending may have gone out before it
    local first
    local deadline = now_ms() + 15000
    while now_ms() < deadline and not first do
      local f = bus.recv(CH, 50)
      if f and f.t_ms > last then first = f end
    end
    check.truthy(first ~= nil, "a frame from the image after the short")
    check.equal(first.id, STATUS, string.format("the first frame after the close (0x%03X)", first.id))
    local s = parse_status(first)
    check.equal(s.op, 0x06, "the first frame after the close is the stall close's answer")
    check.equal(s.flags & 1, 1, "flag: the stall close ran")
    check.equal(s.recoveries, 0, "busoff_recoveries since the open after the close")
    local gap = first.t_ms - last
    log(string.format("closed: %d ms from the last heartbeat to the answer", math.floor(gap)))
    check.truthy(gap >= 4900, "the channel stayed closed its 5 s")
    expect(CH, BEAT, 1000, { ext = false })
  end)
end
