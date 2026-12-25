module main

// Platform entry: open the CAN channel, then hand off to gen.run — the generated COM bus bridge and
// app partitions. Everything else is generated from ecu.toml (+ bus.dbc).
import os
import driver.can
import gen

fn main() {
	ifname := if os.args.len > 1 { os.args[1] } else { 'vcan0' }
	println('blocks: Order (0x100, u16 blocks) -> Packer@c1 ==pool==> Checker@c0 -> Reporter@c0 -> Progress (0x110)')

	mut ch := can.Channel{}
	if !ch.open(ifname, gen.can0_fd) {
		eprintln('failed to open "${ifname}" — is vcan up? (make vcan)')
		return
	}
	gen.run(ch)
}
