module bulk

// The two ends of a pool (ends.v): what each refuses, when a service is run again, and blocks between
// two threads.
// @verifies REQ-SVC-006 REQ-SVC-007

__global (
	g_mem   [2080]u8 // BULK_BYTES(3, 256) = 96 + 64 + 768, and room to align it
	g_mem2  [2080]u8
	g_woken [2]int
)

fn pool_at(p &u8) &C.bulk_t {
	return unsafe { &C.bulk_t(voidptr((uint(voidptr(p)) + 31) & ~uint(31))) }
}

fn note(id int) {
	g_woken[id]++
}

fn test_an_end_refuses_what_its_buffer_does_not_hold() {
	p := pool_at(&g_mem[0])
	mut tx := Tx{}
	mut rx := Rx{}
	mut w := [256]u8{}
	mut r := [256]u8{}
	for i in 0 .. 256 {
		w[i] = u8(i)
	}
	// unbound: nothing to hold, and nothing to crash on
	assert !tx.loan() && !tx.publish(0) && !tx.pending() && tx.refused() == 0
	assert !rx.take() && !rx.release() && !rx.pending() && rx.len() == 0
	// a consumer bound before its producer has set the pool up waits for it
	rx.attach(p, note, 0)
	rx.begin()
	assert !rx.take() && !rx.pending()
	init(p, 3, 256)
	tx.attach(p, 256, note, 1)
	g_woken = [2]int{}

	assert !tx.write(0, &w[0], 1), 'nothing loaned'
	assert tx.loan() && tx.loan() && free(p) == 2, 'a second loan is the same buffer'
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
}

fn test_when_a_service_is_run_again() {
	p := pool_at(&g_mem[0])
	init(p, 2, 256)
	mut tx := Tx{}
	mut rx := Rx{}
	tx.attach(p, 256, unsafe { nil }, 0)
	rx.attach(p, unsafe { nil }, 0)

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

fn produce(p &C.bulk_t, n u32) {
	mut tx := Tx{}
	tx.attach(p, 256, unsafe { nil }, 0)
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
	p := pool_at(&g_mem2[0])
	init(p, 3, 256)
	t := spawn produce(p, 50_000)
	mut rx := Rx{}
	rx.attach(p, unsafe { nil }, 0)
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
	p := pool_at(&g_mem[0])
	init(p, 2, 256)
	mut tx := Tx{}
	mut rx := Rx{}
	tx.attach(p, 256, unsafe { nil }, 0)
	assert tx.loan() && tx.publish(1)
	retract(p)
	rx.attach(p, unsafe { nil }, 0)
	rx.begin()
	assert !rx.take() && !rx.pending()
	init(p, 2, 256)
	assert !rx.take(), 'the old block is gone'
}
