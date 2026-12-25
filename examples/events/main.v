module main

// Platform entry: open the CAN channel, then hand off to gen.run — the generated COM bus bridge and
// app partitions. Everything else is generated from ecu.toml (+ bus.dbc).
import os
import driver.can
import gen

fn main() {
	ifname := if os.args.len > 1 { os.args[1] } else { 'vcan0' }
	println('events: Command (0x100, u16 steps) -> Dispatcher@c0 -> Step events -> Worker@c1 -> Progress (0x110)')

	mut ch := can.Channel{}
	if !ch.open(ifname, gen.can0_fd) {
		eprintln('failed to open "${ifname}" — is vcan up? (make vcan)')
		return
	}
	gen.run(ch)
}
