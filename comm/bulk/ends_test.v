module bulk

// The two ends of a pool (ends.v): what each refuses, when a service is run again, and blocks between
// two threads.
// @verifies REQ-SVC-006 REQ-SVC-007 REQ-BULK-004

__global (
	g_mem   [2080]u8 // BULK_BYTES(3, 256) = 32 + 32 + 768 + 64, and room to align it
	g_mem2  [2080]u8
	g_woken [2]int
)

fn pool_at(p &u8, nbuf u32) C.bulk_t {
	return in_mem(voidptr((uint(voidptr(p)) + 31) & ~uint(31)), nbuf, 256)
}

fn note(id int) {
	g_woken[id]++
}

fn test_an_end_refuses_what_its_buffer_does_not_hold() {
	p := pool_at(&g_mem[0], 3)
	mut tx := TxEnd{}
	mut rx := RxEnd{}
	mut w := [256]u8{}
	mut r := [256]u8{}
	for i in 0 .. 256 {
		w[i] = u8(i)
	}
	// unbound: nothing to hold, and nothing to crash on
	assert !tx.loan() && !tx.publish(0) && !tx.pending() && tx.refused() == 0
	assert !rx.take() && !rx.release() && !rx.pending() && rx.len() == 0
	// a consumer bound before its producer has set the pool up waits for it
	rx.attach(p, 3, 256, note, 0)
	rx.begin()
	assert !rx.take() && !rx.pending()
	init(p, 3, 256)
	tx.attach(p, 3, 256, note, 1)
	g_woken = [2]int{}

	assert !tx.write(0, &w[0], 1), 'nothing loaned'
	assert tx.loan() && tx.loan() && free(p, 3) == 2, 'a second loan is the same buffer'
	assert tx.size() == 256
	assert !tx.write(1, &w[0], 256)
	assert !tx.write(0xFFFF_FFFF, &w[0], 2), 'the sum wraps'
	assert !tx.publish(257)
	assert tx.write(0, &w[0], 256) && g_woken[1] == 0
	assert tx.publish(200) && g_woken[1] == 1
	assert !tx.publish(200) && !tx.write(0, &w[0], 1), "the buffer is the consumer's now"
	assert g_woken[1] == 1

	assert rx.take() && rx.len() == 200
	assert !rx.read(0, &r[0], 201) && !rx.read(0xFFFF_FFFF, &r[0], 2)
	assert rx.read(100, &r[0], 100) && r[0] == 100 && r[99] == 199
	// two more fill the pool while that one is held
	for _ in 0 .. 2 {
		assert tx.loan() && tx.publish(1)
	}
	assert !tx.loan() && tx.refused() == 1
	assert g_woken[0] == 0
	assert rx.release() && g_woken[0] == 1
	assert !rx.release() && !rx.read(0, &r[0], 1) && rx.len() == 0
	assert tx.loan()
	// held to less than a buffer, where what carries the blocks on takes less; never to more
	tx.limit(300)
	assert tx.size() == 256
	tx.limit(200)
	assert tx.size() == 200
	assert !tx.write(0, &w[0], 201) && !tx.write(200, &w[0], 1) && tx.write(100, &w[0], 100)
	assert !tx.publish(201) && tx.publish(200)
}

fn test_when_a_service_is_run_again() {
	p := pool_at(&g_mem[0], 2)
	init(p, 2, 256)
	mut tx := TxEnd{}
	mut rx := RxEnd{}
	tx.attach(p, 2, 256, unsafe { nil }, 0)
	rx.attach(p, 2, 256, unsafe { nil }, 0)

	tx.begin()
	rx.begin()
	assert !tx.pending() && !rx.pending(), 'nothing has moved'
	assert tx.loan() && tx.publish(1) && tx.loan() && tx.publish(2)
	assert !tx.pending(), 'it was never refused'
	assert rx.pending(), 'two came during its run'

	// refused: run again once a buffer is back, and not before
	tx.begin()
	assert !tx.loan() && !tx.pending()
	rx.begin()
	assert rx.take() && rx.release()
	assert tx.pending()
	assert rx.pending(), 'it took one and another waits'

	// one that leaves a buffer where it is does not spin on it, and a new one is news
	rx.begin()
	assert !rx.pending()
	tx.begin()
	assert !tx.pending()
	assert tx.loan() && tx.publish(3)
	assert rx.pending()
	// nor does one that holds a buffer from run to run while others wait
	rx.begin()
	assert rx.take() && rx.pending()
	rx.begin()
	assert rx.take() && !rx.pending()
	// until it gives that one back
	assert rx.release() && rx.pending()
}

const words = 64

fn produce(p C.bulk_t, n u32) {
	mut tx := TxEnd{}
	tx.attach(p, 3, 256, unsafe { nil }, 0)
	mut a := [words]u32{}
	for s := u32(1); s <= n; {
		if !tx.loan() {
			continue
		}
		for i in 0 .. words {
			a[i] = s + u32(i)
		}
		assert tx.write(0, unsafe { &u8(&a[0]) }, 256) && tx.publish(256)
		s++
	}
}

