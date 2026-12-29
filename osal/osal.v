module osal

// OS Abstraction Layer. The comms stack, Loom and apps depend only on this —
// never on the kernel directly. Host/sim backend: POSIX + native shim. Target:
// ThreadX, one kernel per core (AMP); the MPU does not separate partitions yet.

#flag -I @VMODROOT/osal
#flag @VMODROOT/osal/osal_native.c
#flag @VMODROOT/osal/osal_cells.c
#flag @VMODROOT/osal/osal_threadx.c
#flag -pthread
#include <time.h>
#include "osal_native.h"

// public: a program declares the C struct once (V3 keeps one declaration of it per program,
// so a second, module-private copy elsewhere takes these fields away from osal)
pub struct C.timespec {
pub mut:
	tv_sec  i64
	tv_nsec i64
}

fn C.clock_gettime(int, &C.timespec) int
fn C.nanosleep(&C.timespec, &C.timespec) int
fn C.blob_pin_to_cpu(int)
fn C.blob_service_wake(int)
fn C.blob_service_wait(int, u64)
fn C.blob_ioc_shared_init()
fn C.blob_shared_scratch() voidptr
fn C.blob_start_core(int, fn (i32, voidptr), voidptr) int
fn C.blob_wait_core(int) int
fn C.blob_tx_start_core(int, fn (i32, voidptr), voidptr) int // ThreadX backend
fn C.blob_tx_sleep_us(u64)
fn C.blob_evq_at(u32) &u32
fn C.blob_bulk_at(u32) voidptr
fn C.blob_this_thread() voidptr

const clock_monotonic = 1 // Linux CLOCK_MONOTONIC

// now_us returns a monotonic timestamp in microseconds.
pub fn now_us() u64 {
	ts := C.timespec{}
	C.clock_gettime(clock_monotonic, &ts)
	return u64(ts.tv_sec) * 1_000_000 + u64(ts.tv_nsec) / 1000
}

pub fn sleep_us(us u64) {
	$if threadx ? {
		C.blob_tx_sleep_us(us) // yield via the ThreadX scheduler
	} $else {
		ts := C.timespec{
			tv_sec:  i64(us / 1_000_000)
			tv_nsec: i64((us % 1_000_000) * 1000)
		}
		C.nanosleep(&ts, unsafe { nil })
	}
}

// pin_to_core binds the calling partition's thread to a physical core (AMP).
pub fn pin_to_core(core int) {
	C.blob_pin_to_cpu(core)
}

// service_wake / service_wait: what a [[service]] waits on (docs/service-threads.md), one cell per
// service. A wake is kept until the next wait takes it and is never counted: however many arrive
// while the service runs, it is woken once and finds all its data. service_wait returns when woken or
// after `us`, and the caller runs either way, so a lost wake would cost time and never data. For the
// threads of one process, which is what a host simulation is.
pub fn service_wake(idx int) {
	C.blob_service_wake(idx)
}

pub fn service_wait(idx int, us u64) {
	C.blob_service_wait(idx, us)
}

// --- Multi-process AMP: one process per core, sharing only the cells, the queues, the pools and the scratch ---

// The core id is i32: C calls entry as `void (*)(int, void *)`, and V's int is 64-bit on a
// 64-bit host.
pub type CoreEntry = fn (core i32, arg voidptr)

// ioc_shared_init places the signal cells, the event queues and the scratch in shared memory.
// Call it once, before any start_core, so every per-core process sees the same ones.
pub fn ioc_shared_init() {
	C.blob_ioc_shared_init()
}

// start_core forks a process pinned to `core` and runs `entry` there; returns
// the child pid to the parent. The host-Linux model of an AMP core (fork +
// MAP_SHARED). Under `-d threadx` the child enters a per-core ThreadX kernel and
// runs `entry` as a ThreadX thread; otherwise it runs `entry` directly (POSIX).
pub fn start_core(core int, entry CoreEntry, arg voidptr) int {
	$if threadx ? {
		return C.blob_tx_start_core(core, entry, arg)
	} $else {
		return C.blob_start_core(core, entry, arg)
	}
}

pub fn wait_core(pid int) int {
	return C.blob_wait_core(pid)
}

// shared_scratch returns a pointer to a small shared-memory scratch area
// (16 u64s) usable across the per-core processes.
pub fn shared_scratch() voidptr {
	return C.blob_shared_scratch()
}

// scratch_slots is the number of u64 cells in the shared scratch area.
pub const scratch_slots = 16

// scratch_set / scratch_get: store/load a u64 in the shared scratch (slot 0..15).
// An aligned 64-bit access is single-copy atomic, so these are safe for low-rate
// cross-core telemetry (one writer per slot) — e.g. per-partition processor load —
// without a signal cell. Out-of-band from the signals.
pub fn scratch_set(slot int, v u64) {
	if slot < 0 || slot >= scratch_slots {
		return
	}
	unsafe {
		p := &u64(C.blob_shared_scratch())
		p[slot] = v
	}
}

pub fn scratch_get(slot int) u64 {
	if slot < 0 || slot >= scratch_slots {
		return 0
	}
	p := &u64(C.blob_shared_scratch())
	return unsafe { p[slot] }
}

// --- Signal cells ---
//
// A signal between two partitions, each a thread here, crosses in the boards' byte cells
// (boards/common/iocb.c), which osal_cells.c compiles in: C.iocb_cfg gives a cell its storage before
// any thread starts, C.iocb_pub publishes the whole struct, and C.iocb_get / C.iocb_get_ever read
// the latest one (the second answers whether one was ever published). One writer a cell, and one
// reader where the struct is wider than 4 bytes. The generated code makes those calls itself, as a
// board's does (tools/loom2v gen_cells.v), so osal wraps none of them.

// evq_at is where the event queue at word `off` of the arena starts; comm/evq is its one
// caller, and the ring in it is boards/common/evq.h.
pub fn evq_at(off u32) &u32 {
	return C.blob_evq_at(off)
}

// bulk_at is where the buffer pool at byte `off` of the pools' arena starts; comm/bulk is its one
// caller, and the pool in it is boards/common/bulk.h.
pub fn bulk_at(off u32) voidptr {
	return C.blob_bulk_at(off)
}

// this_thread is a value no other thread of the process has while this one runs. Never nil.
pub fn this_thread() voidptr {
	return C.blob_this_thread()
}
