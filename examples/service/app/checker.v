module app

import ports

// Checker (CHECK): a service that takes the blocks as they come and reads each one whole. It has no
// input signal: a published block is what runs it.
pub struct Checker {
pub mut:
	good  u16
	bad   u16
	block [block_len]u8
}

pub fn (mut s Checker) on_wake(_ ports.CheckerIn, mut out ports.CheckerOut, mut io ports.CheckerPools) {
	for io.log.take() {
		if io.log.read(0, &s.block[0], io.log.len()) && s.whole(io.log.len()) {
			s.good++
		} else {
			s.bad++
		}
		io.log.release()
	}
	out.check_state.good = s.good
	out.check_state.bad = s.bad
}

// whole: is this the next block, with every byte as Packer made it?
fn (s &Checker) whole(len u32) bool {
	seq := u16(s.block[0]) | u16(s.block[1]) << 8
	if len != block_len || seq != u16(s.good + s.bad) {
		return false
	}
	for i in 2 .. block_len {
		if s.block[i] != u8(u32(seq) * 7 + u32(i)) {
			return false
		}
	}
	return true
}
