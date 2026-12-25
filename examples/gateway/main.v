module main

// Platform entry for a three-bus gateway: open the CAN channels and hand off to gen.run — the
// generated per-bus COM bridges + the app partition. The interface names are a platform binding,
// so they live here (the no-heap exempt entry), not in generated config. Override at the CLI:
// `bin/app vcan0 vcan1 vcan2`.
//
// gen.run's signature has one channel per bus, sorted by name (can0, can1, can2).

import os
import driver.can
import gen

fn open_bus(iface string, fd bool) ?can.Channel {
	mut c := can.Channel{}
	if !c.open(iface, fd) {
		eprintln('failed to open ${iface} — is vcan up? (make vcan)')
		return none
	}
	return c
}

fn main() {
	if0 := if os.args.len > 1 { os.args[1] } else { 'vcan0' }
	if1 := if os.args.len > 2 { os.args[2] } else { 'vcan1' }
	if2 := if os.args.len > 3 { os.args[3] } else { 'vcan2' }
	println('gateway: ${if0} (in: VehicleSpeed, routed frames) | mon@c1 SpeedMonitor | ${if1} (out: WarnLamp, routes) | ${if2}@c1 (out: RemoteSpeed)')

	c0 := open_bus(if0, gen.can0_fd) or { return }
	c1 := open_bus(if1, gen.can1_fd) or { return }
	c2 := open_bus(if2, gen.can2_fd) or { return }
	gen.run(c0, c1, c2)
}
