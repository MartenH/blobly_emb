module bulk

// What a service holds of a pool (handles.v): the same calls and answers as the end behind it, and whose
// call the platform answers. A board refuses any other by recording a crash and restarting
// (scripts/app_threads/check.py); the PC panics, so here it is `may` that is asked.
// @verifies REQ-SVC-007 REQ-MPU-015

__global (
	g_hmem  [2080]u8 // BULK_BYTES(3, 256) = 32 + 32 + 768 + 64, and room to align it
	g_hmem2 [2080]u8
	g_htx   TxEnd
	g_hrx   RxEnd
	g_htx2  TxEnd
	g_hrx2  RxEnd
)

fn hpool(p &u8) C.bulk_t {
	return in_mem(voidptr((uint(voidptr(p)) + 31) & ~uint(31)), 3, 256)
}

fn want(end int, op Op) u32 {
	return u32(end) << 8 | u32(op)
}

fn others_may(what []u32) []bool {
	mut out := []bool{}
	for w in what {
		out << may(w)
	}
	return out
}

fn test_a_handle_answers_as_its_end_does() {
	mut w := [256]u8{init: u8(index)}
	mut r := [256]u8{}
	// never opened: nothing to hold, and nobody to ask
	mut tx := Tx{}
	mut rx := Rx{}
	assert !tx.loan() && !tx.write(0, &w[0], 1) && !tx.publish(0) && tx.size() == 0
	assert tx.refused() == 0 && tx.rejected() == 0 && rx.rejected() == 0
	assert !rx.take() && !rx.read(0, &r[0], 1) && !rx.release() && rx.len() == 0

	p := hpool(&g_hmem[0])
	init(p, 3, 256)
	g_htx.attach(p, 3, 256, unsafe { nil }, 0)
	g_htx.limit(200)
	g_hrx.attach(p, 3, 256, unsafe { nil }, 0)
	tx = g_htx.open(0)
	rx = g_hrx.open(1)
	assert tx.size() == 200
	assert !tx.write(0, &w[0], 1) && !tx.publish(1), 'nothing loaned'
	assert tx.loan() && !tx.write(0, &w[0], 201) && !tx.publish(201)
	assert tx.write(50, &w[50], 150) && tx.write(0, &w[0], 50) && tx.publish(200)
	assert tx.loan() && tx.publish(0) && tx.loan() && tx.publish(1)
	assert !tx.loan() && tx.refused() == 1

	assert rx.take() && rx.len() == 200
	assert !rx.read(0, &r[0], 201) && rx.read(20, &r[0], 180) && r[0] == 20 && r[179] == 199
	assert rx.take() && rx.len() == 200, 'the one it has'
	assert rx.release() && rx.len() == 0 && !rx.read(0, &r[0], 1) && !rx.release()
	assert rx.take() && rx.len() == 0, 'a block of no bytes is one all the same'
	assert rx.release() && rx.take() && rx.len() == 1 && rx.release() && !rx.take()

	// a buffer's number written over in the pool: both ends say so
	assert tx.loan() && tx.publish(2)
	unsafe {
		(&u32(p.tx))[8] = 9 // the ready ring, after the 8 words of the producer's cursors
	}
	assert !rx.take() && rx.rejected() == 1 && tx.rejected() == 1
}

fn test_only_the_service_an_end_was_opened_for_may_ask() {
	p := hpool(&g_hmem[0])
	g_htx.attach(p, 3, 256, unsafe { nil }, 0)
	g_hrx.attach(p, 3, 256, unsafe { nil }, 0)
	g_htx.open(0)
	g_hrx.open(1)
	producers := [Op.loan, .write, .publish, .refused, .tx_rejected]
	consumers := [Op.take, .read, .release, .rx_rejected]
	mut mine := []u32{}
	for op in producers {
		assert may(want(1, op)), '${op}'
		assert !may(want(2, op)), '${op} asked of the end that empties'
		mine << want(1, op)
	}
	for op in consumers {
		assert may(want(2, op)), '${op}'
		assert !may(want(1, op)), '${op} asked of the end that fills'
		mine << want(2, op)
	}
	t := spawn others_may(mine)
	theirs := t.wait()
	assert theirs.len == 9 && theirs.all(!it), "another thread's ends"
	for end in [0, 3, 32, 33, 0xFF_FFFF] {
		assert !may(want(end, .loan)) && !may(want(end, .take)), 'end ${end}: there is none'
	}
	for op in [u32(9), 0x7F, 0xFF] {
		assert !may(1 << 8 | op) && !may(2 << 8 | op), 'call ${op}: there is none'
	}
}

fn fill(blocks u32) {
	g_htx2.attach(hpool(&g_hmem2[0]), 3, 256, unsafe { nil }, 0)
	mut tx := g_htx2.open(2)
	mut a := [64]u32{}
	for s := u32(1); s <= blocks; {
		if !tx.loan() {
			continue
		}
		for i in 0 .. a.len {
			a[i] = s + u32(i)
		}
		assert tx.write(0, unsafe { &u8(&a[0]) }, 256) && tx.publish(256)
		s++
	}
}

fn test_blocks_between_two_services() {
	p := hpool(&g_hmem2[0])
	init(p, 3, 256)
	t := spawn fill(20_000)
	g_hrx2.attach(p, 3, 256, unsafe { nil }, 0)
	mut rx := g_hrx2.open(3)
	mut a := [64]u32{}
	for n := u32(1); n <= 20_000; {
		if !rx.take() {
			continue
		}
		assert rx.len() == 256 && rx.read(0, unsafe { &u8(&a[0]) }, 256) && rx.release()
		for i in 0 .. a.len {
			assert a[i] == n + u32(i), 'block ${n}, word ${i}'
		}
		n++
	}
	t.wait()
}
