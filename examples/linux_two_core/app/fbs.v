module app

import ports

// The node's function blocks, both cores' in one module: an FB moves between the cores by its thread
// line in ecu.toml.

const limit_kph = u32(120)

// Overspeed answers the bus: a warning while the last speed received is over the limit.
pub struct Overspeed {}

pub fn (mut o Overspeed) on_10ms(inp ports.OverspeedIn, mut out ports.OverspeedOut) {
	out.warning.on = if inp.speed.kph > limit_kph { u32(1) } else { u32(0) }
}

// StartCounter adds one to the persisted count, once in each run.
pub struct StartCounter {
pub mut:
	n u32
}

pub fn (mut s StartCounter) on_100ms(inp ports.StartCounterIn, mut out ports.StartCounterOut) {
	if s.n == 0 {
		s.n = inp.start_count.n + 1
	}
	out.start_count.n = s.n
	out.starts.n = s.n
}

// mix binds a value's words: one whose words came from two publishes does not satisfy it.
fn mix(a u32, b u32) u32 {
	return ~((a * u32(0x9E3779B1)) ^ (b * u32(0x85EBCA6B)))
}

// Ping, on core 0, sends a count down every millisecond with what it has found wrong coming up.
pub struct Ping {
pub mut:
	seq    u32
	last   u32
	up_bad u32
}

pub fn (mut p Ping) on_1ms(inp ports.PingIn, mut out ports.PingOut) {
	u := inp.up
	if u.seq == 0 && u.chk == 0 {
		// nothing published yet: the port's default
	} else if u.chk != mix(u.seq, 0) || u.seq < p.last {
		p.up_bad++
	} else {
		p.last = u.seq
	}
	p.seq++
	out.down.seq = p.seq
	out.down.up_bad = p.up_bad
	out.down.chk = mix(p.seq, p.up_bad)
}

// Pong, on core 1, judges each value from core 0 and sends its own count up.
pub struct Pong {
pub mut:
	seq    u32
	last   u32
	seen   u32
	bad    u32
	up_bad u32
}

pub fn (mut p Pong) on_1ms(inp ports.PongIn, mut out ports.PongOut) {
	d := inp.down
	if d.seq == 0 && d.chk == 0 {
		// nothing published yet
	} else if d.chk != mix(d.seq, d.up_bad) || d.seq < p.last {
		p.seen++
		p.bad++
	} else {
		p.seen++
		p.last = d.seq
		p.up_bad = d.up_bad
	}
	p.seq++
	out.up.seq = p.seq
	out.up.chk = mix(p.seq, 0)
	out.verdict.seen = p.seen
	out.verdict.bad = p.bad + p.up_bad
}

// Worker computes for much longer than Pong's period in one call.
pub struct Worker {
pub mut:
	acc    u32 = 1
	rounds u32
}

pub fn (mut w Worker) on_100ms(inp ports.WorkerIn, mut out ports.WorkerOut) {
	mut a := w.acc
	for _ in 0 .. 20_000_000 {
		a = a * 1664525 + 1013904223
	}
	w.acc = a
	w.rounds++
	out.work.rounds = w.rounds
	out.work.acc = a
}
