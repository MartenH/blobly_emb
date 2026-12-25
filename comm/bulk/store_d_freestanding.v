module bulk

// The pools' storage on a target: one arena the platform owns, as comm/evq's g_evq is for the
// queues. loom2v sizes it to the image's pools (`-d bulk_lines=N` in gen/loom_build.mk); a bare-metal
// Makefile passes nothing and gets the default, which loom2v holds its pools to (bulk_bare_bytes
// there). A pool between two cores is not here but in the board's shared window.
@[export: 'g_bulk']
__global g_bulk [$d('bulk_lines', 256)]Line

// Line is a cache line of the Cortex-M7, which bulk_t is aligned to. The alignment is the element
// type's because V drops `@[aligned]` on a global.
@[aligned: 32]
struct Line {
	b [32]u8
}

// at is the pool whose storage starts `off` bytes into the arena
@[inline]
pub fn at(off u32) &C.bulk_t {
	return unsafe { &C.bulk_t(&u8(&g_bulk[0]) + off) }
}
