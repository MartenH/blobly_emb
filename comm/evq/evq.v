// evq: the V face of boards/common/evq.h, the ring under a queued [[signal]] — what generated code
// calls to send an event and to take one (docs/communication.md "Queued signals"). A module of its
// own for the reason comm/bulk is one: V3 stops declaring a module's C functions once a file in it
// includes a header, and the generated `gen` module needs its others declared.
//
// A queue is named by where its storage starts: `off` words into one zeroed arena the platform owns
// (`at`: the host's shared IOC region, on a target this module's `g_evq`). loom2v lays the queues
// out, so a sender and a reader hold a number each and no partition owns memory the other writes
// (docs/memory-protection.md). One producer thread, one consumer thread per queue.
module evq

// boards/common is on the target C path (BOARD_INCS); a host build compiles from the repo root
#flag -I @VMODROOT/boards/common
#include "evq.h"

fn C.evq_push(q &u32, cap u32, size u32, item voidptr) i32
fn C.evq_drop(q &u32, n u32)
fn C.evq_pending(q &u32, cap u32) i32
fn C.evq_pop(q &u32, cap u32, size u32, item voidptr, seen &u32, lost &u32) i32
fn C.evq_lost(q &u32) u32
fn C.evq_peak(q &u32) u32

// push queues one item; false when the queue was full, the item then counted lost
@[inline]
pub fn push(off u32, cap u32, size u32, item voidptr) bool {
	return C.evq_push(at(off), cap, size, item) != 0
}

// drop counts n events the producer had no room to hand over at all
@[inline]
pub fn drop(off u32, n u32) {
	C.evq_drop(at(off), n)
}

// pending: pop has something to do, nearly always an item to take
@[inline]
pub fn pending(off u32, cap u32) bool {
	return C.evq_pending(at(off), cap) != 0
}

// pop takes the oldest item, with how many were lost just before it; false when none waits, and then
// `item` and `lost` are as they were. `seen` is the consumer's own state, 0 at start.
@[inline]
pub fn pop(off u32, cap u32, size u32, item voidptr, seen &u32, lost &u32) bool {
	return C.evq_pop(at(off), cap, size, item, seen, lost) != 0
}

// lost: every item dropped since boot (wraps)
@[inline]
pub fn lost(off u32) u32 {
	return C.evq_lost(at(off))
}

// peak: the deepest the queue has been
@[inline]
pub fn peak(off u32) u32 {
	return C.evq_peak(at(off))
}
