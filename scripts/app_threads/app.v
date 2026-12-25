module app

// The two FBs of scripts/app_threads/ecu.toml. Each keeps a count in its own thread's memory and sends it.
import ports

pub struct Front {
pub mut:
	n u32
}

pub fn (mut fb Front) on_50ms(_ ports.FrontIn, mut out ports.FrontOut) {
	fb.n++
	out.steering_angle.deg = fb.n % 360
	out.nm_demand.need = 1
}

pub struct Back {
pub mut:
	n u32
}

pub fn (mut fb Back) on_5ms(_ ports.BackIn, mut out ports.BackOut) {
	fb.n++
	out.safety_view.code = fb.n & 0xFF
	out.headlight_state.on = 0
}
