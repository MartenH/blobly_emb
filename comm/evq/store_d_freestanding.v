module evq

// The queues' storage on a target: one arena the platform owns, as comm_glue.c owns the
// latest-value cells. loom2v sizes it to the node's queues (`-d evq_words=N` in gen/loom_build.mk);
// a bare-metal Makefile passes nothing and gets the default, which loom2v holds its queues to
// (evq_bare_words there). A bench reads a queue by name as `g_evq` + 4 * its offset.
@[export: 'g_evq']
__global g_evq [$d('evq_words', 1024)]u32

// at is the queue whose storage starts `off` words into the arena
@[inline]
fn at(off u32) &u32 {
	return unsafe { &g_evq[off] }
}
