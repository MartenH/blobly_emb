module main

// @verifies REQ-BULK-001 REQ-BULK-002 REQ-BULK-003 REQ-BULK-004 REQ-BULK-005
// The portable bulk pool + descriptor ring (boards/common/bulk.h) on the host — the
// sim-first proof before any board work. Three layers:
//   1. the single-threaded contract: FIFO order, loan exhaustion (fallible + counted),
//      recycle after release;
//   2. a max-rate producer THREAD against a consuming test body: every consumed payload
//      is one complete published payload (word[i] == word[0] + i), order strictly
//      forward, counts add up — interleaving-independent assertions only;
//   3. the same across PROCESSES (fork + MAP_SHARED mmap) — the AMP model: two address
//      spaces sharing only the region, which is what the H755's two cores are to each
//      other. The plain-store discipline (XIOC_LD/ST/DMB seams) is what makes this the
//      same code path CI can test off-Arm (REQ-BULK-003).
//
// Honesty note (same as tools/xioc): x86's memory model is stronger than two Cortex
// cores over an AXI fabric — green here proves the LOGIC (ownership transfer, ordering,
// exhaustion), not the silicon. The H755 run rides the bench queue.

#flag -I @VMODROOT/boards/common
#include "bulk.h"
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

struct C.bulk_t {
	tx voidptr
	rx voidptr
}

fn C.bulk_in(mem voidptr, nbuf u32, bufsz u32) C.bulk_t
fn C.bulk_parts(tx voidptr, rx voidptr) C.bulk_t
fn C.bulk_init(b C.bulk_t, nbuf u32, bufsz u32)
fn C.bulk_retract(b C.bulk_t)
fn C.bulk_forget(b C.bulk_t)
fn C.bulk_valid(b C.bulk_t, nbuf u32, bufsz u32) int
fn C.bulk_loan(b C.bulk_t, nbuf u32) int
fn C.bulk_overflows(b C.bulk_t) u32
fn C.bulk_rejected(b C.bulk_t) u32
fn C.bulk_free(b C.bulk_t, nbuf u32) u32
fn C.bulk_buf(b C.bulk_t, nbuf u32, bufsz u32, idx u32) &u8
fn C.bulk_publish(b C.bulk_t, nbuf u32, idx u32, len u32)
fn C.bulk_ready(b C.bulk_t, nbuf u32) u32
fn C.bulk_take(b C.bulk_t, nbuf u32, bufsz u32, len &u32) int
fn C.bulk_release(b C.bulk_t, nbuf u32, idx u32)
fn C.bulk_released(b C.bulk_t) u32
fn C.BULK_TX_BYTES(nbuf u32, bufsz u32) u32
fn C.BULK_RX_BYTES(nbuf u32) u32

fn C.mmap(addr voidptr, len uint, prot int, flags int, fd int, off i64) voidptr
fn C.munmap(addr voidptr, len uint) int
fn C.mprotect(addr voidptr, len uint, prot int) int
fn C.fork() int
fn C.waitpid(pid int, status &int, options int) int
fn C._exit(code int)

const nbuf = u32(4)
const bufsz = u32(256) // 64 u32 words per payload
const words = int(bufsz / 4)
const region_bytes = uint(8192) // > BULK_BYTES(4, 256) = 64 + 1024 + 64

__global (
	g_region [8256]u8 // 8192 + 63 slack: region() rounds the base to the 32 B alignment
	// the parts require (a byte arena guarantees none — codex #213)
)

fn region() C.bulk_t {
	base := (uint(voidptr(&g_region[0])) + 31) & ~uint(31)
	return C.bulk_in(voidptr(base), nbuf, bufsz)
}

fn fill(b C.bulk_t, idx u32, seq u32) {
	mut p := unsafe { &u32(C.bulk_buf(b, nbuf, bufsz, idx)) }
	for i in 0 .. words {
		unsafe {
			p[i] = seq + u32(i) // the consistency invariant: word[i] - word[0] == i
		}
	}
}

// check returns the payload's base seq after asserting it is one COMPLETE payload.
fn check(b C.bulk_t, idx u32, len u32) u32 {
	assert len == bufsz
	p := unsafe { &u32(C.bulk_buf(b, nbuf, bufsz, idx)) }
	base := unsafe { p[0] }
	for i in 1 .. words {
		v := unsafe { p[i] }
		assert v - base == u32(i), 'torn payload: word ${i} of base ${base} reads ${v}'
	}
	return base
}

