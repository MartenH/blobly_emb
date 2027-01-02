module app

import ecu.power
import ports

pub struct PowertrainCtrl {
pub mut:
	ticks u32
	acc   u32 = 1
	mode  power.Received // the power-mode frame as received (Q7)
}

pub fn (mut fb PowertrainCtrl) on_50ms(inp ports.PowertrainCtrlIn, mut out ports.PowertrainCtrlOut) {
	fb.ticks++
	// a bounded control burn so the CM7 (Core0) shows a non-zero load too (1.6 ms at 400 MHz,
	// measured; the comm thread's own work is separate and not counted in this FB-thread load).
	mut a := fb.acc
	for _ in 0 .. 320_000 {
		a = a * 1664525 + 1013904223
	}
	fb.acc = a
	// VehicleSpeed folds in the CM4 co-processor's TorqueEstimate — a value produced on the OTHER
	// core, read here via the xioc seam (layout-gated). Before the satellite is up it reads 0.
	out.vehicle_speed.kph = u32(60 + (fb.ticks % 40) + (inp.torque_estimate.nm % 20))
	// headlights on when "steering hard" (a toy cross-bus reaction: SteeringAngle rides
	// canfd_net -> gateway -> can_net, so this closes the loop through the H735 router)
	out.headlight_cmd.mode = if inp.steering_angle.deg > 90 { u32(1) } else { u32(0) }
	// LedLevel: a 0.5 Hz triangle (40 ticks of 50 ms = 2 s period, 0..1000 permille) that
	// h723_node puts on its red LED as PWM intensity — a cross-node signal you can watch fade.
	ph := fb.ticks % 40
	out.led_level.permille = if ph < 20 { ph * 50 } else { (40 - ph) * 50 }
	// HostLed: the level blobly_net generates on can_net drives THIS board's red LD3
	// (PB14 PWM) — the host tool reaching a pin, the mirror of LedLevel above.
	out.host_led.duty = inp.host_led_level.permille
	// FanDuty: the same triangle on PE9, so the duty moves with nothing sending. PotLevel: the analog
	// input on PA3, handed on for the tester's live DID 0xF1A3.
	out.fan_duty.duty = out.led_level.permille
	out.pot_level.count = inp.pot.count
	// DriveMode: a persisted calibration — step it slowly so the NvM journal is exercised and
	// the value survives resets. Restored before this first runs; FB just does "something".
	mut m := inp.drive_mode.mode
	if fb.ticks % 200 == 0 {
		m = (m + 1) % 4
	}
	out.drive_mode.mode = m
	// PtState: down to the CM4 (owner -> satellite). Two lanes the CM4 cross-checks, so a read
	// that mixed two publishes shows as DynPt = 0xFFFFFFFF on the bus.
	out.pt_state.seq = fb.ticks
	out.pt_state.inv = ~fb.ticks
	// h755_node is the powertrain and the charging node of the power concept: it requests can_net in
	// Ignition and Driving, and while charging (docs/vehicle-power.md, tables B and C), while the
	// power-mode frame is current
	fb.mode.take(inp.power_mode.state, inp.power_mode.status == .ok)
	out.nm_demand.need = if fb.mode.requests(.powertrain) || fb.mode.requests(.charging) { u32(1) } else { u32(0) }
	out.power_ready.ready = fb.mode.ready()
}
