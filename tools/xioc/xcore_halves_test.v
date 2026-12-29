module main

import time

// @verifies REQ-BULK-005
// Each half of the memory two cores share is written by one of them (boards/common/xcore_map.h), which is
// what lets a memory map close it to the other core. Here the board's own map stands at the addresses it
// has on the board, the two halves of the code run as two processes, the owner and the satellite, and
// each has the other's half read-only: a store into it ends the process. They go through what a two-core
// node does, more than one boot of it, over memory that held anything before the first: the release, the
// layout handshake, a one-word and a wider signal each way, a pair, an event queue and a buffer pool each
// way, the lifecycle's command and acknowledgement, the load slots and the trace handoff.

#flag -I @VMODROOT/tools/xioc/testdata/halves
$if xcore_s32k358 ? {
	#flag -I @VMODROOT/boards/s32k358frdm
} $else $if xcore_linux ? {
	#flag -I @VMODROOT/boards/linux
} $else {
	#flag -I @VMODROOT/boards/h755zi
}
#flag -I @VMODROOT/boards/common
#include "xcore_gen.h"
#include "xcore_owner.c"
#include "xcore_sat.c"
#include "bulk.h"
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

struct C.bulk_t {
	tx voidptr
	rx voidptr
}

fn C.bulk_parts(tx voidptr, rx voidptr) C.bulk_t
fn C.bulk_init(b C.bulk_t, nbuf u32, bufsz u32)
fn C.bulk_retract(b C.bulk_t)
fn C.bulk_forget(b C.bulk_t)
fn C.bulk_valid(b C.bulk_t, nbuf u32, bufsz u32) int
fn C.bulk_loan(b C.bulk_t, nbuf u32) int
fn C.bulk_buf(b C.bulk_t, nbuf u32, bufsz u32, idx u32) &u8
fn C.bulk_publish(b C.bulk_t, nbuf u32, idx u32, len u32)
fn C.bulk_take(b C.bulk_t, nbuf u32, bufsz u32, len &u32) int
fn C.bulk_release(b C.bulk_t, nbuf u32, idx u32)

fn C.xcore_owner_begin()
fn C.xcore_ow_init(off u32, words u32)
fn C.xcore_oq_init(ring u32)
fn C.xcore_owner_commit()
fn C.xcore_layout_request()
fn C.xcore_clk_release(id u32)
fn C.xcore_owner_nonce() u32
fn C.xcore_opub_n(off u32, words u32, src &u32)
fn C.xcore_oq_push(ring u32, end u32, cap u32, size u32, item voidptr) int
fn C.xcore_uq_pop(ring u32, end u32, cap u32, size u32, item voidptr, lost &u32) int
fn C.xcore_life_pub(lanes &u32)
fn C.xcore_life_ack_read(core int, st &u32) int
fn C.xcore_busy_watch()
fn C.xcore_busy_get(core int) int
fn C.xcore_layout_ok() int
fn C.xcore_poll(i int, a &u32, b &u32) int
fn C.xcore_poll_n(off u32, words u32, rd_seq &u32, dst &u32) int
fn C.xcore_load_get(core int) u16
fn C.xcore_trace_req(op u32)
fn C.xcore_trace_ready() int
fn C.xcore_trace_count() u32
fn C.xcore_trace_buf() &u8

fn C.xcore_wait_clocks()
fn C.xcore_sat_boot() u32
fn C.xcore_layout_retract()
fn C.xcore_ioc_init()
fn C.xcore_xw_init(off u32, words u32)
fn C.xcore_uq_init(ring u32)
fn C.xcore_life_ack_init(core int)
fn C.xcore_layout_publish()
fn C.xcore_down_read(off u32, words u32, st &u32) int
fn C.xcore_oq_pop(ring u32, end u32, cap u32, size u32, item voidptr, lost &u32) int
fn C.xcore_uq_push(ring u32, end u32, cap u32, size u32, item voidptr) int
fn C.xcore_pub(i int, a u32, b u32)
fn C.xcore_pub_n(off u32, words u32, src &u32)
fn C.xcore_life_cmd_read(st &u32) int
fn C.xcore_life_ack_pub(core int, lanes &u32)
fn C.xcore_load_pub(core int, pm u16)
fn C.xcore_busy_pub(core int, bp int)
fn C.xcore_trace_service()

