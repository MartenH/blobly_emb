module main

// Platform entry: open the CAN channel, then hand off to gen.run — the generated COM bus bridge and
// app partitions. Everything else is generated from ecu.toml (+ bus.dbc).
import os
import driver.can
import gen

fn main() {
	ifname := if os.args.len > 1 { os.args[1] } else { 'vcan0' }
	println('service: Job (0x100, KiB) -> Digester -> 0x110 | Command (0x101, steps) -> Dispatcher -> Worker -> 0x111 | Order (0x102, blocks) -> Packer ==pool==> Checker -> 0x112')

	mut ch := can.Channel{}
	if !ch.open(ifname, gen.can0_fd) {
		eprintln('failed to open "${ifname}" — is vcan up? (make vcan)')
		return
	}
	gen.run(ch)
}
