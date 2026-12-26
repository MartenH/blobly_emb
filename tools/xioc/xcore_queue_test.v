module main

import sync.stdatomic
import time

// @verifies REQ-EVQ-001 REQ-EVQ-002 REQ-EVQ-003 REQ-EVQ-008 REQ-EVQ-009 REQ-MPU-017
// The event queues between two cores (boards/common/xevq.h through xcore_owner.c and xcore_sat.c) on
// the host, against a two-core board's xcore.h as xcore_down_test.v: the two windows are ordinary
// arrays, and the two halves run as two threads. Covered in both directions: events in order through
// many turns of the ring, a loss counted and in its place, events sent before the reader is up or
// while it restarts, a sender's restart under a reader that keeps taking, a reader of another build
// taking nothing, and a core that writes anything at all into the words the two share.

#flag -I @VMODROOT/tools/xioc/testdata

$if xcore_s32k358 ? {
	#flag -I @VMODROOT/boards/s32k358frdm
} $else $if xcore_linux ? {
	#flag -I @VMODROOT/boards/linux
} $else {
	#flag -I @VMODROOT/boards/h755zi
}

#flag -I @VMODROOT/boards/common
#include "xcore_gen.h"
#include "xcore_owner.c"
#include "xcore_sat.c"

fn C.xcore_owner_begin()
fn C.xcore_owner_commit()
fn C.xcore_layout_request()
fn C.xcore_layout_ok() int
fn C.xcore_layout_retract()
fn C.xcore_layout_publish()
fn C.xcore_oq_init(ring u32)
fn C.xcore_oq_push(ring u32, end u32, cap u32, size u32, item voidptr) int
fn C.xcore_oq_room(ring u32, end u32, cap u32) int
fn C.xcore_oq_taking(ring u32, end u32, on int)
fn C.xcore_oq_drop(ring u32, n u32)
fn C.xcore_oq_pending(ring u32, end u32, cap u32) int
fn C.xcore_oq_pop(ring u32, end u32, cap u32, size u32, item voidptr, lost &u32) int
fn C.xcore_uq_init(ring u32)
fn C.xcore_uq_push(ring u32, end u32, cap u32, size u32, item voidptr) int
fn C.xcore_uq_drop(ring u32, n u32)
fn C.xcore_uq_pending(ring u32, end u32, cap u32) int
fn C.xcore_uq_pop(ring u32, end u32, cap u32, size u32, item voidptr, lost &u32) int
fn C.xcore_test_sram() &u32
fn C.xcore_test_up_sram() &u32
fn C.xcore_test_handshake() &u32
fn C.EVQ_WORDS(cap u32, size u32) u32

struct Event {
mut:
	boot u32
	n    u32
	chk  u64
	tag  u8
}

const cap = u32(5)
const size = u32(sizeof(Event))
const ring = u32(64)
const end = u32(512)

fn event(boot u32, n u32) Event {
	return Event{
		boot: boot
		n:    n
		chk:  (u64(~n) << 32) | u64(boot ^ n)
		tag:  u8(n)
	}
}

fn whole(e Event) bool {
	return e.chk == event(e.boot, e.n).chk && e.tag == u8(e.n)
}

// Way is one direction: the same test runs on both
struct Way {
	up bool // satellite -> owner
}

const ways = [Way{false}, Way{true}]

// sender_boot: the sending core's boot, in the order the generated boot() has it
fn (w Way) sender_boot() {
	if w.up {
		C.xcore_layout_retract()
		C.xcore_uq_init(ring)
		C.xcore_layout_publish()
	} else {
		C.xcore_owner_begin()
		C.xcore_oq_init(ring)
		C.xcore_owner_commit()
	}
}

fn (w Way) reader_boot() {
	if w.up {
		C.xcore_owner_begin()
		C.xcore_owner_commit()
		C.xcore_layout_request()
	} else {
		C.xcore_layout_retract()
		C.xcore_layout_publish()
	}
}

fn (w Way) push(e Event) bool {
	return if w.up {
		C.xcore_uq_push(ring, end, cap, size, &e) != 0
	} else {
		C.xcore_oq_push(ring, end, cap, size, &e) != 0
	}
}

