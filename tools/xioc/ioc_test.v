module main

// boards/common/ioc.h on the host, under a concurrent writer: the cell of one word, a plain aligned
// store and load, and the triple buffer every wider signal takes. The triple buffer's index exchange
// is ioc_swap: masked on a Cortex-M (no load/store-exclusive instruction), the compiler's atomic
// exchange here, and this is the test of the protocol around it: a reader running beside a writer
// only ever takes a complete value, only moves forward, and ends on the last one published.
//
// Every assertion is independent of how the two threads interleave: the writer publishes a fixed
// count, and the end state is asked after it has joined.

#flag -I @VMODROOT/boards/common
// the host's <signal.h> has a sig_t of its own; ioc.h's is renamed for this file
#define sig_t ioc_sig_t
#include "ioc.h"
#flag @VMODROOT/boards/common/iocb.c

@[typedef]
struct C.ioc_t {}

@[typedef]
struct C.sig_t {
mut:
	a u32
	b u32
}

fn C.ioc_init(b &C.ioc_t, arena &u8, size u16)
fn C.ioc_write(b &C.ioc_t, v C.sig_t)
fn C.ioc_read_ever(b &C.ioc_t, ever &i32) C.sig_t
fn C.iocb_cfg(i i32, size u16)
fn C.iocb_pub(i i32, src voidptr)
fn C.iocb_get(i i32, dst voidptr)
fn C.iocb_get_ever(i i32, dst voidptr) i32

const publishes = u32(200_000)

__global (
	g_ioc_mem [24]u64 // an ioc_t and its arena (3 x sizeof(sig_t), line-rounded), each 32-aligned inside
)

// the channel and its arena: ioc_t is aligned(32), which a V global is not
fn ioc_cell() &C.ioc_t {
	return unsafe { &C.ioc_t(voidptr((u64(&g_ioc_mem[0]) + 31) & ~u64(31))) }
}

fn ioc_writer() {
	cell := ioc_cell()
	for n in u32(1) .. publishes + 1 {
		C.ioc_write(cell, C.sig_t{ a: n, b: ~n })
	}
}

fn test_the_triple_buffer_never_tears_under_a_concurrent_writer() {
	cell := ioc_cell()
	C.ioc_init(cell, unsafe { &u8(voidptr(u64(cell) + 64)) }, u16(sizeof(C.sig_t)))
	mut ever := i32(0)
	first := C.ioc_read_ever(cell, &ever)
	assert ever == 0 && first.a == 0 && first.b == 0, 'nothing published yet'

	t := spawn ioc_writer()
	mut last := u32(0)
	for _ in 0 .. 400_000 {
		v := C.ioc_read_ever(cell, &ever)
		if v.a == 0 && v.b == 0 {
			continue // the writer has not published yet
		}
		assert v.b == ~v.a, 'torn read: ${v.a:x} with ${v.b:x}'
		assert v.a >= last, 'the value went backwards: ${v.a} after ${last}'
		last = v.a
	}
	t.wait()
	v := C.ioc_read_ever(cell, &ever)
	assert v.a == publishes && v.b == ~publishes, 'the reader ends on the last publish (got ${v.a})'
	// nothing new: the same value again, and no fresh flag consumed
	again := C.ioc_read_ever(cell, &ever)
	assert ever == 0 && again.a == publishes
}

fn word_writer() {
	cell := ioc_cell()
	for n in u32(1) .. publishes + 1 {
		C.ioc_write(cell, C.sig_t{ a: n << 16 | (~n & 0xffff), b: 7 })
	}
}

// a cell of one word: no arena (nil here), every value whole, and the
// published flag, once read, is read every time after — no read uses it up
fn test_a_one_word_cell_is_whole_and_stays_published() {
	cell := ioc_cell()
	C.ioc_init(cell, unsafe { nil }, u16(4))
	mut ever := i32(1)
	first := C.ioc_read_ever(cell, &ever)
	assert ever == 0 && first.a == 0 && first.b == 0, 'nothing published yet'

	t := spawn word_writer()
	mut seen := false
	for _ in 0 .. 400_000 {
		v := C.ioc_read_ever(cell, &ever)
		if ever == 0 {
			assert !seen, 'the published flag was cleared'
			assert v.a == 0, 'a value with no publish behind it: ${v.a:x}'
			continue
		}
		seen = true
		n := v.a >> 16
		assert v.a & 0xffff == ~n & 0xffff, 'torn read: ${v.a:x}'
		assert v.b == 0, 'a one-word cell carries one word'
	}
	t.wait()
	last_n := publishes & 0xffff
	for _ in 0 .. 3 {
		v := C.ioc_read_ever(cell, &ever)
		assert ever == 1 && v.a == last_n << 16 | (~last_n & 0xffff), 'the reader ends on the last publish'
	}
}

struct OneByte {
mut:
	on bool
}

struct Pair {
mut:
	a u32
	b u32
}

// the byte pool (iocb.c) picks the cell by the struct's size: small structs beside a wide one, each
// read back whole, a zero published still a publish
fn test_the_byte_pool_carries_small_and_wide_structs() {
	C.iocb_cfg(0, u16(sizeof(OneByte)))
	C.iocb_cfg(1, u16(sizeof(Pair)))
	C.iocb_cfg(2, u16(sizeof(u32)))
	mut one := OneByte{}
	mut pair := Pair{}
	mut w := u32(9)
	assert C.iocb_get_ever(0, &one) == 0 && C.iocb_get_ever(1, &pair) == 0 && C.iocb_get_ever(2, &w) == 0
	assert w == 0
	zero := u32(0)
	C.iocb_pub(2, &zero)
	assert C.iocb_get_ever(2, &w) == 1 && w == 0
	assert C.iocb_get_ever(0, &one) == 0 && C.iocb_get_ever(1, &pair) == 0, 'cells are apart'
	on := OneByte{ on: true }
	wide := Pair{ a: 0x01020304, b: 0x05060708 }
	val := u32(0xa1b2c3d4)
	C.iocb_pub(0, &on)
	C.iocb_pub(1, &wide)
	C.iocb_pub(2, &val)
	C.iocb_get(0, &one)
	assert C.iocb_get_ever(1, &pair) == 1
	C.iocb_get(2, &w)
	assert one.on && pair == wide && w == val
	assert C.iocb_get_ever(0, &one) == 1 && C.iocb_get_ever(1, &pair) == 1 && one.on && pair == wide
}
