module can

import time
import comm.e2e

// The CAN driver port with a script in place of the bus, so the generated node runs where there is
// no vcan: 50 ms of silence, 400 frames a millisecond apart whose three signals carry one number,
// one frame whose checksum is wrong, then nothing.
pub const max_dlc = u8(64)

pub struct Frame {
pub mut:
	id   u32
	len  u8
	data [64]u8
	ext  bool
}

pub struct Channel {
mut:
	start u64
	sent  int
	tx    e2e.TxState
}

pub fn (mut c Channel) open(ifname string, fd_mode bool) bool {
	c.start = time.sys_mono_now()
	return true
}

pub fn (mut c Channel) recv(mut f Frame) bool {
	ms := int((time.sys_mono_now() - c.start) / 1_000_000) - 50
	if c.sent >= ms || c.sent > 400 {
		return false
	}
	c.sent++
	n := u16(1000 + c.sent)
	f.id = 257
	f.len = 8
	f.ext = false
	f.data[0], f.data[1] = u8(n), u8(n >> 8)
	f.data[2], f.data[3] = u8(n), u8(n >> 8)
	f.data[4], f.data[5] = u8(n), 0
	c.tx.protect(&f.data[0], 8, 0x21, 7, 6)
	if c.sent > 400 {
		f.data[7] ^= 0xFF
	}
	return true
}

pub fn (mut c Channel) send(f Frame) bool {
	return true
}

pub fn (c Channel) tx_ready() bool {
	return true
}

pub fn (c Channel) tx_idle() bool {
	return true
}

pub fn (c Channel) rx_seen() (u32, u32) {
	return u32(c.sent), 257
}

pub fn (c Channel) rx_overruns() u32 {
	return 0
}

pub fn (c Channel) busoff_recoveries() u32 {
	return 0
}

pub fn (mut c Channel) close() {
}