fn (w Way) drop(n u32) {
	if w.up {
		C.xcore_uq_drop(ring, n)
	} else {
		C.xcore_oq_drop(ring, n)
	}
}

fn (w Way) pending() bool {
	return if w.up {
		C.xcore_uq_pending(ring, end, cap) != 0
	} else {
		C.xcore_oq_pending(ring, end, cap) != 0
	}
}

fn (w Way) pop(mut e Event, lost &u32) bool {
	return if w.up {
		C.xcore_uq_pop(ring, end, cap, size, &e, lost) != 0
	} else {
		C.xcore_oq_pop(ring, end, cap, size, &e, lost) != 0
	}
}

fn (w Way) take(n u32, lost u32) {
	mut e := Event{}
	mut l := u32(77)
	assert w.pending(), '${w}: nothing waiting, event ${n} expected'
	assert w.pop(mut e, &l), '${w}: no event ${n}'
	assert whole(e) && e.n == n && l == lost, '${w}: took ${e.n} after ${l} lost, not ${n} after ${lost}'
}

fn (w Way) empty() {
	mut e := Event{}
	mut l := u32(0)
	assert !w.pending() && !w.pop(mut e, &l), '${w}: took ${e}'
}

fn garbage(v u32) {
	for i in 0 .. 1024 {
		unsafe {
			C.xcore_test_sram()[i] = v ^ (u32(i) * 2654435761)
			C.xcore_test_up_sram()[i] = v ^ (u32(i) * 2246822519)
		}
	}
	for i in 0 .. 3 {
		unsafe {
			C.xcore_test_handshake()[i] = v + u32(i)
		}
	}
}

// both cores up, the owner first as on the boards
fn (w Way) boot(v u32) {
	garbage(v)
	if w.up {
		w.reader_boot()
		w.sender_boot()
	} else {
		w.sender_boot()
		w.reader_boot()
	}
}

fn test_events_arrive_in_order_through_many_turns() {
	for w in ways {
		for v in [u32(0), 0xDEADBEEF, 0xFFFFFFFF] {
			w.boot(v)
			w.empty()
			mut next := u32(0)
			for round in u32(0) .. 60 {
				n := 1 + round % cap
				for i in u32(0) .. n {
					assert w.push(event(1, next + i))
				}
				for i in u32(0) .. n {
					w.take(next + i, 0)
				}
				w.empty()
				next += n
			}
		}
	}
}

fn test_a_full_queue_drops_the_new_event_and_says_so_with_the_next() {
	for w in ways {
		w.boot(0x5A5A5A5A)
		for n in u32(0) .. cap {
			assert w.push(event(1, n))
		}
		assert !w.push(event(1, 90)) && !w.push(event(1, 91))
		w.drop(3)
		w.take(0, 0)
		assert w.push(event(1, 5))
		for n in u32(1) .. cap {
			w.take(n, 0)
		}
		w.take(5, 5)
		w.empty()
	}
}

// room answers what a controller would: yes only while the reader says it takes, and a push then fits.
// Asking counts no loss.
fn test_room_is_the_reader_taking_and_a_push_that_fits() {
	w := Way{false}
	garbage(0xDEADBEEF)
	w.sender_boot()
	assert C.xcore_oq_room(ring, end, cap) == 0 // the reader is not up
	w.reader_boot()
	assert C.xcore_oq_room(ring, end, cap) == 0 // ... and has not said
	mut sent := u32(0)
	for _ in 0 .. 3 {
		C.xcore_oq_taking(ring, end, 1)
		for _ in u32(0) .. cap {
			assert C.xcore_oq_room(ring, end, cap) != 0
			assert w.push(event(1, sent))
			sent++
		}
		assert C.xcore_oq_room(ring, end, cap) == 0
		for n in sent - cap .. sent {
			w.take(n, 0) // nothing lost: asking is not a push
			assert C.xcore_oq_room(ring, end, cap) != 0
		}
		C.xcore_oq_taking(ring, end, 0)
		assert C.xcore_oq_room(ring, end, cap) == 0 // empty, and nothing would be passed on
	}
	// what the reader told one boot of the sender is no answer to the next
	C.xcore_oq_taking(ring, end, 1)
	w.sender_boot()
	assert C.xcore_oq_room(ring, end, cap) == 0
	C.xcore_oq_taking(ring, end, 1)
	assert C.xcore_oq_room(ring, end, cap) != 0
}

