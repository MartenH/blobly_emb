module osal

// OS Abstraction Layer. The comms stack, Loom and apps depend only on this —
// never on the kernel directly. Host/sim backend: POSIX + native shim. Target:
// ThreadX, one kernel per core (AMP); no MPU backs the partitions.

#flag -I @VMODROOT/osal
#flag @VMODROOT/osal/osal_native.c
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
fn C.blob_ioc_write(int, &u8, u8)
fn C.blob_ioc_read(int, &u8, u8) int
fn C.blob_ioc_pub(int, &u8, u8)
fn C.blob_ioc_acq(int, &u8, u8) int
fn C.blob_ioc_acq_fresh(int, &u8, u8) int
fn C.blob_ioc_pub2(int, &u8, u8)
fn C.blob_ioc_acq2(int, &u8, u8) int
fn C.blob_evq_at(u32) &u32
fn C.blob_bulk_at(u32) voidptr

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

// --- Multi-process AMP: one process per core, sharing only the IOC region ---

// The core id is i32: C calls entry as `void (*)(int, void *)`, and V's int is 64-bit on a
// 64-bit host.
pub type CoreEntry = fn (core i32, arg voidptr)

// ioc_shared_init places the IOC region in shared memory. Call ONCE, before any
// start_core, so every per-core process sees the same channels.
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
// without a full IOC channel. Out-of-band from the signal channels.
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

// --- IOC: the only memory shared between partitions (last-is-best mailboxes, and the event
// queues' arena) ---

// ioc_write publishes a value to a channel. Only the owning partition writes it — the
// generator's rule; no MPU guards the region (none is configured on any target).
pub fn ioc_write(idx int, src voidptr, len u8) {
	C.blob_ioc_write(idx, unsafe { &u8(src) }, len)
}

// ioc_read returns the latest value on a channel; false if nothing was ever
// written (so a reader treats an unwritten channel as "no data / invalid").
pub fn ioc_read(idx int, dst voidptr, max_len u8) bool {
	return C.blob_ioc_read(idx, unsafe { &u8(dst) }, max_len) != 0
}

// ioc_publish / ioc_acquire: lock-free triple-buffer variant. Wait-free for both
// sides (never retries) for arbitrary non-scalar payloads, at 3x memory. Use for
// readers that must never spin; otherwise prefer ioc_write/ioc_read.
pub fn ioc_publish(idx int, src voidptr, len u8) {
	C.blob_ioc_pub(idx, unsafe { &u8(src) }, len)
}

pub fn ioc_acquire(idx int, dst voidptr, max_len u8) bool {
	return C.blob_ioc_acq(idx, unsafe { &u8(dst) }, max_len) != 0
}

// ioc_acquire_fresh: triple-buffer acquire that returns true only for a NEW publication
// (dst still receives the best-known value either way). For consumers with a staleness
// deadline — "ever written" would satisfy the deadline forever on one old value.
pub fn ioc_acquire_fresh(idx int, dst voidptr, max_len u8) bool {
	return C.blob_ioc_acq_fresh(idx, unsafe { &u8(dst) }, max_len) != 0
}

// ioc_publish2 / ioc_acquire2: double-buffer variant (2x memory). Wait-free both
// sides; tear-free when the reader keeps up with the write interval. The
// memory-conscious choice when 3x SRAM is too costly.
pub fn ioc_publish2(idx int, src voidptr, len u8) {
	C.blob_ioc_pub2(idx, unsafe { &u8(src) }, len)
}

pub fn ioc_acquire2(idx int, dst voidptr, max_len u8) bool {
	return C.blob_ioc_acq2(idx, unsafe { &u8(dst) }, max_len) != 0
}

// evq_at is where the event queue at word `off` of the shared region starts; comm/evq is its one
// caller, and the ring in it is boards/common/evq.h.
pub fn evq_at(off u32) &u32 {
	return C.blob_evq_at(off)
}

// bulk_at is where the buffer pool at byte `off` of the shared region starts; comm/bulk is its one
// caller, and the pool in it is boards/common/bulk.h.
pub fn bulk_at(off u32) voidptr {
	return C.blob_bulk_at(off)
}
