module main

import ecu

// The crash record's layout and its check word (boards/common/crash.h) on the host. The words are
// written by C on the core that crashed and read by V at the next start (ecu/crash.v), so the two
// lists of indices are held to each other here. And which record a main core leaves of a second core that
// fell silent, by the writer itself (crash.c, its Linux board's form).

#flag -DBLOB_LINUX
#flag -I @VMODROOT/boards/common
#flag -I @VMODROOT/tools/crash
#flag @VMODROOT/boards/common/crash.c
#flag @VMODROOT/tools/crash/crash_host.c
#include "crash.h"

fn C.crash_check(r &u32) u32
fn C.crash_valid(r &u32) int
fn C.crash_read(u32, &u32) u32
fn C.crash_clear(u32)
fn C.crash_refused(u32, u32, u32)
fn C.crash_second_starts()
fn C.crash_watchdog()
fn C.crash_ended_the_run() int
fn C.host_ends(u32, i32)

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
	assert ecu.crash_silent == u32(C.CRASH_SILENT)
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

// left is what core's record says at the next start: how many in a row, and the exception
fn left(core u32) (u32, u32) {
	mut w := [ecu.crash_words]u32{}
	if C.crash_read(core, &w[0]) == 0 {
		return 0, 0
	}
	return w[ecu.crash_w_count], w[ecu.crash_w_exception]
}

// second_core_ends is that core's own record of its end: of an access, for any other would do
fn second_core_ends(address u32) {
	C.crash_refused(1, address, 0)
}

// @verifies REQ-WDG-010
// The main core writes the record of a second core that stopped, and none of its own.
fn test_a_silent_second_core_is_recorded_as_its_own_end() {
	C.crash_clear(0)
	C.crash_clear(1)
	for run in 1 .. 4 {
		C.crash_second_starts()
		C.host_ends(0, 1)
		count, exception := left(1)
		assert count == u32(run)
		assert exception == ecu.crash_silent
		mine, _ := left(0)
		assert mine == 0
	}
}

// @verifies REQ-WDG-010
// A second core that recorded its end, and whose reset did not come, falls silent too: its record stays. One that
// an earlier run left, never taken, does not stand for this run's end.
fn test_what_a_second_core_said_itself_stays() {
	C.crash_clear(0)
	C.crash_clear(1)
	C.crash_second_starts()
	second_core_ends(0x2000_0000)
	C.host_ends(0, 1)
	mut count, mut exception := left(1)
	assert count == 1
	assert exception == ecu.crash_refused

	C.crash_second_starts()
	C.host_ends(0, 1)
	count, exception = left(1)
	assert count == 2
	assert exception == ecu.crash_silent

	// the same end again, in a run whose start had taken the first one's record
	C.crash_clear(1)
	second_core_ends(0x2000_0000)
	C.crash_second_starts()
	C.crash_clear(1)
	second_core_ends(0x2000_0000)
	C.host_ends(0, 1)
	count, exception = left(1)
	assert count == 1
	assert exception == ecu.crash_refused
}

// @verifies REQ-BOOT-021
// The boot manager asks at every start whether the run before it ended in a crash. Each end is told once, whichever
// core recorded it, and the record it leaves for the application is whole.
fn test_an_end_is_told_to_the_boot_manager_once() {
	C.crash_clear(0)
	C.crash_clear(1)
	assert C.crash_ended_the_run() == 0
	ends := [
		fn () {
			C.host_ends(0x0800_1234, 0) // this core crashed
		},
		fn () {
			second_core_ends(0x2000_0000)
		},
		fn () {
			C.crash_second_starts()
			C.host_ends(0, 1) // this core found the second one silent
		},
		fn () {
			C.crash_watchdog() // the hardware watchdog, of whose reset there was no word
		},
	]
	for i, end in ends {
		end()
		end()
		before0, kind0 := left(0)
		before1, kind1 := left(1)
		assert C.crash_ended_the_run() == 1, 'end ${i}'
		assert C.crash_ended_the_run() == 0, 'end ${i}, a start later'
		after0, k0 := left(0)
		after1, k1 := left(1)
		assert [after0, k0, after1, k1] == [before0, kind0, before1, kind1]
	}
}