fn test_fifo_exhaustion_and_recycle() {
	b := region()
	C.bulk_init(b, nbuf, bufsz)
	assert C.bulk_valid(b, nbuf, bufsz) == 1
	assert C.bulk_overflows(b) == 0

	// loan the WHOLE pool, publish in order
	mut loaned := []int{}
	for s in 0 .. int(nbuf) {
		idx := C.bulk_loan(b, nbuf)
		assert idx >= 0
		fill(b, u32(idx), u32(1000 + s * 100))
		loaned << idx
	}
	// pool exhausted: loan fails and every failure is COUNTED (REQ-BULK-002 is the
	// counter, not just the -1 — a green test must notice a broken increment)
	assert C.bulk_loan(b, nbuf) == -1
	assert C.bulk_loan(b, nbuf) == -1
	assert C.bulk_overflows(b) == 2
	for s, idx in loaned {
		C.bulk_publish(b, nbuf, u32(idx), bufsz)
		assert C.bulk_ready(b, nbuf) == u32(s + 1)
	}
	// consume: publish order, complete payloads
	for s in 0 .. int(nbuf) {
		mut len := u32(0)
		idx := C.bulk_take(b, nbuf, bufsz, &len)
		assert idx >= 0
		assert check(b, u32(idx), len) == u32(1000 + s * 100)
		C.bulk_release(b, nbuf, u32(idx))
	}
	mut l := u32(0)
	assert C.bulk_take(b, nbuf, bufsz, &l) == -1
	// released buffers loan again — the pool recycles. The loaned buffer stays the
	// producer's (publish-or-keep; a producer never calls release — its cursor is
	// consumer-owned, codex #213), so the pool now has nbuf-1 loanable buffers.
	idx2 := C.bulk_loan(b, nbuf)
	assert idx2 >= 0
	fill(b, u32(idx2), 9000)
	C.bulk_publish(b, nbuf, u32(idx2), bufsz)
	idx3 := C.bulk_take(b, nbuf, bufsz, &l)
	assert idx3 == idx2 && check(b, u32(idx3), l) == 9000
	C.bulk_release(b, nbuf, u32(idx3))
}

// The words of a pool's two parts, as a core that has gone wrong writes them: the producer's (bulk_tx_t,
// the ready ring, the lengths, the buffers) and the consumer's (bulk_rx_t, the free ring).
const t_nbuf = 1
const t_bufsz = 2
const t_r_head = 3
const t_f_tail = 4
const t_ready = 8
const t_len = t_ready + int(nbuf)
const t_words = t_len + int(nbuf) + 4 * words // BULK_TX_BYTES(4, 256) / 4
const r_r_tail = 1
const r_f_head = 2
const r_free = 8
const r_words = r_free + 8 // BULK_RX_BYTES(4) / 4

// inside: the bytes of a buffer the pool gave out are the pool's
fn inside(b C.bulk_t, idx int) bool {
	first := uint(b.tx) + 64 // the cursors and the two arrays, to the 32 B line
	at := uint(voidptr(C.bulk_buf(b, nbuf, bufsz, u32(idx))))
	return at >= first && at + bufsz <= first + nbuf * bufsz
}

fn test_a_wrong_number_or_length_is_passed_over() {
	b := region()
	mut t := unsafe { &u32(b.tx) }
	mut r := unsafe { &u32(b.rx) }
	C.bulk_init(b, nbuf, bufsz)
	assert C.bulk_rejected(b) == 0
	mut len := u32(7)
	for s in 0 .. 4 {
		assert C.bulk_loan(b, nbuf) == s
		C.bulk_publish(b, nbuf, u32(s), bufsz)
		assert C.bulk_take(b, nbuf, bufsz, &len) == s
		C.bulk_release(b, nbuf, u32(s))
	}

	// the free ring, which the consumer writes and the producer fills buffers by
	unsafe {
		r[r_free] = nbuf // the first number that is none
		r[r_free + 1] = 0xFFFF_FFFF // -1 as an int: not "the pool is empty"
	}
	i := C.bulk_loan(b, nbuf)
	assert i == 2 && C.bulk_rejected(b) == 2 && C.bulk_overflows(b) == 0
	j := C.bulk_loan(b, nbuf)
	assert j == 3
	assert C.bulk_loan(b, nbuf) == -1 && C.bulk_overflows(b) == 1

	// the ready ring and the lengths, which the producer writes and the consumer reads by
	for s in 0 .. 4 {
		C.bulk_publish(b, nbuf, u32(s), bufsz - u32(s))
	}
	unsafe {
		t[t_ready] = 0x4000_0000
		t[t_len + 1] = bufsz + 1
		t[t_len + 2] = 0xFFFF_FFFF
	}
	k := C.bulk_take(b, nbuf, bufsz, &len)
	assert k == 3 && len == bufsz - 3 && C.bulk_rejected(b) == 5
	len = 7
	assert C.bulk_take(b, nbuf, bufsz, &len) == -1 && len == 7
	// a buffer whose length was wrong went back to the pool; one with no number cannot
	assert C.bulk_free(b, nbuf) == 2
	assert C.bulk_loan(b, nbuf) == 1 && C.bulk_loan(b, nbuf) == 2
}

