module main

// The entry an application has: open both buses and hand off to the generated run(can0, can1) — a
// channel per bus in name order, the trace bus included though it has no bridge of its own.
import driver.can
import gen

fn main() {
	mut app_bus := can.Channel{}
	mut trace_bus := can.Channel{}
	if app_bus.open('vcan0', gen.can0_fd) && trace_bus.open('vcan1', gen.can1_fd) {
		gen.run(app_bus, trace_bus)
	}
}
