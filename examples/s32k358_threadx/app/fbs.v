module app

import ports

// Function blocks for the s32k358_app showcase — examples/h735_app's FBs, their work constants
// scaled to the S32K358's core. Pure, portable handlers (no board or osal calls), so the SAME
// ecu.toml + FBs generate both a host/sim build and the bare-metal S32K358 target. Each is the usual shape: private state + a periodic handler
// that is a pure function of its input ports to its output ports.
//
// They exist to put a controllable, visible load on the core so the Loom's per-core
// load measurement (loom.Scheduler.load_permille) has something to report over CAN —
// watchable live in blobly_net.

// Governor emits a triangle-wave work command (LCG iteration count) so the synthetic
// load breathes up and down — in blobly_net you watch Load_Core0 rise and fall rather
// than sit flat. One step per 100 ms: ~2.5 s each way, ~5 s a full triangle, slow relative to the
// Loom's 1 s load-averaging window so the reported load tracks the command.
//
// Calibrated for a REALISTIC trace, not a saturated one: on the S32K358 (-Os, CM7_0 at 240 MHz,
// I-cache on) the Load handler measured ~16 µs plus ~12.2 ns per LCG iteration in the trace ring
// (18,500 iterations 241 µs, 42,200 529 µs, 48,000 626 µs), so a full 1 ms slot is ~80,000
// iterations. iters_max = 30.7k keeps the Load handler at ≤~40 % of its slot,
// so the core sits at ≥60 % idle across the whole sweep — a healthy system, not a pegged one. The
// one anomaly is a periodic SPIKE injected by the Load handler (see below), not a sustained
// overload. (h735_app's constants are about three times these: its M7 runs 550 MHz.)
pub const iters_min = u32(15_300) // breathing floor: ~20 % of the 1 ms slot (~80 % idle)
pub const iters_max = u32(30_700) // breathing peak: ~40 % of the 1 ms slot (~60 % idle)
pub const iters_step = u32(640) // one step / 100 ms -> a slow, watchable sweep
pub const iters_spike = u32(44_000) // ~550 us: one slow run, just past the 500 us trace budget
pub const spike_every = u32(512) // inject the spike every ~512 Load runs (~0.5 s)

// Breathe between iters_min and iters_max (not down to 0), so the core stays a realistic
// 60–80 % idle across the whole sweep — a healthy busy system, never pegged, never dead.
pub struct Governor {
pub mut:
	rising bool = true
}

// The sweep's place is LoadCmd itself, read back each pass: it is persisted (ecu.toml), so after a
// reset the sweep goes on from the value last journaled. 0 is a journal that holds none yet.
pub fn (mut g Governor) on_100ms(inp ports.GovernorIn, mut out ports.GovernorOut) {
	mut iters := inp.load_cmd.iters
	if iters < iters_min || iters > iters_max {
		iters = iters_min // start mid-load, not idle
	}
	if g.rising {
		iters += iters_step
		if iters >= iters_max {
			iters = iters_max
			g.rising = false
		}
	} else {
		iters -= iters_step
		if iters <= iters_min {
			iters = iters_min
			g.rising = true
		}
	}
	out.load_cmd.iters = iters
}

// Load is a compute-bound FB: it burns the commanded number of LCG rounds, consuming a
// controllable slice of the core. That CPU time is exactly what the Loom accounts as
// processor load. Most runs stay well inside the 1 ms slot (≥60 % idle); every
// spike_every-th run injects a one-off ~550 us spike that exceeds [trace].trigger.
// budget_us, so the flight recorder has a realistic rare anomaly to freeze around —
// mostly-idle timeline with a single outlined overrun in the middle. The accumulator is
// published as Workload so the work is observed and the compiler can't elide the loop.
pub struct Load {
pub mut:
	acc u32 = 1
	n   u32
}

pub fn (mut l Load) on_1ms(inp ports.LoadIn, mut out ports.LoadOut) {
	l.n++
	mut iters := inp.load_cmd.iters
	if l.n % spike_every == 0 {
		iters = iters_spike // periodic overrun: the trace trigger fires here
	}
	mut a := l.acc
	for _ in 0 .. iters {
		a = a * 1664525 + 1013904223
	}
	l.acc = a
	out.workload.v = a
}

// Heartbeat is a cheap "I'm alive" FB — a periodic counter. Stands in for a real
// low-rate application handler and proves the schedule keeps ticking even while the
// Load FB is hammering the core.
pub struct Heartbeat {
pub mut:
	ticks u32
}

pub fn (mut h Heartbeat) on_100ms(inp ports.HeartbeatIn, mut out ports.HeartbeatOut) {
	h.ticks++
}