fn test_the_pool_is_the_size_this_side_was_built_for() {
	b := region()
	mut t := unsafe { &u32(b.tx) }
	C.bulk_init(b, nbuf, bufsz)
	for v in [u32(0), 1, 5, 0xFFFF_FFFF] {
		unsafe {
			t[t_nbuf] = v
			t[t_bufsz] = v
		}
		assert C.bulk_valid(b, nbuf, bufsz) == 0
		idx := C.bulk_loan(b, nbuf) // one attached already goes on, by its own numbers
		assert inside(b, idx)
		C.bulk_publish(b, nbuf, u32(idx), bufsz)
		mut len := u32(0)
		assert C.bulk_take(b, nbuf, bufsz, &len) == idx
		C.bulk_release(b, nbuf, u32(idx))
	}
}

fn test_cursors_that_are_no_state_of_a_ring_leave_it_empty() {
	b := region()
	mut t := unsafe { &u32(b.tx) }
	mut r := unsafe { &u32(b.rx) }
	mut len := u32(0)
	for far in [nbuf + 1, 2 * nbuf, 0x8000_0000, 0xFFFF_FFFF] {
		C.bulk_init(b, nbuf, bufsz)
		for s in 0 .. int(nbuf) {
			assert C.bulk_loan(b, nbuf) == s
		}
		assert C.bulk_ready(b, nbuf) == 0 // the consumer has met the pool
		unsafe {
			t[t_r_head] = far
			r[r_f_head] = far
		}
		assert C.bulk_ready(b, nbuf) == 0 && C.bulk_take(b, nbuf, bufsz, &len) == -1
		assert C.bulk_free(b, nbuf) == 0 && C.bulk_loan(b, nbuf) == -1
		// this side's own, written over by something else: no better
		unsafe {
			t[t_r_head] = 1
			r[r_r_tail] = far | (2 * nbuf)
			r[r_f_head] = 1
			t[t_f_tail] = far | (2 * nbuf)
		}
		assert C.bulk_ready(b, nbuf) == 0 && C.bulk_take(b, nbuf, bufsz, &len) == -1
		assert C.bulk_free(b, nbuf) == 0 && C.bulk_loan(b, nbuf) == -1
	}
}

// any word of the pool's bookkeeping, any value: no buffer given out is outside, and neither side
// writes past the pool
fn test_a_pool_written_over_at_random_stays_in_its_memory() {
	b := region()
	mut t := unsafe { &u32(b.tx) }
	mut r := unsafe { &u32(b.rx) }
	assert C.BULK_TX_BYTES(nbuf, bufsz) == u32(4 * t_words) && C.BULK_RX_BYTES(nbuf) == u32(4 * r_words)
	guard := u32(0xA5A5_5A5A)
	mut seed := u32(1)
	mut held := -1
	mut taken := -1
	C.bulk_init(b, nbuf, bufsz)
	unsafe {
		r[r_words] = guard
	}
	mut out := 0
	for _ in 0 .. 200_000 {
		seed = seed * 1664525 + 1013904223
		n := seed >> 8
		if n % 5 == 0 {
			at := int((n >> 4) % u32(t_len + int(nbuf) + r_free + int(nbuf)))
			// near the right value as often as far from it
			v := if (n >> 9) & 1 == 0 { (n >> 10) % 8 } else { seed }
			unsafe {
				if at < t_len + int(nbuf) {
					t[at] = v
				} else {
					r[at - t_len - int(nbuf)] = v
				}
			}
			continue
		}
		if held < 0 {
			held = C.bulk_loan(b, nbuf)
			assert held < 0 || inside(b, held)
		} else {
			fill(b, u32(held), seed)
			C.bulk_publish(b, nbuf, u32(held), bufsz)
			held = -1
		}
		if taken < 0 {
			mut len := u32(0)
			taken = C.bulk_take(b, nbuf, bufsz, &len)
			assert taken < 0 || (inside(b, taken) && len <= bufsz)
			out += int(taken >= 0)
		} else {
			C.bulk_release(b, nbuf, u32(taken))
			taken = -1
		}
		if n % 97 == 0 {
			C.bulk_init(b, nbuf, bufsz) // a restart of the producing core
		}
		assert unsafe { r[r_words] } == guard
	}
	assert out > 1000, 'buffers did get through: ${out}'
}

