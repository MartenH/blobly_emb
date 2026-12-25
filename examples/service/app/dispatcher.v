module app

import sig
import ports

// Dispatcher (FRONT): each Command asks for a number of steps; it sends that many Step events. It
// has no period: it runs when a Command has arrived, once for each.
pub struct Dispatcher {
pub mut:
	commands u16
}

pub fn (mut fb Dispatcher) on_command_received(inp ports.DispatcherCommandIn, mut out ports.DispatcherCommandOut) {
	fb.commands++
	for n in u16(0) .. inp.command.steps {
		// false once the queue's 32 are used up in this run; what does not fit is counted as lost
		out.step.send(sig.Step{ command: fb.commands, number: n })
	}
}
