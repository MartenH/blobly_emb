module app

import ports
import sig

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

// stuck_passes: a count the other core raises every millisecond has stopped when so many passes in a
// row, half a second of them, found it where it was. A few do on any PC: the two cores' milliseconds drift.
const stuck_passes = u32(500)

// Count is what one core has seen of the count the other one sends it.
struct Count {
mut:
	last u32
	same u32
}

// wrong: the value read is torn, older than one read before, or has stopped. whole = its chk holds, or
// nothing has been published yet and it is the port's default.
fn (mut c Count) wrong(seq u32, whole bool) bool {
	if !whole || seq < c.last {
		return true
	}
	c.same = if seq == c.last { c.same + 1 } else { u32(0) }
	c.last = seq
	return c.same > stuck_passes
}

// Ping, on core 0, sends a count down every millisecond with what it has found wrong coming up.
pub struct Ping {
pub mut:
	seq    u32
	up     Count
	up_bad u32
}

pub fn (mut p Ping) on_1ms(inp ports.PingIn, mut out ports.PingOut) {
	u := inp.up
	if p.up.wrong(u.seq, u.chk == mix(u.seq, 0) || (u.seq == 0 && u.chk == 0)) {
		p.up_bad++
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
	down   Count
	seen   u32
	bad    u32
	up_bad u32
}

pub fn (mut p Pong) on_1ms(inp ports.PongIn, mut out ports.PongOut) {
	d := inp.down
	if p.down.wrong(d.seq, d.chk == mix(d.seq, d.up_bad) || (d.seq == 0 && d.chk == 0)) {
		p.bad++
	} else {
		p.up_bad = d.up_bad
	}
	p.seen++
	p.seq++
	out.up.seq = p.seq
	out.up.chk = mix(p.seq, 0)
	out.verdict.seen = p.seen
	out.verdict.bad = p.bad + p.up_bad
}

// Dial, on core 1, turns the fan up with the knob, both on core 0's pins: a duty in permille from a
// 12-bit count. With the knob at its end the node needs its networks no longer.
pub struct Dial {}

pub fn (mut d Dial) on_10ms(inp ports.DialIn, mut out ports.DialOut) {
	out.fan.duty = inp.knob.count / 4
	out.awake.on = inp.knob.count < 4095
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

// hang_order: an order that is never answered. The loop it runs into ends with the node's restart, by the
// watchdog (docs/watchdog.md): test/bus_test.py sends it.
const hang_order = u32(0xFFFF_FFFF)

// Clerk, on core 1, answers each order from the bus.
pub struct Clerk {
pub mut:
	missed u32
}

pub fn (mut c Clerk) on_order_received(inp ports.ClerkOrderIn, mut out ports.ClerkOrderOut) {
	c.missed += inp.order_lost
	for inp.order.n == hang_order {}
	out.done.send(sig.Done{ n: inp.order.n, missed: c.missed, chk: mix(inp.order.n, c.missed) })
}

// Tally, on core 0, holds the answers against the orders, which count up from 1 in each run.
pub struct Tally {
pub mut:
	last   u32
	taken  u32
	lost   u32
	missed u32 // the last answer's
	wrong  bool
}

pub fn (mut t Tally) on_done_received(inp ports.TallyDoneIn, mut out ports.TallyDoneOut) {
	d := inp.done
	lost := d.missed - t.missed + inp.done_lost
	if d.n != t.last + lost + 1 || d.chk != mix(d.n, d.missed) {
		t.wrong = true
	}
	if !t.wrong {
		t.last = d.n
		t.taken++
		t.lost += lost
		t.missed = d.missed
	}
	out.orders.taken = t.taken
	out.orders.lost = t.lost
}

// NearSide, on core 1, answers core 1's bus.
pub struct NearSide {}

pub fn (mut f NearSide) on_10ms(inp ports.NearSideIn, mut out ports.NearSideOut) {
	out.near_back.n = inp.near.n + 1
}

// FarSide, on core 0, answers the same bus.
pub struct FarSide {}

pub fn (mut f FarSide) on_10ms(inp ports.FarSideIn, mut out ports.FarSideOut) {
	out.far_back.n = inp.far.n + 1
	out.far_status.code = u8(inp.far.status)
}
