module can

import time

// The CAN driver port with a tester in place of the bus (can_errors_test.v): it reads one data
// identifier over ISO-TP, prints the bytes of the answer and ends the program. The counts it keeps are
// two numbers whose bytes all differ.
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
	asked bool
	grant bool // the first frame came: grant the rest
}

pub fn (mut c Channel) open(ifname string, fd_mode bool) bool {
	c.start = time.sys_mono_now()
	return true
}

pub fn (mut c Channel) recv(mut f Frame) bool {
	if !c.asked && time.sys_mono_now() - c.start > 50_000_000 {
		c.asked = true
		f.data[0], f.data[1], f.data[2], f.data[3] = 0x03, 0x22, 0x01, 0x22
	} else if c.grant {
		c.grant = false
		f.data[0], f.data[1], f.data[2], f.data[3] = 0x30, 0, 0, 0
	} else {
		return false
	}
	f.id = 0x7B0
	f.len = 8
	f.ext = false
	return true
}

pub fn (mut c Channel) send(f Frame) bool {
	if f.id != 0x7B8 {
		return true
	}
	if f.data[0] >> 4 == 1 {
		print_bytes(f, 2, 8) // the first frame, behind its length
		c.grant = true
		return true
	}
	print_bytes(f, 1, 6) // the consecutive frame, or whatever came instead
	flush_stdout()
	exit(0)
}

fn print_bytes(f Frame, from int, to int) {
	for i in from .. to {
		println('answer ${f.data[i].hex()}')
	}
}

pub fn (c Channel) tx_ready() bool {
	return true
}

pub fn (c Channel) tx_idle() bool {
	return true
}

pub fn (c Channel) rx_seen() (u32, u32) {
	return 0, 0
}

pub fn (c Channel) rx_overruns() u32 {
	return 0x01020304
}

pub fn (c Channel) busoff_recoveries() u32 {
	return 0x0A0B0C0D
}

pub fn (mut c Channel) close() {
}
