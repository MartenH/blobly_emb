module app

import ports
import sig

// Alone: reads one signal of the frame, from a cell of its own.
pub struct Alone {
pub mut:
	last sig.RxStatus
}

pub fn (mut fb Alone) on_1ms(inp ports.AloneIn, mut out ports.AloneOut) {
	if inp.speed_b.status != fb.last {
		fb.last = inp.speed_b.status
		print('alone ${fb.last}\n') // one write: println's two let another thread's line in between
	}
}
