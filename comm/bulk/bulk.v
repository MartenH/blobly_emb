// bulk: the V face of boards/common/bulk.h, the bulk transport pool (docs/bulk-transport.md) —
// what generated images call for their pools. A module of its own because the header is the one
// C include generated code needs, and V3 stops declaring a module's C functions once a file in it
// includes a header (it takes the header to declare them): in the generated `gen` module that
// silenced the declaration of every other glue function the image calls.
module bulk

// boards/common is on the target C path (BOARD_INCS); a host build compiles from the repo root,
// so the include is anchored at the v.mod root
#flag -I @VMODROOT/boards/common
#include "bulk.h"

// C.bulk_t is a pool as either side holds it: where the part each side writes is. Passed by value.
pub struct C.bulk_t {
pub:
	tx voidptr
	rx voidptr
}

fn C.bulk_parts(tx voidptr, rx voidptr) C.bulk_t
fn C.bulk_in(mem voidptr, nbuf u32, bufsz u32) C.bulk_t

fn C.bulk_init(b C.bulk_t, nbuf u32, bufsz u32)
fn C.bulk_retract(b C.bulk_t)
fn C.bulk_forget(b C.bulk_t)
fn C.bulk_valid(b C.bulk_t, nbuf u32, bufsz u32) int
fn C.bulk_loan(b C.bulk_t, nbuf u32) int
fn C.bulk_publish(b C.bulk_t, nbuf u32, idx u32, len u32)
fn C.bulk_ready(b C.bulk_t, nbuf u32) u32
fn C.bulk_take(b C.bulk_t, nbuf u32, bufsz u32, len &u32) int
fn C.bulk_release(b C.bulk_t, nbuf u32, idx u32)
fn C.bulk_buf(b C.bulk_t, nbuf u32, bufsz u32, idx u32) &u8
fn C.bulk_overflows(b C.bulk_t) u32
fn C.bulk_rejected(b C.bulk_t) u32
fn C.bulk_free(b C.bulk_t, nbuf u32) u32
fn C.bulk_published(b C.bulk_t) u32
fn C.bulk_released(b C.bulk_t) u32

// parts is the pool whose producer's part is at `tx` and whose consumer's part is at `rx`: between two
// cores, each in the memory its own core writes.
@[inline]
pub fn parts(tx voidptr, rx voidptr) C.bulk_t {
	return C.bulk_parts(tx, rx)
}

// in_mem is the pool in one piece of memory
@[inline]
pub fn in_mem(mem voidptr, nbuf u32, bufsz u32) C.bulk_t {
	return C.bulk_in(mem, nbuf, bufsz)
}

@[inline]
pub fn init(b C.bulk_t, nbuf u32, bufsz u32) {
	C.bulk_init(b, nbuf, bufsz)
}

@[inline]
pub fn retract(b C.bulk_t) {
	C.bulk_retract(b)
}

@[inline]
pub fn forget(b C.bulk_t) {
	C.bulk_forget(b)
}

@[inline]
pub fn valid(b C.bulk_t, nbuf u32, bufsz u32) bool {
	return C.bulk_valid(b, nbuf, bufsz) != 0
}

@[inline]
pub fn loan(b C.bulk_t, nbuf u32) int {
	return C.bulk_loan(b, nbuf)
}

@[inline]
pub fn publish(b C.bulk_t, nbuf u32, idx u32, len u32) {
	C.bulk_publish(b, nbuf, idx, len)
}

@[inline]
pub fn ready(b C.bulk_t, nbuf u32) u32 {
	return C.bulk_ready(b, nbuf)
}

@[inline]
pub fn take(b C.bulk_t, nbuf u32, bufsz u32, len &u32) int {
	return C.bulk_take(b, nbuf, bufsz, len)
}

@[inline]
pub fn release(b C.bulk_t, nbuf u32, idx u32) {
	C.bulk_release(b, nbuf, idx)
}

@[inline]
pub fn buf(b C.bulk_t, nbuf u32, bufsz u32, idx u32) &u8 {
	return C.bulk_buf(b, nbuf, bufsz, idx)
}

@[inline]
pub fn overflows(b C.bulk_t) u32 {
	return C.bulk_overflows(b)
}

@[inline]
pub fn rejected(b C.bulk_t) u32 {
	return C.bulk_rejected(b)
}

@[inline]
pub fn free(b C.bulk_t, nbuf u32) u32 {
	return C.bulk_free(b, nbuf)
}

@[inline]
pub fn published(b C.bulk_t) u32 {
	return C.bulk_published(b)
}

@[inline]
pub fn released(b C.bulk_t) u32 {
	return C.bulk_released(b)
}