// Events sent before the reading core has run at all wait for it, as on one core.
fn test_events_sent_before_the_reader_is_up_wait_for_it() {
	for w in ways {
		garbage(0x01234567)
		w.sender_boot()
		for n in u32(0) .. cap + 2 {
			assert w.push(event(1, n)) == (n < cap)
		}
		w.reader_boot()
		if w.up {
			w.empty() // the satellite has not acknowledged this owner boot yet
			C.xcore_layout_publish() // its next tick
		}
		for n in u32(0) .. cap {
			w.take(n, 0)
		}
		assert w.push(event(1, 7))
		w.take(7, 2)
	}
}

fn test_a_restarted_reader_goes_on_where_it_was() {
	for w in ways {
		w.boot(0x89ABCDEF)
		for n in u32(0) .. 4 {
			assert w.push(event(1, n))
		}
		w.take(0, 0)
		w.take(1, 0)
		w.reader_boot()
		for n in u32(4) .. 7 {
			assert w.push(event(1, n))
		}
		assert !w.push(event(1, 7)), 'the two untaken events still have their places'
		if w.up {
			C.xcore_layout_publish()
		}
		for n in u32(2) .. 7 {
			w.take(n, 0)
		}
		assert w.push(event(1, 8))
		w.take(8, 1)
	}
}

fn test_a_restarted_sender_starts_an_empty_queue() {
	for w in ways {
		w.boot(0x13579BDF)
		for n in u32(0) .. 4 {
			assert w.push(event(1, n))
		}
		w.take(0, 0)
		w.take(1, 0)
		w.sender_boot()
		w.empty()
		for n in u32(0) .. cap {
			assert w.push(event(2, n)), 'the old tail held a place'
		}
		for n in u32(0) .. cap {
			w.take(n, 0)
		}
		w.empty()
	}
}

// A sender of another build: its acknowledgement does not match this layout, so nothing in its window
// is read as a queue.
fn test_a_sender_of_another_build_is_not_read() {
	for w in ways {
		w.boot(0x2468ACE0)
		assert w.push(event(1, 0))
		unsafe {
			mut cells := if w.up { C.xcore_test_handshake() } else { C.xcore_test_sram() }
			at := if w.up { 1 } else { 0 } // XCORE_LAYOUT_ACK_ADDR, XCORE_OW_ACK_ADDR
			good := cells[at]
			for other in [u32(0), good ^ 1] {
				cells[at] = other
				w.empty()
			}
			cells[at] = good
		}
		w.take(0, 0)
	}
}

// the two windows' first channel byte, as words of the test's arrays
const ow_at = int((C.XCORE_OW_CH_ADDR - C.XCORE_OW_BASE) / 4)
const xw_at = 0

// of the queue's two pieces, the one in the array of the satellite's window (`up_array`) or the owner's:
// its first word and how many it has
fn (w Way) piece(up_array bool) (int, int) {
	base := if up_array { xw_at } else { ow_at }
	if up_array == w.up {
		return base + int(ring / 4), int(C.EVQ_WORDS(cap, size))
	}
	return base + int(end / 4), int(C.XEVQ_END_WORDS)
}

fn window(up_array bool) &u32 {
	return if up_array { C.xcore_test_up_sram() } else { C.xcore_test_sram() }
}

struct Odd {
mut:
	seed u32
}

// next is a value at an edge of what a queue's words may hold, or any at all
fn (mut o Odd) next() u32 {
	edges := [u32(0), 1, cap - 1, cap, cap + 1, 2 * cap - 1, 2 * cap, 2 * cap + 1, 0x7FFF_FFFF,
		0x8000_0000, 0xFFFF_FFFE, 0xFFFF_FFFF]!
	o.seed = o.seed * 1664525 + 1013904223
	v := o.seed >> 8
	return if v & 0xF0000 == 0 { v * 2654435761 } else { edges[v % u32(edges.len)] }
}

