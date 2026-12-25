module app

import sig
import ports

// Bench: the H723 telemetry node's FB — quantized counters on the cyclic E2E-protected
// SOME/IP frame (BenchTelem, the same layout as host_someip's), the BenchCmd level and the power
// mode mirrored on the echo, and the E2E-protected command's verdict reported on BenchSafeStatus
// (docs/someip.md target rung).
pub struct Bench {
pub mut:
	ticks u32
}

pub fn (mut fb Bench) on_100ms(inp ports.BenchIn, mut out ports.BenchOut) {
	fb.ticks++
	// quantized to every 4th activation: cyclic resends an unchanged layout
	// 3 of 4 cycles (the mode's distinguishing behavior, as on host)
	q := fb.ticks / 4
	out.bench_load = sig.BenchLoad{
		load: u8(q % 100)
	}
	out.bench_ticks = sig.BenchTicks{
		ticks: q + 0x01020304 // live value in ALL FOUR bytes (offset/endianness proof)
		wraps: u16(q + 1000)
	}
	// the rx round trip: mirror the last received LampCmd level — an echo on the
	// wire proves the whole silicon rx chain (docs/someip.md target rung). The power mode beside it
	// is sysnode's, from the group its PowerStatus is sent to: it proves the event between the ECUs
	out.echo_val = sig.EchoVal{
		level:      inp.lamp_cmd.level
		power_mode: inp.power_status.mode
	}
	// the protected rx path: what arrived and the receive status the bridge gave it, so the
	// bench reads the E2E verdict off the wire (ok 1 / timeout 2 / integrity 3) and the frames
	// the sequence showed missing — the bridge counts in u32 and the wire field is u16, so the
	// count saturates at 0xFFFF rather than wrapping back to a small, healthy-looking number
	lost := inp.lamp_cmd_safe.lost
	out.safe_status = sig.SafeStatus{
		level:   inp.lamp_cmd_safe.level
		verdict: u8(inp.lamp_cmd_safe.status)
		missed:  if lost > 0xFFFF { u16(0xFFFF) } else { u16(lost) }
	}
}
