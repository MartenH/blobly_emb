module app

import ports
import sig

// Watch: prints what a handler sees each time the frame's status moves, and a line for every
// dispatch whose signals are not of one frame; ends the program at the timeout.
pub struct Watch {
pub mut:
	seen bool
	last sig.RxStatus
	oks  int
	torn int
}

pub fn (mut fb Watch) on_1ms(inp ports.WatchIn, mut out ports.WatchOut) {
	a, b, m := inp.speed_a, inp.speed_b, inp.mode
	if a.status != b.status || a.status != m.status || u32(a.lost) != b.lost || a.v != b.v
		|| u8(a.v) != m.m {
		fb.torn++
	}
	if a.status == .ok {
		fb.oks++
	}
	if !fb.seen || a.status != fb.last {
		fb.seen = true
		fb.last = a.status
		print('watch ${a.status}\n') // one write: println's two let another thread's line in between
		if a.status == .timeout {
			print('torn ${fb.torn} oks ${fb.oks > 100}\n')
			flush_stdout()
			exit(0)
		}
	}
}
