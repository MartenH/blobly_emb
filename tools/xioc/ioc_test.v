module main

// boards/common/ioc.h's triple buffer under a concurrent writer, on the host. The index exchange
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
