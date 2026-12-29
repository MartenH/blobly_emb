module app

import ports

// The FBs that cross the cores. XcoreCheck and BusAnswer run on CM7_0 with the FBs in fbs.v; SatLoad,
// SatChurn, SatCheck and BusAsk run on CM7_2 (ecu.toml partition "sat", the image ../s32k358_cm7_2_app).
// One app module for the node: an FB moves between the cores by its thread line.
//
// Between them they check both directions of the cross-core channels with values that say when
// they were mixed from two publishes, and put the verdict on CAN (XcoreFrame) and in the shared
// window, where bench_test.sh reads it over SWD.

// what SatChurn multiplies its count by, and XcoreCheck checks against
const stress_k = u32(2654435761)

// own_chk is the word that binds an OwnBeat's other three: a read whose words came from two
// publishes does not satisfy it, whichever of them moved between the two.
fn own_chk(seq u32, up_reads u32, up_bad u32) u32 {
	return ~(seq ^ (up_reads * u32(0x9E3779B1)) ^ (up_bad * u32(0x85EBCA6B)))
}

// XcoreCheck takes CM7_2's SatStress every millisecond: a value whose chk is not k * stress_k was
// torn, one whose k is below the last was older than the one before. It publishes OwnBeat back
// down: its own count, what it has counted, and own_chk of the three, for SatCheck's check of
// this direction.
pub struct XcoreCheck {
pub mut:
	seq      u32
	last_k   u32
	up_reads u32 // SatStress values taken, each counted once
	up_bad   u32 // of the reads, torn or older than the one before
}

pub fn (mut x XcoreCheck) on_1ms(inp ports.XcoreCheckIn, mut out ports.XcoreCheckOut) {
	k := inp.sat_stress.k
	if inp.sat_stress.chk != k * stress_k || k < x.last_k {
		x.up_bad++
	} else if k != x.last_k {
		x.up_reads++
		x.last_k = k
	}
	x.seq++
	out.own_beat.seq = x.seq
	out.own_beat.chk = own_chk(x.seq, x.up_reads, x.up_bad)
	out.own_beat.up_reads = x.up_reads
	out.own_beat.up_bad = x.up_bad
}

// SatLoad is CM7_2's steady work: an LCG window every 10 ms, short enough that the pass it runs in,
// SatChurn's longest spin included, ends inside its millisecond. Its count and accumulator are
// published as SatCount, which CM7_0 sends on CAN.
pub struct SatLoad {
pub mut:
	acc u32 = 1
	n   u32
}

pub fn (mut l SatLoad) on_10ms(inp ports.SatLoadIn, mut out ports.SatLoadOut) {
	mut a := l.acc
	for _ in 0 .. 40_000 {
		a = a * 1664525 + 1013904223
	}
	l.acc = a
	l.n++
	out.sat_count.n = l.n
	out.sat_count.acc = a
}

// SatChurn publishes SatStress every 2 ms after a spin of 0 to 20,000 steps that differs every
// time, so the instant of the publish, and of SatCheck's read after it, moves against CM7_0's
// tick: the two cores' ticks come from one clock and would otherwise keep one phase.
pub struct SatChurn {
pub mut:
	acc u32 = 1
	k   u32
}

pub fn (mut c SatChurn) on_2ms(inp ports.SatChurnIn, mut out ports.SatChurnOut) {
	mut a := c.acc
	spin := (a >> 16) % 20_000
	for _ in 0 .. spin {
		a = a * 1664525 + 1013904223
	}
	c.acc = a * 1664525 + 1013904223
	c.k++
	out.sat_stress.k = c.k
	out.sat_stress.chk = c.k * stress_k
}

// SatCheck takes CM7_0's OwnBeat every millisecond: a value whose chk is not own_chk of its other
// three words was torn, one
// whose seq is below the last was older than the one before. XcoreBad is the node's verdict: bad
// counts those and what XcoreCheck counted in the other direction, seen the reads it has judged,
// one a millisecond while this core keeps its schedule.
pub struct SatCheck {
pub mut:
	last   u32
	seen   u32 // reads judged: every one that found a published OwnBeat
	bad    u32 // of those, torn or older than the one before
	up_bad u32 // XcoreCheck's count, from the newest OwnBeat
}

pub fn (mut s SatCheck) on_1ms(inp ports.SatCheckIn, mut out ports.SatCheckOut) {
	b := inp.own_beat
	if b.seq == 0 && b.chk == 0 {
		// nothing published yet: the port's default
	} else if b.chk != own_chk(b.seq, b.up_reads, b.up_bad) || b.seq < s.last {
		s.seen++
		s.bad++
	} else {
		s.seen++
		s.last = b.seq
		s.up_bad = b.up_bad
	}
	out.xcore_bad.bad = s.bad + s.up_bad
	out.xcore_bad.seen = s.seen
}

// BusAsk asks for a number on can1, CM7_2's own bus, until it hears that one answered there, and then for
// the next: a turn, which CM7_0 has its part in (BusAnswer).
pub struct BusAsk {
pub mut:
	n     u32
	bad   u32 // passes that found the answer late, damaged or of another turn, and answers lost on the way
	lost  u16
	heard bool // an answer has come: before the first one there is none to judge
}

pub fn (mut b BusAsk) on_10ms(inp ports.BusAskIn, mut out ports.BusAskOut) {
	a := inp.answer_heard
	behind := u16(b.n) - a.n
	if a.status == .ok && behind <= 1 {
		b.heard = true
		if behind == 0 {
			b.n++
		}
	} else if b.heard {
		b.bad++
	}
	b.bad += u32(u16(a.lost - b.lost))
	b.lost = a.lost
	out.ask.n = b.n
	out.bus_turns.n = b.n
	out.bus_turns.bad = b.bad
}

// BusAnswer answers with the number it hears asked, and with no new one while its own check of the answers
// on that bus fails.
pub struct BusAnswer {
pub mut:
	n u16
}

pub fn (mut b BusAnswer) on_10ms(inp ports.BusAnswerIn, mut out ports.BusAnswerOut) {
	own := inp.answer_heard.status
	if inp.ask_heard.status == .ok && own != .integrity && own != .timeout {
		b.n = u16(inp.ask_heard.n)
	}
	out.answer.n = b.n
}