fn C.mmap(addr voidptr, len uint, prot int, flags int, fd int, off i64) voidptr
fn C.mprotect(addr voidptr, len uint, prot int) int
fn C.munmap(addr voidptr, len uint) int
fn C.fork() int
fn C.waitpid(pid int, status &int, options int) int
fn C._exit(code int)

// offsets in each window: the word cell, a ring of 3 lanes, an event queue, and the end of the other
// core's queue
const word = u32(0)
const wide = u32(32)
const ring = u32(256)
const end = u32(1024)
const cap = u32(4)
const nbuf = u32(4)
const bufsz = u32(64)
const boots = 3
const stop = u32(99) // the lifecycle lane that ends a boot here

fn base() uint {
	return uint(C.XCORE_BASE)
}

fn half() uint {
	return uint(C.XCORE_HALF)
}

// the pool the owner fills, and the one the satellite fills: each part in the half of who writes it
fn pool_down() C.bulk_t {
	return C.bulk_parts(voidptr(uint(C.XCORE_BULK_OWN_ADDR)), voidptr(uint(C.XCORE_BULK_SAT_ADDR)))
}

fn pool_up() C.bulk_t {
	return C.bulk_parts(voidptr(uint(C.XCORE_BULK_SAT_ADDR) + 1024), voidptr(uint(C.XCORE_BULK_OWN_ADDR) + 1024))
}

// Seen is what one side got from the other in a boot; the value carries the boot
struct Seen {
mut:
	word  bool
	wide  bool
	pair  bool
	event bool
	block bool
	life  bool
	load  bool
	busy  bool
	trace bool
}

fn send_block(p C.bulk_t, v u32) {
	i := C.bulk_loan(p, nbuf)
	if i >= 0 {
		unsafe {
			*(&u32(C.bulk_buf(p, nbuf, bufsz, u32(i)))) = v
		}
		C.bulk_publish(p, nbuf, u32(i), 4)
	}
}

// every block that is there: of this boot, or it is a failure
fn take_blocks(p C.bulk_t, v u32) !bool {
	mut got := false
	for C.bulk_valid(p, nbuf, bufsz) != 0 {
		mut len := u32(0)
		i := C.bulk_take(p, nbuf, bufsz, &len)
		if i < 0 {
			break
		}
		if len != 4 || unsafe { *(&u32(C.bulk_buf(p, nbuf, bufsz, u32(i)))) } != v {
			return error('a block of another boot')
		}
		C.bulk_release(p, nbuf, u32(i))
		got = true
	}
	return got
}

fn owner_boot(v u32) ! {
	C.xcore_owner_begin()
	C.xcore_ow_init(word, 1)
	C.xcore_ow_init(wide, 3)
	C.xcore_oq_init(ring)
	C.bulk_retract(pool_down())
	C.bulk_forget(pool_up())
	C.xcore_owner_commit()
	C.xcore_layout_request()
	for c in 0 .. 8 {
		if C.xcore_load_get(c) != 0 {
			return error('a load of an earlier boot')
		}
	}
	C.bulk_init(pool_down(), nbuf, bufsz)
	C.xcore_clk_release(C.xcore_owner_nonce())
	mut s := Seen{}
	mut rd_word := u32(0)
	mut rd_wide := u32(0)
	mut ack := [4]u32{}
	mut asked := false
	mut stopping := false
	sw := time.new_stopwatch()
	for sw.elapsed() < 10 * time.second {
		lanes := [v, v + 1, v + 2]!
		C.xcore_opub_n(word, 1, &lanes[0])
		C.xcore_opub_n(wide, 3, &lanes[0])
		C.xcore_oq_push(ring, end, cap, 4, &v)
		send_block(pool_down(), v)
		cmd := [v, u32(0), 0, if stopping { stop } else { u32(1) }]!
		C.xcore_life_pub(&cmd[0])
		C.xcore_busy_watch()
		if C.xcore_layout_ok() != 0 {
			mut a, mut b := u32(0), u32(0)
			mut one := u32(0)
			mut three := [3]u32{}
			if C.xcore_poll(1, &a, &b) != 0 {
				s.pair = a == v && b == v + 1
			}
			if C.xcore_poll_n(word, 1, &rd_word, &one) != 0 {
				s.word = one == v
			}
			if C.xcore_poll_n(wide, 3, &rd_wide, &three[0]) != 0 {
				s.wide = three == lanes
			}
		}
		mut ev, mut lost := u32(0), u32(0)
		if C.xcore_uq_pop(ring, end, cap, 4, &ev, &lost) != 0 {
			s.event = ev == v
		}
		s.block = take_blocks(pool_up(), v)! || s.block
		s.load = s.load || C.xcore_load_get(1) == u16(v)
		s.busy = s.busy || C.xcore_busy_get(1) == int(v)
		if !asked {
			C.xcore_trace_req(2)
			asked = true
		}
		if C.xcore_trace_ready() != 0 && C.xcore_trace_count() == 256 {
			s.trace = unsafe { C.xcore_trace_buf()[8 * 255 + 7] } == u8(255 + 7)
		}
		if C.xcore_life_ack_read(1, &ack[0]) != 0 && ack[1] == v {
			s.life = true
			if stopping && ack[3] == stop {
				return
			}
		}
		stopping = s == Seen{true, true, true, true, true, true, true, true, true}
	}
	return error('the owner saw ${s}')
}

