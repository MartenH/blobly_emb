module bulk

// The pools' storage on a target: one arena the platform owns, as comm/evq's g_evq is for the
// queues. loom2v sizes it to the image's pools (`-d bulk_bytes=N` in gen/loom_build.mk); a bare-metal
// Makefile passes nothing and gets the default, which loom2v holds its pools to (bulk_bare_bytes
// there). A pool between two cores is not here but in the board's shared window. Aligned to a cache
// line of the Cortex-M7, as bulk_t is.
@[aligned: 32]
@[export: 'g_bulk']
__global g_bulk [$d('bulk_bytes', 8192)]u8

// at is the pool whose storage starts `off` bytes into the arena
@[inline]
pub fn at(off u32) &C.bulk_t {
	return unsafe { &C.bulk_t(&g_bulk[off]) }
}
