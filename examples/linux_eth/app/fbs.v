module app

import ports

// the limit until one has come over Ethernet
const default_limit = u32(120)

// Overspeed, on core 1, takes the speed from CAN and the limit from Ethernet, warns on CAN and tells both on
// Ethernet.
pub struct Overspeed {}

pub fn (mut o Overspeed) on_10ms(inp ports.OverspeedIn, mut out ports.OverspeedOut) {
	limit := if inp.limit.kph != 0 { inp.limit.kph } else { default_limit }
	over := inp.speed.kph > limit
	out.warning.on = if over { u32(1) } else { u32(0) }
	out.speed_info.kph = inp.speed.kph
	out.speed_info.limit = limit
	out.speed_info.over = over
}

// Echo, on core 0, sends back what came, each number one higher.
pub struct Echo {}

pub fn (mut e Echo) on_10ms(inp ports.EchoIn, mut out ports.EchoOut) {
	for i in 0 .. 350 {
		out.wave_out.samples[i] = inp.wave_in.samples[i] + 1
	}
}
