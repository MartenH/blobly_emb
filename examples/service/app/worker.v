module app

import ports

// Worker (WORK): does one step per event and reports, on a period of its own, how many it has done,
// how many were lost before they reached it, and whether any came out of order.
pub struct Worker {
pub mut:
	done         u16
	lost         u32
	out_of_order u8
	command      u16
	next         u16
}

pub fn (mut fb Worker) on_step_received(inp ports.WorkerStepIn, mut _ ports.WorkerStepOut) {
	if inp.step.command != fb.command {
		fb.command = inp.step.command
		fb.next = 0
	}
	if inp.step.number != fb.next && inp.step_lost == 0 {
		fb.out_of_order++
	}
	fb.next = inp.step.number + 1
	fb.lost += inp.step_lost
	fb.done++
}

pub fn (mut fb Worker) on_10ms(_ ports.WorkerIn, mut out ports.WorkerOut) {
	out.steps_done.count = fb.done
	out.steps_lost.count = u8(if fb.lost > 255 { u32(255) } else { fb.lost })
	out.out_of_order.count = fb.out_of_order
}
