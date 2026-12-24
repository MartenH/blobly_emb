// evq: the V face of boards/common/evq.h, the ring under a queued [[signal]] — what generated code
// calls to send an event and to take one (docs/communication.md "Queued signals"). A module of its
// own for the reason comm/bulk is one: V3 stops declaring a module's C functions once a file in it
// includes a header, and the generated `gen` module needs its others declared.
//
// A queue is a zeroed `[words(cap, size)]u32` in bss. One producer thread, one consumer thread.
module evq

// boards/common is on the target C path (BOARD_INCS); a host build compiles from the repo root
#flag -I @VMODROOT/boards/common
#include "evq.h"

fn C.evq_push(q &u32, cap u32, size u32, item voidptr) i32
fn C.evq_drop(q &u32, n u32)
fn C.evq_pending(q &u32) i32
fn C.evq_pop(q &u32, cap u32, size u32, item voidptr, seen &u32, lost &u32) i32
fn C.evq_lost(q &u32) u32
fn C.evq_peak(q &u32) u32

// push queues one item; false when the queue was full, the item then counted lost
@[inline]
pub fn push(q &u32, cap u32, size u32, item voidptr) bool {
	return C.evq_push(q, cap, size, item) != 0
}

// drop counts n events the producer had no room to hand over at all
@[inline]
pub fn drop(q &u32, n u32) {
	C.evq_drop(q, n)
}

// pending: an item is waiting
@[inline]
pub fn pending(q &u32) bool {
	return C.evq_pending(q) != 0
}

// pop takes the oldest item, with how many were lost just before it; false (nothing written) when
// none waits. `seen` is the consumer's own state, 0 at start.
@[inline]
pub fn pop(q &u32, cap u32, size u32, item voidptr, seen &u32, lost &u32) bool {
	return C.evq_pop(q, cap, size, item, seen, lost) != 0
}

// lost: every item dropped since boot (wraps)
@[inline]
pub fn lost(q &u32) u32 {
	return C.evq_lost(q)
}

// peak: the deepest the queue has been
@[inline]
pub fn peak(q &u32) u32 {
	return C.evq_peak(q)
}
