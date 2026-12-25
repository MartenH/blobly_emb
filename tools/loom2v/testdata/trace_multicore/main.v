module main

// The entry an application has: open the trace bus and hand off to the generated run(ch).
import driver.can
import gen

fn main() {
	mut ch := can.Channel{}
	if ch.open('vcan0', gen.can0_fd) {
		gen.run(ch)
	}
}
