module app

// The application code of scripts/app_threads/ecu.toml. The two FBs each keep a count in their own thread's
// memory and send it. The two services pass blocks through a pool for as long as the node runs.
import ports

// Front counts its runs in which Checker had found more good blocks than at the one before, and says 360
// once it has found a bad one.
pub struct Front {
pub mut:
	n    u32
	good u32
}

pub fn (mut fb Front) on_50ms(inp ports.FrontIn, mut out ports.FrontOut) {
	if inp.check_state.good != fb.good {
		fb.n++
	}
	fb.good = inp.check_state.good
	out.steering_angle.deg = if inp.check_state.bad == 0 { fb.n % 360 } else { u32(360) }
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

const words = 128 // of a block, which is one buffer of the pool

// word: what every block has in this place. Fractions, so that the services' own registers include the
// floating-point ones when they ask for a pool end.
fn word(seq u32, i int) f32 {
	return f32(seq & 0xFFFF) * 0.5 + f32(i) * 0.25
}

// Packer fills every buffer there is and returns. It is run again when Checker gives one back: a thread
// switch in the middle of Checker's call, since Packer's thread goes first.
pub struct Packer {
pub mut:
	seq   u32
	block [words]f32
}

pub fn (mut s Packer) on_wake(_ ports.PackerIn, mut _ ports.PackerOut, mut io ports.PackerPools) {
	for io.log.loan() {
		for i in 0 .. words {
			s.block[i] = word(s.seq, i)
		}
		if io.log.write(0, unsafe { &u8(&s.block[0]) }, words * 4) && io.log.publish(words * 4) {
			s.seq++
		}
	}
}

// Checker takes the blocks and counts those that are the next one, whole.
pub struct Checker {
pub mut:
	good  u32
	bad   u32
	block [words]f32
}

pub fn (mut s Checker) on_wake(_ ports.CheckerIn, mut out ports.CheckerOut, mut io ports.CheckerPools) {
	for _ in 0 .. 16 { // and is run again at once while others wait
		if !io.log.take() {
			break
		}
		mut whole := io.log.read(0, unsafe { &u8(&s.block[0]) }, io.log.len()) && io.log.len() == words * 4
		for i in 0 .. words {
			whole = whole && s.block[i] == word(s.good, i)
		}
		if whole {
			s.good++
		} else {
			s.bad++
		}
		io.log.release()
	}
	out.check_state.good = s.good
	out.check_state.bad = s.bad
}
