module evq

import time

// @verifies REQ-EVQ-001 REQ-EVQ-002 REQ-EVQ-003 REQ-EVQ-009

struct Item {
mut:
	n   u32
	tag u8
	inv u32
}

const cap = u32(3)
const size = u32(sizeof(Item))

// Each test has a queue of its own in the host's arena, which starts zeroed: EVQ_WORDS(3, 12) = 16
// words, EVQ_WORDS(5, 12) = 24. The consumer's side of one:
struct Reader {
mut:
	seen u32
	lost u32
	item Item
}

fn put(q u32, n u32) bool {
	it := Item{
		n:   n
		tag: u8(n)
		inv: ~n
	}
	return push(q, cap, size, &it)
}

fn (mut r Reader) take(q u32) bool {
	r.lost = 0
	return pop(q, cap, size, &r.item, &r.seen, &r.lost)
}

// Every event arrives once, oldest first, through many turns of the ring (cap is no power of two).
fn test_fifo_over_many_wraps() {
	q := u32(0)
	mut r := Reader{}
	assert !pending(q, cap)
	assert !r.take(q)
	mut next := u32(0)
	for round in u32(0) .. 50 {
		n := 1 + round % cap
		for i in u32(0) .. n {
			assert put(q, next + i)
		}
		for i in u32(0) .. n {
			assert pending(q, cap)
			assert r.take(q)
			assert r.item.n == next + i && r.item.tag == u8(next + i) && r.item.inv == ~(next + i)
			assert r.lost == 0
		}
		assert !pending(q, cap)
		next += n
	}
	assert lost(q) == 0
	assert peak(q) == cap
}

// A full queue keeps what it holds and refuses the new event; the loss is reported with the first
// event queued after it, not with the older ones still waiting.
fn test_overflow_drops_the_newest_and_places_the_loss() {
	q := u32(32)
	mut r := Reader{}
	for n in u32(0) .. 3 {
		assert put(q, n)
	}
	assert !put(q, 3)
	assert !put(q, 4)
	assert lost(q) == 2
	assert r.take(q) && r.item.n == 0 && r.lost == 0
	assert put(q, 5) // room again, after two losses
	assert r.take(q) && r.item.n == 1 && r.lost == 0
	assert r.take(q) && r.item.n == 2 && r.lost == 0
	assert r.take(q) && r.item.n == 5 && r.lost == 2
	assert put(q, 6)
	assert r.take(q) && r.item.n == 6 && r.lost == 0
}

// Events the sender had no room to stage at all are counted the same way.
fn test_drop_is_seen_by_the_consumer() {
	q := u32(64)
	mut r := Reader{}
	assert put(q, 1)
	drop(q, 7)
	assert put(q, 2)
	assert r.take(q) && r.lost == 0
	assert r.take(q) && r.item.n == 2 && r.lost == 7
}

// The loss counter wraps; the consumer reads a difference, so the wrap is invisible to it.
fn test_loss_counter_wrap() {
	q := u32(96)
	unsafe {
		at(q)[1] = 0xFFFF_FFFF
	}
	mut r := Reader{
		seen: 0xFFFF_FFFF
	}
	drop(q, 3)
	assert lost(q) == 2
	assert put(q, 1)
	assert r.take(q) && r.lost == 3
}

const race_cap = u32(5)
const race_total = u32(200_000)

fn producer(q u32) {
	for n in u32(1) .. race_total + 1 {
		it := Item{
			n:   n
			tag: u8(n)
			inv: ~n
		}
		push(q, race_cap, size, &it)
		if n % 64 == 0 {
			time.sleep(1) // let the consumer in, so both the full and the drained queue occur
		}
	}
	// the last event must get through: it carries the count of any lost before it
	last := Item{
		n:   0xFFFF_FFFF
		inv: 0
	}
	for !push(q, race_cap, size, &last) {
		time.sleep(1)
	}
}

// Two queues side by side in the arena: filling one leaves the other as it was.
fn test_queues_do_not_touch_each_other() {
	a, b := u32(160), u32(160 + 16) // EVQ_WORDS(3, 12) is exactly 16
	mut r := Reader{}
	for n in u32(0) .. 4 {
		put(a, n)
	}
	assert !pending(b, cap) && lost(b) == 0 && peak(b) == 0
	assert put(b, 9)
	assert r.take(b) && r.item.n == 9 && r.lost == 0
	assert lost(a) == 1 && peak(a) == cap
}

// A head or a tail that no push and take leaves (the words are in memory something else may have
// written, and between two cores the other core writes one of them) names no slot, whichever side
// comes first: no old item is taken and no word outside the queue changes. From the first event sent
// after both sides have been there the queue is itself again, and that event says something was lost.
fn test_a_queue_with_a_wrong_position_recovers() {
	q := u32(224)
	words := at(q - 16)
	for pos in [[u32(2 * cap), 0], [u32(0), 2 * cap], [u32(2 * cap), 2 * cap],
		[u32(0xFFFF_FFFF), 0], [u32(0), 0xFFFF_FFFF], [u32(0x8000_0001), 0x8000_0000], [u32(4), 0],
		[u32(0), 1], [u32(2), 4]] {
		for reader_first in [true, false] {
			at_pos := '${pos}, the reader first: ${reader_first}'
			for i in 0 .. 48 {
				unsafe {
					words[i] = 0xA500_0000 + u32(i)
				}
			}
			unsafe {
				words[16], words[19] = pos[0], pos[1]
			}
			mut r := Reader{
				seen: 0xA500_0011
			}
			if reader_first {
				assert !r.take(q), '${at_pos}: an old item was taken'
			}
			put(q, 1)
			for n := 0; pending(q, cap); n++ {
				assert n <= int(cap), '${at_pos}: never done'
				if r.take(q) {
					assert r.item.n == 1 && r.lost > 0, '${at_pos}: ${r}'
				}
			}
			mut gone := r.lost
			for n in u32(2) .. 12 {
				assert put(q, n) && pending(q, cap) && r.take(q), '${at_pos}: event ${n} did not get through'
				gone += r.lost
				assert r.item.n == n && r.item.inv == ~n
				assert (r.lost > 0) == (n == 2 && gone == r.lost && gone > 0), '${at_pos}: event ${n} says ${r.lost} lost'
			}
			assert gone > 0 && gone <= 3, '${at_pos}: ${gone} lost'
			for i in 0 .. 48 {
				if i < 16 || i >= 32 {
					assert unsafe { words[i] } == 0xA500_0000 + u32(i), '${at_pos}: word ${i} changed'
				}
			}
		}
	}
}

// Two threads at full rate: no item is torn, none is repeated or out of order, and every one that
// is missing was counted, exactly where it is missing.
fn test_two_threads_account_for_every_event() {
	q := u32(128)
	t := spawn producer(q)
	mut item := Item{}
	mut seen := u32(0)
	mut gone := u32(0)
	mut prev := u32(0)
	mut got := u32(0)
	for {
		if !pop(q, race_cap, size, &item, &seen, &gone) {
			continue
		}
		if item.n == 0xFFFF_FFFF {
			break
		}
		assert item.inv == ~item.n && item.tag == u8(item.n)
		assert item.n == prev + gone + 1
		prev = item.n
		got++
	}
	t.wait()
	assert got > 0
	// the closing item's own retries are counted lost too, so the total is at least the gap
	assert got + lost(q) >= race_total
}