// each part is one side's (REQ-BULK-005): the other side works with it closed for writing. The two
// halves of this process see the same two pages, and each has one of them read-only, as the fence of
// a core has it (docs/memory-protection.md); a store into the other's part ends the process.
fn test_neither_side_writes_the_others_part() {
	page := uint(4096)
	mem := C.mmap(unsafe { nil }, 2 * page, 0x3, 0x21, -1, 0)
	assert mem != unsafe { voidptr(-1) }
	rx := unsafe { voidptr(uint(mem) + page) }
	b := C.bulk_parts(mem, rx)
	rounds := 1000
	pid := C.fork()
	if pid == 0 {
		// the consumer: the producer's page is closed to it
		if C.mprotect(mem, page, 0x1) != 0 {
			C._exit(2)
		}
		mut want := u32(1)
		mut len := u32(0)
		for want <= u32(rounds) {
			if C.bulk_valid(b, nbuf, bufsz) == 0 || C.bulk_ready(b, nbuf) == 0 {
				continue
			}
			i := C.bulk_take(b, nbuf, bufsz, &len)
			if i < 0 || check(b, u32(i), len) != want {
				C._exit(3)
			}
			C.bulk_release(b, nbuf, u32(i))
			want++
		}
		C._exit(if C.bulk_rejected(b) == 0 { 0 } else { 4 })
	}
	assert pid > 0
	assert C.mprotect(rx, page, 0x1) == 0
	C.bulk_init(b, nbuf, bufsz)
	mut status := 0
	for seq := u32(1); seq <= u32(rounds); {
		i := C.bulk_loan(b, nbuf)
		if i < 0 {
			// a consumer that was ended takes no more: this must not wait for it
			assert C.waitpid(pid, &status, 1) == 0, 'the consumer ended early: ${status}'
			continue
		}
		fill(b, u32(i), seq)
		C.bulk_publish(b, nbuf, u32(i), bufsz)
		seq++
	}
	assert C.waitpid(pid, &status, 0) == pid && status == 0, 'the consumer: ${status}'
	assert C.bulk_free(b, nbuf) == nbuf
	C.munmap(mem, 2 * page)
}

// either core may restart alone (docs/xcore.md): the producer's sets the pool up anew, whatever the
// consumer still had of it, and the consumer's goes on where it was
fn test_a_side_that_restarts_alone() {
	b := region()
	mut len := u32(0)
	C.bulk_retract(b)
	C.bulk_init(b, nbuf, bufsz)
	mut seq := u32(1)
	for round in 0 .. 50 {
		// some through, one held, some waiting
		for _ in 0 .. 1 + round % 7 {
			i := C.bulk_loan(b, nbuf)
			assert i >= 0
			fill(b, u32(i), seq)
			C.bulk_publish(b, nbuf, u32(i), bufsz)
			k := C.bulk_take(b, nbuf, bufsz, &len)
			assert k == i && check(b, u32(k), len) == seq
			C.bulk_release(b, nbuf, u32(k))
			seq++
		}
		for _ in 0 .. 3 {
			i := C.bulk_loan(b, nbuf)
			C.bulk_publish(b, nbuf, u32(i), 1)
		}
		held := C.bulk_take(b, nbuf, bufsz, &len)
		assert held >= 0 && C.bulk_ready(b, nbuf) == 2

		C.bulk_init(b, nbuf, bufsz)
		assert C.bulk_ready(b, nbuf) == 0 && C.bulk_take(b, nbuf, bufsz, &len) == -1
		C.bulk_release(b, nbuf, u32(held)) // of the earlier pool: this one has them all
		assert C.bulk_free(b, nbuf) == nbuf
	}
	// retracted by the core that starts first: nothing to take from, until the producer is back
	i := C.bulk_loan(b, nbuf)
	C.bulk_publish(b, nbuf, u32(i), 1)
	C.bulk_retract(b)
	assert C.bulk_valid(b, nbuf, bufsz) == 0 && C.bulk_ready(b, nbuf) == 0
	assert C.bulk_take(b, nbuf, bufsz, &len) == -1
	C.bulk_init(b, nbuf, bufsz)
	assert C.bulk_valid(b, nbuf, bufsz) == 1 && C.bulk_ready(b, nbuf) == 0
	// the core that starts first is the consumer, which cannot retract the other's part: it takes nothing
	// of the pool that stands, and all of the next one, whatever its memory held before
	for before in [u32(0), 3, 0xFFFF_FFFF] {
		n := C.bulk_loan(b, nbuf)
		C.bulk_publish(b, nbuf, u32(n), 1)
		assert C.bulk_ready(b, nbuf) == 1
		C.bulk_forget(b)
		assert C.bulk_valid(b, nbuf, bufsz) == 0 && C.bulk_ready(b, nbuf) == 0
		assert C.bulk_take(b, nbuf, bufsz, &len) == -1
		unsafe {
			mut epoch := &u32(b.tx)
			epoch[0] = before
		}
		C.bulk_forget(b)
		for _ in 0 .. 2 {
			C.bulk_init(b, nbuf, bufsz)
			assert C.bulk_valid(b, nbuf, bufsz) == 1
			k := C.bulk_loan(b, nbuf)
			fill(b, u32(k), seq)
			C.bulk_publish(b, nbuf, u32(k), bufsz)
			assert C.bulk_take(b, nbuf, bufsz, &len) == k && check(b, u32(k), len) == seq
			C.bulk_release(b, nbuf, u32(k))
			seq++
		}
	}
	// a consumer's memory that names, by chance, the very epoch the producer would set up next
	unsafe {
		mut r := &u32(b.rx)
		r[4] = *(&u32(b.tx)) + 2
	}
	C.bulk_init(b, nbuf, bufsz)
	assert C.bulk_valid(b, nbuf, bufsz) == 1
}

