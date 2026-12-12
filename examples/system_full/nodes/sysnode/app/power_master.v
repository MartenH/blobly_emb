module app

import ecu.power
import sig
import ports

const power_tick_ms = u32(20)

// PowerMaster: the car's power mode (docs/vehicle-power.md), decided by ecu/power and sent on
// compute as PowerMode and on edge as PowerModeE. Its clock is its own activations, one per 20 ms.
// Its inputs are the bench stand-in's requests, PowerInput.
pub struct PowerMaster {
pub mut:
	m     power.Master
	bench power.StandIn
	now   u32
}

pub fn (mut fb PowerMaster) on_20ms(inp ports.PowerMasterIn, mut out ports.PowerMasterOut) {
	fb.now += power_tick_ms
	mode := fb.m.step(fb.now, fb.bench.take(inp.power_input.request), power.Timing{
		comfort_ms:   60000
		after_run_ms: 5000
	})
	out.power_mode = sig.PowerMode{
		mode: u32(mode)
	}
	out.power_mode_e = sig.PowerModeE{
		mode: u32(mode)
	}
}
