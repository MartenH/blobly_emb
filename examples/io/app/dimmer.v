module app

import ports

// Dimmer: the analog input sets the fan's duty, and LedHi lights above mid-scale. A 12-bit
// converter reads 0..4095 and the signal is that raw count: scaling it is the app's business,
// above the driver (REQ-IO-019). The duty goes out in permille, 0..1000.
pub struct Dimmer {
pub mut:
	duty u16
}

pub fn (mut fb Dimmer) on_10ms(inp ports.DimmerIn, mut out ports.DimmerOut) {
	fb.duty = u16(u32(inp.pot_volt.count) * 1000 / 4095)
	out.fan_duty.duty = fb.duty
	out.led_hi.on = inp.pot_volt.count > 2048
}