// Whatever a core that has gone wrong leaves in the words the two share, neither side writes a word
// that is not the queue's, says that an event waits which it then cannot take, or takes for ever.
fn test_no_word_the_cores_share_leads_out_of_the_queue() {
	mut odd := Odd{}
	mut taken := 0
	mut refused := 0
	for w in ways {
		ring_word, _ := w.piece(w.up)
		end_word, _ := w.piece(!w.up)
		for round in u32(0) .. 4000 {
			w.boot(round * 0x01000193)
			unsafe {
				mut r := &window(w.up)[ring_word]
				mut e := &window(!w.up)[end_word]
				for i in 0 .. 3 {
					r[i] = odd.next()
					e[1 + i] = odd.next()
				}
				if odd.next() & 1 == 0 {
					r[3] = odd.next()
				}
				e[0] = if odd.next() & 1 == 0 { r[3] } else { odd.next() }
			}
			mut before := [][]u32{len: 2, init: []u32{len: 1024}}
			for k in 0 .. 2 {
				for i in 0 .. 1024 {
					before[k][i] = unsafe { window(k == 1)[i] }
				}
			}
			if !w.push(event(1, 1)) {
				refused++
			}
			if !w.up {
				C.xcore_oq_room(ring, end, cap)
			}
			mut n := 0
			for looks := 0; w.pending(); looks++ {
				assert looks <= int(cap), '${w}: more events than the queue holds'
				mut e := Event{}
				mut lost := u32(0)
				if w.pop(mut e, &lost) {
					n++
				} else {
					assert !w.pending(), '${w}: an event waits and there is none'
				}
			}
			taken += n
			// both sides have been there: the queue is itself again, unless its boot says it is not there
			if unsafe { window(w.up)[ring_word + 3] } != 0 {
				w.push(event(1, 2))
				mut e := Event{}
				mut lost := u32(0)
				for _ in 0 .. 2 {
					if w.pop(mut e, &lost) {
						break
					}
				}
				assert e == event(1, 2), '${w}: the queue did not recover'
			}
			for k in 0 .. 2 {
				first, count := w.piece(k == 1)
				for i in 0 .. 1024 {
					own := i >= first && i < first + count
					assert own || unsafe { window(k == 1)[i] } == before[k][i], '${w}: word ${i} of window ${k} is not the queue\'s'
				}
			}
		}
	}
	assert taken > 1000 && refused > 1000, 'one side of the checks only: ${taken} taken, ${refused} refused'
}

const stress_boots = u32(400)
const stress_events = u32(600)

// how often the sender waits until the reader has met its boot: without it a loaded machine may run
// the two one after the other, and nothing is tested
const stress_meet = u32(8)

fn stress_sender(w Way, done &u64, met &u64) {
	for b in u32(1) .. stress_boots + 1 {
		if b > 1 {
			w.sender_boot()
		}
		for n in u32(0) .. stress_events {
			w.push(event(b, n)) // one refused is in the count the next event carries
		}
		for b % stress_meet == 0 && stdatomic.load_u64(met) < b {
			time.sleep(20 * time.microsecond)
		}
	}
	stdatomic.store_u64(done, 1)
}

// The reader keeps taking while the sender restarts under it again and again: every event it takes is
// whole, in order within its boot and accounted for by the loss count, and no event of an earlier
// boot follows one of a later.
fn test_a_reader_beside_a_restarting_sender_never_takes_a_mixed_event() {
	for w in ways {
		w.boot(0x0F0F0F0F)
		mut done := u64(0)
		mut met := u64(0)
		t := spawn stress_sender(w, &done, &met)
		mut boot := u32(1)
		mut next := u32(0)
		mut boots := u32(1)
		for {
			mut e := Event{}
			mut lost := u32(0)
			last := stdatomic.load_u64(&done) == 1 // asked before the look, so an empty look after it is the end
			if !w.pop(mut e, &lost) {
				if last {
					break
				}
				continue
			}
			assert whole(e), '${w}: mixed event ${e}'
			assert e.boot >= boot, '${w}: boot ${e.boot} after ${boot}'
			if e.boot > boot {
				boot = e.boot
				boots++
				stdatomic.store_u64(&met, boot)
				next = 0
			}
			assert e.n == next + lost, '${w}: event ${e.n} of boot ${boot} after ${next} and ${lost} lost'
			next = e.n + 1
		}
		t.wait()
		assert boots >= stress_boots / stress_meet, '${w}: only ${boots} boots seen'
	}
}
