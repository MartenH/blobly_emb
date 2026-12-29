module app

import ports

const detail_words = 64 // [[bulk]] model's bufsz, in words

// ModelDetail: the service that takes the CM4's model-detail blocks (pool `model`). The CM4 numbers
// its blocks and derives every word from the number (nodes/h755_node_m4/m4_glue.c), so a torn or wrong
// block shows. A number that is missing is a block the CM4 dropped because every buffer was in use.
pub struct ModelDetail {
pub mut:
	good    u32
	bad     u32
	missing u32
	in_row  u32 // blocks since a number was last missing
	last    u32
	started bool
	block   [detail_words]u32
}

pub fn (mut s ModelDetail) on_wake(_ ports.ModelDetailIn, mut _ ports.ModelDetailOut, mut io ports.ModelDetailPools) {
	for io.model.take() {
		if io.model.len() == detail_words * 4
			&& io.model.read(0, unsafe { &u8(&s.block[0]) }, detail_words * 4) {
			s.check()
		} else {
			s.bad++
		}
		io.model.release()
	}
}

fn (mut s ModelDetail) check() {
	n := s.block[0]
	for i in 1 .. detail_words {
		if s.block[i] != n + u32(i) {
			s.bad++
			return
		}
	}
	// the numbers start again at 0 when only the CM4 restarts
	if s.started && n > s.last + 1 {
		s.missing += n - s.last - 1
		s.in_row = 0
	}
	s.in_row++
	s.last = n
	s.started = true
	s.good++
}