fn satellite_boot(v u32) ! {
	C.xcore_wait_clocks()
	if C.xcore_sat_boot() == 0 {
		return error('no identity')
	}
	C.xcore_layout_retract()
	C.xcore_ioc_init()
	C.xcore_xw_init(word, 1)
	C.xcore_xw_init(wide, 3)
	C.xcore_uq_init(ring)
	C.xcore_life_ack_init(1)
	C.xcore_layout_publish()
	C.bulk_init(pool_up(), nbuf, bufsz)
	mut s := Seen{
		pair:  true
		load:  true
		busy:  true
		trace: true
	}
	mut st_word := [3]u32{}
	mut st_wide := [5]u32{}
	mut st_cmd := [6]u32{}
	sw := time.new_stopwatch()
	for sw.elapsed() < 10 * time.second {
		lanes := [v, v + 1, v + 2]!
		C.xcore_pub(1, v, v + 1)
		C.xcore_pub_n(word, 1, &lanes[0])
		C.xcore_pub_n(wide, 3, &lanes[0])
		C.xcore_uq_push(ring, end, cap, 4, &v)
		C.xcore_layout_publish()
		C.xcore_load_pub(1, u16(v))
		C.xcore_busy_pub(1, int(v))
		C.xcore_trace_service()
		send_block(pool_up(), v)
		if C.xcore_down_read(word, 1, &st_word[0]) != 0 {
			s.word = st_word[2] == v
		}
		if C.xcore_down_read(wide, 3, &st_wide[0]) != 0 {
			s.wide = st_wide[2] == v && st_wide[4] == v + 2
		}
		mut ev, mut lost := u32(0), u32(0)
		if C.xcore_oq_pop(ring, end, cap, 4, &ev, &lost) != 0 {
			s.event = ev == v
		}
		s.block = take_blocks(pool_down(), v)! || s.block
		if C.xcore_life_cmd_read(&st_cmd[0]) != 0 && st_cmd[2] == v {
			s.life = true
			done := st_cmd[5] == stop && s == Seen{true, true, true, true, true, true, true, true, true}
			ack := [v, u32(0), if done { stop } else { u32(0) }]!
			C.xcore_life_ack_pub(1, &ack[0])
			if done {
				return
			}
		}
	}
	return error('the satellite saw ${s}')
}

fn test_each_half_is_written_by_one_core() {
	size := 2 * half()
	// shared, at the board's own address and nowhere else
	mem := C.mmap(voidptr(base()), size, 0x3, 0x100021, -1, 0)
	assert mem == voidptr(base()), 'nothing else of this process lies at the window\'s address'
	mut w := unsafe { &u32(mem) }
	for i in 0 .. int(size / 4) {
		unsafe {
			w[i] = u32(i) * 2654435761 + 77
		}
	}
	pid := C.fork()
	if pid == 0 {
		if C.mprotect(voidptr(base()), half(), 0x1) != 0 {
			C._exit(2)
		}
		for b in 0 .. boots {
			satellite_boot(u32(100 + b)) or {
				eprintln('boot ${b}: ${err}')
				C._exit(3)
			}
		}
		C._exit(0)
	}
	assert pid > 0
	assert C.mprotect(voidptr(base() + half()), half(), 0x1) == 0
	for b in 0 .. boots {
		owner_boot(u32(100 + b)) or { assert false, 'boot ${b}: ${err}' }
	}
	mut status := 0
	assert C.waitpid(pid, &status, 0) == pid && status == 0, 'the satellite: ${status}'
	C.munmap(mem, size)
}
