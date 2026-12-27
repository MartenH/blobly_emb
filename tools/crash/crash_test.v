module main

import ecu

// The crash record's layout and its check word (boards/common/crash.h) on the host. The words are
// written by C on the core that crashed and read by V at the next start (ecu/crash.v), so the two
// lists of indices are held to each other here.

#flag -I @VMODROOT/boards/common
#include "crash.h"

fn C.crash_check(r &u32) u32
fn C.crash_valid(r &u32) int

// @verifies REQ-ECU-033
fn test_the_two_layouts_are_one() {
	assert ecu.crash_words == int(C.CRASH_WORDS)
	assert ecu.crash_w_count == int(C.CRASH_W_COUNT)
	assert ecu.crash_w_exception == int(C.CRASH_W_EXCEPTION)
	assert ecu.crash_w_vector == int(C.CRASH_W_VECTOR)
	assert ecu.crash_w_thread == int(C.CRASH_W_THREAD)
	assert ecu.crash_w_handler == int(C.CRASH_W_HANDLER)
	assert ecu.crash_w_pc == int(C.CRASH_W_PC)
	assert ecu.crash_w_lr == int(C.CRASH_W_LR)
	assert ecu.crash_w_address == int(C.CRASH_W_ADDRESS)
	assert ecu.crash_w_cfsr == int(C.CRASH_W_CFSR)
	assert ecu.crash_w_hfsr == int(C.CRASH_W_HFSR)
	assert ecu.crash_no_handler == u32(C.CRASH_NO_HANDLER)
	assert ecu.crash_refused == u32(C.CRASH_REFUSED)
	assert ecu.crash_hung == u32(C.CRASH_HUNG)
	assert ecu.crash_watchdog == u32(C.CRASH_WATCHDOG)
	assert int(C.CRASH_W_CHECK) == int(C.CRASH_WORDS) - 1
}

fn record() [ecu.crash_words]u32 {
	mut r := [ecu.crash_words]u32{}
	for i in 0 .. ecu.crash_words {
		r[i] = u32(i) * 0x01020304
	}
	r[C.CRASH_W_MAGIC] = u32(C.CRASH_MAGIC)
	r[C.CRASH_W_CHECK] = C.crash_check(&r[0])
	return r
}

// @verifies REQ-ECU-032
// RAM holds anything at power-on: a record is one only when every bit of it is what was written.
fn test_a_record_with_any_bit_changed_is_none() {
	mut r := record()
	assert C.crash_valid(&r[0]) != 0
	for w in 0 .. ecu.crash_words {
		for bit in 0 .. 32 {
			r[w] ^= u32(1) << u32(bit)
			assert C.crash_valid(&r[0]) == 0, 'word ${w} bit ${bit}'
			r[w] ^= u32(1) << u32(bit)
		}
	}
	for fill in [u32(0), 0xFFFF_FFFF, 0xDEAD_BEEF, u32(C.CRASH_MAGIC)] {
		mut f := [ecu.crash_words]u32{init: fill}
		assert C.crash_valid(&f[0]) == 0, fill.hex()
	}
}

// @verifies REQ-ECU-032
// The check word is final before the record's first word names it one, so a reset in between leaves
// none: the check is over the magic a finished record has, not the word's value while it is written.
fn test_the_check_word_is_known_before_the_magic_is_written() {
	mut r := record()
	want := r[C.CRASH_W_CHECK]
	r[C.CRASH_W_MAGIC] = 0
	assert C.crash_check(&r[0]) == want
	assert C.crash_valid(&r[0]) == 0
}