fn test_blocks_between_two_threads() {
	p := pool_at(&g_mem2[0], 3)
	init(p, 3, 256)
	t := spawn produce(p, 50_000)
	mut rx := RxEnd{}
	rx.attach(p, 3, 256, unsafe { nil }, 0)
	mut a := [words]u32{}
	for want := u32(1); want <= 50_000; {
		if !rx.take() {
			continue
		}
		assert rx.read(0, unsafe { &u8(&a[0]) }, 256) && rx.release()
		for i in 0 .. words {
			assert a[i] == want + u32(i), 'block ${want}, word ${i}'
		}
		want++
	}
	t.wait()
}

// a shared window keeps its bytes across a reset: a retracted pool is not used until it is set up again
fn test_a_retracted_pool_is_not_taken_from() {
	p := pool_at(&g_mem[0], 2)
	init(p, 2, 256)
	mut tx := TxEnd{}
	mut rx := RxEnd{}
	tx.attach(p, 2, 256, unsafe { nil }, 0)
	assert tx.loan() && tx.publish(1)
	retract(p)
	rx.attach(p, 2, 256, unsafe { nil }, 0)
	rx.begin()
	assert !rx.take() && !rx.pending()
	init(p, 2, 256)
	assert !rx.take(), 'the old block is gone'
}

// the same between two cores where the consumer's starts first, the pool's two parts in two memories: it
// cannot retract what the producer wrote, so it forgets it
fn test_a_pool_from_before_the_consumers_core_started_is_not_taken_from() {
	p := parts(voidptr(pool_at(&g_mem[0], 2).tx), voidptr(pool_at(&g_mem2[0], 2).tx))
	init(p, 2, 256)
	mut tx := TxEnd{}
	mut rx := RxEnd{}
	tx.attach(p, 2, 256, unsafe { nil }, 0)
	assert tx.loan() && tx.publish(1)
	forget(p)
	assert !valid(p, 2, 256)
	rx.attach(p, 2, 256, unsafe { nil }, 0)
	rx.begin()
	assert !rx.take() && !rx.pending()
	init(p, 2, 256)
	tx = TxEnd{}
	tx.attach(p, 2, 256, unsafe { nil }, 0)
	assert valid(p, 2, 256) && !rx.take()
	assert tx.loan() && tx.publish(2) && rx.take() && rx.len() == 2 && rx.release()
}

// the producer's core restarts while the consumer has a buffer: that one is not given to the new pool,
// which has every buffer already
fn test_a_buffer_of_an_earlier_pool_is_not_given_back() {
	p := pool_at(&g_mem[0], 2)
	init(p, 2, 256)
	mut tx := TxEnd{}
	mut rx := RxEnd{}
	tx.attach(p, 2, 256, unsafe { nil }, 0)
	rx.attach(p, 2, 256, unsafe { nil }, 0)
	assert tx.loan() && tx.publish(7) && rx.take()
	init(p, 2, 256)
	tx = TxEnd{}
	tx.attach(p, 2, 256, unsafe { nil }, 0)
	rx.begin()
	assert rx.len() == 7 && rx.release() && !rx.take()
	assert free(p, 2) == 2
	for n in u32(1) .. 20 {
		assert tx.loan() && tx.publish(n) && tx.loan() && tx.publish(100 + n) && !tx.loan()
		assert rx.take() && rx.len() == n && rx.release()
		assert rx.take() && rx.len() == 100 + n && rx.release() && !rx.take()
	}
}

// the other core has gone wrong and written over the pool: neither end leaves it
fn test_an_end_stays_inside_a_pool_that_was_written_over() {
	p := pool_at(&g_mem[0], 2)
	init(p, 2, 256)
	mut tx := TxEnd{}
	mut rx := RxEnd{}
	tx.attach(p, 2, 256, unsafe { nil }, 0)
	rx.attach(p, 2, 256, note, 0)
	// the producer's part: 8 words, the published buffers' numbers, their lengths, to the 32 B line
	mut w := unsafe { &u32(p.tx) }
	// the consumer's: 8 words, then the numbers of the buffers given back
	mut c := unsafe { &u32(p.rx) }
	first := unsafe { uint(p.tx) + 64 }
	end := first + 512

	assert tx.loan() && tx.publish(1) && tx.loan() && tx.publish(2)
	rx.begin()
	unsafe {
		w[8] = 0x00FF_FFFF // the oldest published buffer's number
	}
	assert rx.take() && rx.len() == 2, 'the next one'
	at := uint(voidptr(rx.buf))
	assert at >= first && at + 256 <= end
	assert rx.rejected() == 1 && tx.rejected() == 1
	assert rx.release()
	unsafe {
		c[8] = 2 // the number of the first buffer given back, one past the last
	}
	assert !tx.loan() && tx.rejected() == 2 && !tx.pending(), 'nothing to run again for'

	// a longer payload than a buffer holds
	init(p, 2, 256)
	assert tx.loan() && tx.publish(256)
	unsafe {
		w[10] = 257
		w[11] = 257
	}
	rx.begin()
	g_woken = [2]int{}
	assert !rx.take() && rx.len() == 0 && !rx.pending() && rx.rejected() == 1
	assert g_woken[0] == 1, 'the producer may wait for the buffer that went back'
	assert tx.loan() && tx.publish(0) && tx.loan(), 'its buffer went back to the pool'

	// another size of pool than this image was built for
	unsafe {
		w[2] = 512
	}
	assert !rx.take() && !rx.pending() && rx.rejected() == 0
}
