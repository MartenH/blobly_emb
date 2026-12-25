module bulk

// The pools' storage on a target: one arena the platform owns, as comm/evq's g_evq is for the
// queues. loom2v sizes it to the image's pools (`-d bulk_lines=N` in gen/loom_build.mk); a bare-metal
// Makefile passes nothing and gets the default, which loom2v holds its pools to (bulk_bare_bytes
// there). A pool between two cores is not here but in the board's shared window.
@[export: 'g_bulk']
__global g_bulk [$d('bulk_lines', 256)]Line

// Line is a cache line of the Cortex-M7, which a pool's parts are aligned to. The alignment is the element
// type's because V drops `@[aligned]` on a global.
@[aligned: 32]
struct Line {
	b [32]u8
}

// at is the pool of this geometry whose storage starts `off` bytes into the arena
@[inline]
pub fn at(off u32, nbuf u32, bufsz u32) C.bulk_t {
	return in_mem(unsafe { &u8(&g_bulk[0]) + off }, nbuf, bufsz)
}

// boards/common/app_call.c: the system call, and copies that reach only what the service may reach
#include "app_sys.h"

fn C.app_sys(what u32, off u32, p &u8, n u32) u32
fn C.app_read(to &u8, from &u8, n u32)
fn C.app_write(to &u8, from &u8, n u32)
fn C.app_caller() voidptr
fn C.app_refuse()

@[inline]
fn sys(what u32, off u32, p &u8, n u32) u32 {
	return C.app_sys(what, off, p, n)
}

// copy_in, copy_out: `from` and `to` are what the holder of an end named
@[inline]
fn copy_in(to &u8, from &u8, n u32) {
	C.app_read(to, from, n)
}

@[inline]
fn copy_out(to &u8, from &u8, n u32) {
	C.app_write(to, from, n)
}

// me is the running thread
@[inline]
fn me() voidptr {
	return C.app_caller()
}

// refuse ends the image: the service has asked for what is not its own
@[inline]
fn refuse() {
	C.app_refuse()
}