const t_payloads = u32(50_000)

fn producer(b C.bulk_t) {
	mut seq := u32(1)
	for seq <= t_payloads {
		idx := C.bulk_loan(b, nbuf)
		if idx < 0 {
			continue // pool full: the consumer is behind — spin (test wants exactly N through)
		}
		fill(b, u32(idx), seq)
		C.bulk_publish(b, nbuf, u32(idx), bufsz)
		seq++
	}
}

fn test_cross_thread_every_payload_complete_and_ordered() {
	b := region()
	C.bulk_init(b, nbuf, bufsz)
	t := spawn producer(b)

	mut got := u32(0)
	mut last := u32(0)
	for got < t_payloads {
		mut len := u32(0)
		idx := C.bulk_take(b, nbuf, bufsz, &len)
		if idx < 0 {
			continue
		}
		base := check(b, u32(idx), len)
		assert base > last, 'order went backwards: ${base} after ${last}'
		last = base
		got++
		C.bulk_release(b, nbuf, u32(idx))
	}
	t.wait()
	// every payload arrived exactly once, in order, and the pool is whole again
	assert last == t_payloads
	assert C.bulk_released(b) == t_payloads // a count, however often the rings went round
	mut len := u32(0)
	assert C.bulk_take(b, nbuf, bufsz, &len) == -1
	for _ in 0 .. int(nbuf) {
		assert C.bulk_loan(b, nbuf) >= 0
	}
}

const mp_payloads = u32(20_000)

fn test_cross_process_fork_mmap() {
	// the AMP shape: MAP_SHARED region created BEFORE fork — afterwards the two sides
	// share nothing else (REQ-BULK-001 across real address spaces)
	mem := C.mmap(unsafe { nil }, region_bytes, 0x1 | 0x2, 0x01 | 0x20, -1, 0)
	// PROT_READ|PROT_WRITE = 0x3, MAP_SHARED|MAP_ANONYMOUS = 0x21 (linux)
	assert mem != unsafe { voidptr(-1) }
	region := C.bulk_in(mem, nbuf, bufsz)
	C.bulk_init(region, nbuf, bufsz)

	pid := C.fork()
	if pid == 0 {
		// child: the producer core
		mut seq := u32(1)
		for seq <= mp_payloads {
			idx := C.bulk_loan(region, nbuf)
			if idx < 0 {
				continue
			}
			fill(region, u32(idx), seq)
			C.bulk_publish(region, nbuf, u32(idx), bufsz)
			seq++
		}
		C._exit(0)
	}
	assert pid > 0

	mut got := u32(0)
	mut last := u32(0)
	for got < mp_payloads {
		mut len := u32(0)
		idx := C.bulk_take(region, nbuf, bufsz, &len)
		if idx < 0 {
			continue
		}
		base := check(region, u32(idx), len)
		assert base > last, 'cross-process order went backwards: ${base} after ${last}'
		last = base
		got++
		C.bulk_release(region, nbuf, u32(idx))
	}
	assert last == mp_payloads

	mut status := 0
	C.waitpid(pid, &status, 0)
	C.munmap(mem, region_bytes)
}
