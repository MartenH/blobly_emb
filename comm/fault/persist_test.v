module fault

import boot
import nvm
import comm.uds

// @verifies REQ-DIAG-016 REQ-DIAG-048 REQ-DIAG-049 REQ-DIAG-050 REQ-DIAG-051 REQ-DIAG-052 REQ-DIAG-062
// (the fault memory persisted in the NvM journal: what survives a reset and a power loss, the
//  operation cycle power interrupted, bounded writes, a durable 0x14, an update that reorders the
//  faults, and power cuts anywhere in a write, displacement included.)

const pf_sector = u32(1024) // 32 records a sector: compaction comes round often

// PFlash is RAM flash with a power cut: the program call numbered `cut_at` writes part of its
// record and the power is gone — every later program and erase fails until `revive`.
struct PFlash {
mut:
	mem      [2048]u8
	calls    u32
	cut_at   u32 // 0 = no cut armed
	cut_part u32
	dead     bool
	refuse   bool // every program fails, nothing written (a store that refuses)
}

fn pf_off(addr u32) u32 {
	return addr
}

fn pf_erase(ctx voidptr, addr u32, size u32) bool {
	mut f := unsafe { &PFlash(ctx) }
	if f.dead {
		return false
	}
	for i in 0 .. size {
		f.mem[pf_off(addr) + i] = 0xFF
	}
	return true
}

fn pf_program(ctx voidptr, addr u32, data &u8, len u32) bool {
	mut f := unsafe { &PFlash(ctx) }
	if f.dead || f.refuse {
		return false
	}
	f.calls++
	mut n := len
	if f.cut_at != 0 && f.calls == f.cut_at {
		n = f.cut_part % (len + 1)
		f.dead = true
	}
	for i in 0 .. n {
		f.mem[pf_off(addr) + i] = unsafe { data[i] }
	}
	return !f.dead
}

fn pf_read(ctx voidptr, addr u32, out &u8, len u32) bool {
	f := unsafe { &PFlash(ctx) }
	for i in 0 .. len {
		unsafe {
			out[i] = f.mem[pf_off(addr) + i]
		}
	}
	return true
}

fn pf_put(ctx voidptr, id u16, data &u8, len u16) bool {
	mut r := unsafe { &Rig(ctx) }
	// THE INVARIANT (persist.v), checked at every ATTEMPTED write, refused or not: no block the
	// last COMMITTED image claims is ever written or tombstoned ...
	if id != r.m.store.id {
		mut img := [max_image]u8{}
		n := int(r.j.get(r.m.store.id, &img[0], u16(max_image)))
		for o := 2; o + image_rec <= n; o += image_rec {
			assert id != r.claimed_block(img[0], img[o..o + image_rec]), 'block 0x${id.hex()} written (${len} B) while the committed image claims it'
		}
	} else {
		// ... and its other half: an image never claims a block that does not hold a snapshot
		for o := 2; o + image_rec <= int(len); o += image_rec {
			rec := unsafe { data.vbytes(int(len))[o..o + image_rec] }
			claimed := r.claimed_block(unsafe { data[0] }, rec)
			if claimed != 0 {
				mut b := [4]u8{}
				assert r.j.get(claimed, &b[0], 4) > 1, 'an image claims block 0x${claimed.hex()}, which holds no snapshot'
			}
		}
	}
	r.id_refused = r.refuse_id != 0 && id == r.refuse_id
	if r.id_refused {
		return false
	}
	if id == r.m.store.id {
		if !r.j.put(id, data, len) {
			return false
		}
		r.puts++
		r.image_puts++
		r.committed = map[u32][]u8{}
		for o := 2; o + image_rec <= int(len); o += image_rec {
			rec := unsafe { data.vbytes(int(len))[o..o + image_rec] }
			claimed := r.claimed_block(unsafe { data[0] }, rec)
			if claimed != 0 {
				mut b := [max_block]u8{}
				n := int(r.j.get(claimed, &b[0], u16(max_block)))
				r.committed[u32(rec[0]) << 16 | u32(rec[1]) << 8 | u32(rec[2])] = b[..n].clone()
			}
		}
		return true
	}
	r.puts++
	if id == r.m.store.id {
		r.image_puts++
	}
	if !r.j.put(id, data, len) {
		return false
	}
	if len == 1 {
		r.tomb_puts++
	} else {
		r.snap_puts++
	}
	return true
}

// pf_full: the journal's own answer for its last refused put (the generated nvm_store_full); a
// block refuse_id refuses is the flash refusing it, never the journal's space.
fn pf_full(ctx voidptr) bool {
	r := unsafe { &Rig(ctx) }
	return !r.id_refused && r.j.last_refusal.for_space()
}

fn pf_get(ctx voidptr, id u16, out &u8, cap u16) u16 {
	r := unsafe { &Rig(ctx) }
	return r.j.get(id, out, cap)
}

// claimed_block: the snapshot block an image record of format `v` claims (0 = none): the id it
// names, or in a v4 image its DTC's block A or B.
fn (r &Rig) claimed_block(v u8, rec []u8) u16 {
	if rec[3] & img_snapshot == 0 {
		return 0
	}
	if v == image_v4 {
		i := r.m.slot_of(u32(rec[0]) << 16 | u32(rec[1]) << 8 | u32(rec[2]))
		if i < 0 {
			return 0
		}
		return r.m.block_id(i, if rec[3] & img_v4_block_b != 0 { u8(2) } else { u8(1) })
	}
	return u16(rec[8]) << 8 | u16(rec[9])
}

// block_body: the 0x19 04 record body a snapshot block holds, read by the structure the BLOCK
// states (whichever schema wrote it): the DID count, then each DID's id and data.
fn block_body(blk []u8) []u8 {
	count := int(blk[8])
	mut out := [u8(count)]
	mut data := snap_fixed + count * snap_per_did
	for f in 0 .. count {
		o := snap_fixed + f * snap_per_did
		out << blk[o]
		out << blk[o + 1]
		size := int(blk[o + 2])
		out << blk[data..data + size]
		data += size
	}
	assert data == blk.len, 'a snapshot block of ${blk.len} B states ${data} B'
	return out
}

// Rig is one ECU: the flash outlives a reboot, the journal and the memory do not.
@[heap]
struct Rig {
mut:
	f          PFlash
	refuse_id  u16 // the store refuses writes to this block (0 = none)
	id_refused bool // the last put was refused by refuse_id (the flash, not the journal's space)
	j          nvm.Journal
	m          Memory
	srv        uds.Server
	d          [4]Debounce
	puts       int
	image_puts int
	snap_puts  int // snapshot blocks written (accepted)
	tomb_puts  int // tombstones written (accepted)
	cap        int
	aging      u8 // every fault's aging threshold
	committed  map[u32][]u8 // per DTC, the snapshot block the last COMMITTED image claims, as it was then
	swapped    bool // an update swapped the snapshot's DID sizes (F1A0 18 B, F190 4 B): same length
	// an update to another snapshot schema for the faults with one (empty = F1A0 4 B, F190 18 B)
	dids       []u16
	lens       []u8
	ids_base   u16 // the snapshot blocks' ids: A = base + k, B = base + 0x100 + k (0 = 0x1000)
	order      [4]int // which configured slot carries DTC k (an update may reorder)
	n          int
}

const rig_dtcs = [u32(0xC10000), 0xC10001, 0xC10002, 0xC10003]

fn new_rig(cap int) &Rig {
	mut r := &Rig{
		cap:   cap
		n:     4
		aging: 2
	}
	for k in 0 .. 4 {
		r.order[k] = k
	}
	for b in 0 .. r.f.mem.len {
		r.f.mem[b] = 0xFF
	}
	r.reboot()
	return r
}

// reboot: the journal mounted and its pending erase done (the boot quiet point of a node without
// NM), the memory configured, restored, and its power cycle begun — what the generated comm thread
// does at start. Slots 0..2 keep a snapshot (F1A0, 4 B + F190, 18 B: a chained block); slot 3 none.
fn (mut r Rig) reboot() {
	r.restart(true)
}

// restart: `power_cycle` begins the cycle at once ([fault_memory] cycle = "power"); without it the
// node waits for NM to wake it.
fn (mut r Rig) restart(power_cycle bool) {
	r.f.dead = false
	r.f.cut_at = 0
	r.j = nvm.Journal{}
	r.j.ops = boot.FlashOps{
		ctx:     &r.f
		erase:   pf_erase
		program: pf_program
		read:    pf_read
	}
	r.j.cfg = nvm.SectorCfg{
		a_addr: 0
		b_addr: pf_sector
		size:   pf_sector
	}
	assert r.j.mount()
	r.j.erase_pending()
	r.m = Memory{}
	for k in 0 .. r.n {
		i := r.order[k]
		mut s := &r.m.slots[i]
		s.dtc = rig_dtcs[k]
		s.confirm = 1
		s.aging = r.aging
		s.priority = u8(100 + k)
		if k < 3 {
			s.freeze[0] = 0xF1A0
			s.freeze_len[0] = if r.swapped { u8(18) } else { 4 }
			s.freeze[1] = 0xF190
			s.freeze_len[1] = if r.swapped { u8(4) } else { 18 }
			s.nfreeze = 2
			if r.dids.len > 0 {
				for f, d in r.dids {
					s.freeze[f] = d
					s.freeze_len[f] = r.lens[f]
				}
				s.nfreeze = r.dids.len
			}
			base := if r.ids_base == 0 { u16(0x1000) } else { r.ids_base }
			s.snap_id = base + u16(k)
			s.snap_id_b = base + 0x100 + u16(k)
		}
	}
	r.m.n = r.n
	r.m.cap = r.cap
	r.m.init()
	r.m.store = Store{
		ctx:      r
		put:      pf_put
		get:      pf_get
		full:     pf_full
		id:       0x0F00
		retry_us: 1000
	}
	r.m.restore()
	if power_cycle {
		r.m.cycle_start() // cycle = "power"
	}
	r.srv = uds.Server{}
	r.srv.init(256)
	r.srv.faults = r.m.uds_ops()
	r.srv.dids[0] = uds.Did{
		id: 0xF1A0
	}
	r.srv.dids[1] = uds.Did{
		id:  0xF190
		len: 18
	}
	r.srv.ndid = 2
	// where the swapped schema looks for its second DID id, the old record holds 0xF190: reading
	// the record's content alone would take the old bytes for the new schema
	r.srv.dids[1].data[12] = 0xF1
	r.srv.dids[1].data[13] = 0x90
	for k in 0 .. 4 {
		r.d[k] = Debounce{
			fail_thr: 1
			pass_thr: 1
			jump:     true
		}
	}
}

// pass: one owner pass with result `res` for DTC k (none for -1) — apply, step, consume, capture,
// persist — at time `now`; the speed DID reads `speed`.
fn (mut r Rig) pass(k int, res TestResult, speed u32, now u64) bool {
	r.srv.dids[0].len = 4
	r.srv.dids[0].data[3] = u8(speed)
	r.srv.dids[0].data[2] = u8(speed >> 8)
	if k >= 0 {
		i := r.order[k]
		r.d[k].apply(r.m.control_gen(i), r.m.control_held(i))
		r.d[k].step(res, now, true)
		r.m.consume(i, r.d[k].rep)
	}
	if r.m.capture_due() {
		r.m.capture(&r.srv)
	}
	return r.m.persist(now, false)
}

fn (mut r Rig) req(q []u8) []u8 {
	mut resp := [256]u8{}
	n := r.srv.handle(&q[0], q.len, &resp[0])
	mut out := []u8{}
	for i in 0 .. n {
		out << resp[i]
	}
	return out
}

fn (r &Rig) slot(k int) Slot {
	return r.m.slots[r.order[k]]
}

// A confirmed DTC survives a reset with what ISO 14229-1 keeps across power-up: pending,
// confirmed, testFailedSinceLastClear, its counters and its snapshot; testFailed and the cycle
// bits restart. Nothing was flushed: the immediate writes alone carry it (a power cut).
fn test_a_confirmed_dtc_and_its_snapshot_survive_a_power_cut() {
	mut r := new_rig(2)
	r.pass(1, .passed, 0, 1)
	r.pass(1, .failed, 77, 2)
	snap := r.req([u8(0x19), 0x04, 0xC1, 0x00, 0x01, 0x01])
	assert snap[5] == 0x2F
	r.reboot()
	s := r.slot(1)
	assert s.status == pending | confirmed | failed_since_clear | not_completed_this_cycle, 'status 0x${s.status.hex()}'
	assert s.occurrence == 1 && s.failed_cycles == 1
	after := r.req([u8(0x19), 0x04, 0xC1, 0x00, 0x01, 0x01])
	assert after[6..] == snap[6..], 'the snapshot changed across the reset'
	assert after[5] == 0x6C
	assert r.req([u8(0x19), 0x03]) == [u8(0x59), 0x03, 0xC1, 0x00, 0x01, 0x01]
	assert r.req([u8(0x19), 0x06, 0xC1, 0x00, 0x01, 0xFF]) == [u8(0x59), 0x06, 0xC1, 0x00, 0x01,
		0x6C, 0x01, 0x00, 0x01, 0x02, 0x00, 0x03, 0x01]
	// a DTC never tested keeps testNotCompletedSinceLastClear; one tested and passed does not
	assert r.slot(0).status == status_cleared
	r.pass(0, .passed, 0, 3)
	r.reboot()
	assert r.slot(0).status == not_completed_this_cycle
}

// The cycle power interrupted is ended at restore with what it collected: a DTC tested and not
// failed in it is no longer pending, and a confirmed one ages — across power cycles exactly as
// across an orderly cycle end.
fn test_the_interrupted_cycle_ends_at_restore() {
	mut r := new_rig(2)
	r.pass(0, .failed, 1, 1)
	r.reboot() // cycle 1 ended: it failed, so it stays pending
	assert r.slot(0).status & (pending | confirmed) == pending | confirmed
	r.pass(0, .passed, 1, 2)
	r.reboot() // cycle 2 passed: no longer pending, aging 1 of 2
	assert r.slot(0).status & (pending | confirmed) == confirmed
	assert r.slot(0).aging_count == 1 && r.slot(0).entry != 0
	r.reboot() // cycle 3 never tested: nothing moves
	assert r.slot(0).aging_count == 1
	r.pass(0, .passed, 1, 3)
	r.restart(false) // cycle 4 passed: aged out — ended at RESTORE, before any wake begins the next
	assert !r.m.cycle_active
	r.m.cycle_start()
	assert r.slot(0).status & (pending | confirmed) == 0 && r.slot(0).entry == 0
	r.pass(-1, .not_tested, 0, 4)
	mut b := [4]u8{}
	assert r.j.get(0x1000, &b[0], 4) == 1, 'the freed snapshot block was not tombstoned'
	assert r.slot(0).status & failed_since_clear != 0
}

// Writes are bounded by status changes, never per debounce step: a thousand passing dispatches
// write the image once (the first completed test), and an intermittent fault writes it once more
// (the first failure, with its snapshot) however often it occurs — its later occurrences are
// deferred to the next image write or flush.
fn test_writes_are_bounded_by_status_changes() {
	mut r := new_rig(2)
	r.puts = 0
	r.image_puts = 0
	for t in 0 .. 1000 {
		r.pass(2, .passed, 0, u64(10 + t))
	}
	assert r.image_puts == 1 && r.puts == 1, '${r.puts} writes for a steadily passing test'
	for t in 0 .. 1000 {
		r.pass(2, if t % 3 == 0 { TestResult.failed } else { .passed }, u32(t), u64(2000 + t))
	}
	assert r.slot(2).occurrence == 334
	assert r.image_puts == 2 && r.puts == 3, '${r.puts} writes (${r.image_puts} images) for an intermittent fault'
	// a power cut now loses the deferred occurrences, never more and never doubled
	r.reboot()
	assert r.slot(2).occurrence == 1
}

// A flush (a sleep edge, an ECUReset) makes the deferred counters durable.
fn test_a_flush_makes_deferred_occurrences_durable() {
	mut r := new_rig(2)
	for t in 0 .. 30 {
		r.pass(2, if t % 2 == 0 { TestResult.failed } else { .passed }, 1, u64(t + 1))
	}
	assert r.slot(2).occurrence == 15
	assert !r.m.persist(100, false), 'deferred counters reported as durable'
	assert r.m.persist(100, true)
	r.reboot()
	assert r.slot(2).occurrence == 15
}

// 0x14 is durable before it is acknowledged: a store that refuses the cleared image gets 0x72 and
// changes nothing, live or stored; the next clear that the store takes clears.
fn test_a_refused_clear_answers_0x72_and_changes_nothing() {
	mut r := new_rig(2)
	r.pass(0, .failed, 5, 1)
	before := r.slot(0)
	r.f.refuse = true
	assert r.req([u8(0x14), 0xFF, 0xFF, 0xFF]) == [u8(0x7F), 0x14, 0x72]
	assert r.slot(0).status == before.status && r.slot(0).entry != 0 && r.m.control_gen(0) == before.gen
	r.f.refuse = false
	r.reboot()
	assert r.slot(0).status & confirmed != 0, 'a refused clear reached the store'
	assert r.req([u8(0x14), 0xC1, 0x00, 0x00]) == [u8(0x54)]
	assert r.slot(0).status == status_cleared
	r.reboot()
	assert r.slot(0).status == status_cleared, 'an acknowledged clear was not durable'
	r.pass(-1, .not_tested, 0, 2)
	mut b := [4]u8{}
	assert r.j.get(0x1000, &b[0], 4) == 1, 'the cleared snapshot block was not tombstoned'
}

// A journal filled in one power cycle (no erase point between the commits, as a long test loop
// does) refuses until its next erase point compacts it. The 0x14 that meets it answers 0x22
// conditionsNotCorrect — the flash did not fail, a reset recovers — and changes nothing; once the
// erase point has run, the same clear is stored.
fn test_a_clear_refused_by_a_full_journal_answers_0x22_and_changes_nothing() {
	mut r := new_rig(2)
	img := nvm.records_for(u16(2 + r.n * image_rec)) // the records one status image takes
	mut now := u64(1)
	mut refused := false
	mut stepped := false
	for _ in 0 .. 400 {
		now += 10_000 // past retry_us: no pass is held back by an earlier refusal
		if r.slot(3).status & confirmed == 0 {
			r.pass(3, .failed, 5, now) // DTC 3 keeps no snapshot: one image per write
			assert !r.m.refused, 'a pass met the full journal before a clear did'
			continue
		}
		if !stepped && r.j.pending_erase >= 0 && r.j.free_records() >= img
			&& r.j.free_records() < 2 * img {
			// the clear would take the journal's last image and the next pass meet it full: one
			// write of DTC 1 (its first completed test) takes it instead, so the clear meets it
			r.pass(1, .passed, 0, now)
			assert !r.m.refused
			stepped = true
			continue
		}
		before := r.slot(3)
		gen := r.m.control_gen(r.order[3])
		resp := r.req([u8(0x14), 0xC1, 0x00, 0x03])
		if resp == [u8(0x54)] {
			continue
		}
		assert resp == [u8(0x7F), 0x14, 0x22], 'a full journal answered ${resp}'
		assert r.j.last_refusal == .full_until_erase
		assert !r.f.dead && !r.f.refuse // nothing failed: the journal is full
		after := r.slot(3)
		assert after.status == before.status && after.occurrence == before.occurrence
			&& r.m.control_gen(r.order[3]) == gen, 'a refused clear changed the memory'
		refused = true
		break
	}
	assert refused, 'the journal never filled'
	assert r.j.erase_pending() // the erase point (the flush after an ECUReset's answer, a sleep edge, the boot)
	assert r.req([u8(0x14), 0xC1, 0x00, 0x03]) == [u8(0x54)]
	assert r.slot(3).status == status_cleared
	r.reboot()
	assert r.slot(3).status == status_cleared, 'the clear after the erase point was not durable'
}

// displaced_pending: cap 1, DTC 0's snapshot committed and DTC 1 displacing it with its own
// snapshot refused by the flash (block 0x1001) — so the durable image must keep claiming DTC 0's
// until DTC 1's is in, and a 0x14 of another DTC waits on that snapshot write first.
fn displaced_pending() &Rig {
	mut r := new_rig(1)
	r.m.slots[r.order[0]].priority = 50 // equals: either may displace the other
	r.m.slots[r.order[1]].priority = 50
	r.pass(0, .failed, 1, 1)
	r.m.cycle_end()
	r.m.cycle_start()
	r.pass(0, .passed, 1, 2)
	r.refuse_id = 0x1001
	r.pass(1, .failed, 2, 3)
	e := r.m.entries[r.slot(1).entry - 1]
	assert r.slot(0).entry == 0 && e.took_claim && !e.durable
	return r
}

// A 0x14 held back by a snapshot that must go in before the cleared image answers by why that
// snapshot was refused: 0x72 when the flash refused it, and 0x22 when the journal is full until its
// next erase point — which a reset recovers — and nothing changes either way.
fn test_a_clear_held_by_a_refused_snapshot_answers_by_its_refusal() {
	mut r := displaced_pending()
	before := r.slot(3).status
	assert r.req([u8(0x14), 0xC1, 0x00, 0x03]) == [u8(0x7F), 0x14, 0x72]
	assert r.slot(3).status == before && !r.m.entries[r.slot(1).entry - 1].durable

	r = displaced_pending()
	// the rest of the journal's users fill it in this power cycle, the snapshot still held back
	payload := [u8(1), 2, 3, 4]
	for _ in 0 .. 200 {
		if !r.j.put(0x2000, &payload[0], 4) {
			break
		}
	}
	assert r.j.last_refusal == .full_until_erase
	r.refuse_id = 0 // the snapshot now meets the journal
	img := stored_image(r)
	st1 := r.slot(1).status
	assert r.req([u8(0x14), 0xC1, 0x00, 0x03]) == [u8(0x7F), 0x14, 0x22]
	assert r.j.last_refusal == .full_until_erase
	assert r.slot(3).status == before && r.slot(1).status == st1
	assert !r.m.entries[r.slot(1).entry - 1].durable && stored_image(r) == img, 'a refused clear changed the store'
	assert r.j.erase_pending() // the erase point
	assert r.req([u8(0x14), 0xC1, 0x00, 0x03]) == [u8(0x54)]
	assert r.m.entries[r.slot(1).entry - 1].durable // the snapshot went in first
	r.reboot()
	assert r.slot(1).entry != 0 && r.slot(1).status & confirmed != 0
}

// A refused automatic write stays outstanding and is retried — no sooner than retry_us, so a
// store that keeps refusing is not hammered every pass.
fn test_a_refused_write_is_retried_after_the_pause() {
	mut r := new_rig(2)
	r.f.refuse = true
	r.pass(1, .failed, 1, 1000)
	calls := r.puts
	r.pass(-1, .not_tested, 0, 1500)
	assert r.puts == calls, 'retried inside the pause'
	r.f.refuse = false
	r.pass(-1, .not_tested, 0, 2000)
	assert r.puts > calls
	r.reboot()
	assert r.slot(1).status & confirmed != 0 && r.slot(1).entry != 0
}

// What a start's result was read from is let go only once the store holds it: a refused write leaves
// it, through the pause and the retries, and a start cut short before one succeeds finds it again.
// @verifies REQ-DIAG-129
fn test_a_refused_write_keeps_what_the_result_was_read_from() {
	mut r := new_rig(2)
	i := r.order[1]
	for start in 0 .. 2 {
		r.f.refuse = true
		mut t := StartTest{
			failed: true
		}
		t.step(mut r.m, i)
		r.pass(-1, .not_tested, 0, 1000)
		assert r.slot(1).status & confirmed != 0
		assert !t.take_done(r.m), 'the store refused it'
		r.pass(-1, .not_tested, 0, 1500)
		assert !t.take_done(r.m), 'nothing was written in the pause'
		if start == 0 {
			r.f.refuse = false
			r.reboot()
			assert r.slot(1).status & confirmed == 0, 'the store held it after all'
			continue
		}
		r.f.refuse = false
		r.pass(-1, .not_tested, 0, 2000)
		assert t.take_done(r.m)
		assert !t.take_done(r.m)
	}
	r.reboot()
	assert r.slot(1).status & confirmed != 0 && r.slot(1).entry != 0
}

// A firmware update that reorders, removes and adds faults restores each by its DTC NUMBER.
fn test_an_update_restores_each_dtc_by_number() {
	mut r := new_rig(2)
	r.pass(0, .failed, 1, 1)
	r.pass(3, .failed, 1, 2)
	r.m.persist(3, true)
	r.order = [3, 1, 0, 2]! // DTC k now lives in slot order[k]
	r.reboot()
	assert r.slot(0).status & confirmed != 0 && r.slot(0).entry != 0
	assert r.slot(3).status & confirmed != 0
	assert r.slot(1).status == status_cleared && r.slot(2).status == status_cleared
	assert r.req([u8(0x19), 0x03]) == [u8(0x59), 0x03, 0xC1, 0x00, 0x00, 0x01]
	r.n = 3 // DTC 3 removed: the others are unaffected
	r.order = [0, 1, 2, 3]!
	r.reboot()
	assert r.slot(0).status & confirmed != 0 && r.m.n == 3
}

// An update that lowers `cap` keeps the most important snapshots, the newest among equals.
fn test_a_lower_cap_keeps_the_most_important_snapshots() {
	mut r := new_rig(3)
	r.pass(2, .failed, 1, 1) // priority 102, oldest
	r.pass(1, .failed, 1, 2) // 101
	r.pass(0, .failed, 1, 3) // 100: the most important
	r.cap = 1
	r.reboot()
	assert r.slot(0).entry != 0 && r.slot(1).entry == 0 && r.slot(2).entry == 0
	r.pass(-1, .not_tested, 0, 4)
	mut b := [4]u8{}
	assert r.j.get(0x1001, &b[0], 4) == 1 && r.j.get(0x1002, &b[0], 4) == 1
}

// Power cuts anywhere: a random life of failures, passes, clears, cycle ends and displacements,
// with the power cut at a random flash program inside a write (snapshots, image, tombstones, a
// clear, a compaction). Each step runs first on a SHADOW of the ECU that keeps its power, which
// says what the step writes; then on the ECU, cut. After a cut the store holds EXACTLY the image it
// held before the step or the one the step was writing — never a mixture, so no occurrence is
// doubled or invented and no status bit comes from neither — and every snapshot the image claims
// is there and is exactly the one captured for it: a displacement cut half-way loses neither entry.
fn test_power_cuts_anywhere_leave_one_coherent_memory() {
	mut rng := u32(0x2545F491)
	mut cuts := 0
	mut displaced := 0
	mut mid_image := 0
	mut refusals := 0
	mut held := 0
	mut flips := 0
	for run in 0 .. 40 {
		mut r := new_rig(2)
		mut captured := map[string][]u8{} // dtc:stamp -> the record captured
		mut schema_of := map[string]bool{} // dtc:record -> captured under the swapped schema
		mut now := u64(1)
		for step in 0 .. 300 {
			rng ^= rng << 13
			rng ^= rng >> 17
			rng ^= rng << 5
			now += 7
			ctx := 'run ${run} step ${step}'
			op := rng % 100
			if (rng >> 20) % 61 == 0 {
				// a firmware update that changes the snapshot's schema but not its length: no
				// snapshot of the old schema comes back as one of the new
				r.swapped = !r.swapped
				r.reboot()
				for k in 0 .. r.m.cap {
					e := r.m.entries[k]
					if e.used {
						rec := '${r.m.slots[e.slot].dtc}:${e.data[..e.len].hex()}'
						assert schema_of[rec] == r.swapped, '${ctx}: a snapshot of the old schema was restored under the new one (${rec})'
					}
				}
				r.check_restored(ctx)
				flips++
				// the first pass after the update — completed, cut half-way (both schemas' blocks
				// left whole), or never reached before the next update (a rollback)
				pick := (rng >> 26) % 3
				match pick {
					0 {
						r.m.persist(now, true)
					}
					1 {
						r.f.cut_at = r.f.calls + 1 + (rng >> 8) % 3
						r.f.cut_part = (rng >> 16) % 33
						r.m.persist(now, true)
						r.f.cut_at = 0
						if r.f.dead {
							r.reboot()
							r.check_restored(ctx)
						}
					}
					else {}
				}
				continue
			}
			old := stored_image(r)
			mut sh := shadow(r)
			do_step(mut sh, op, rng, step, now)
			new := stored_image(sh)
			programs := sh.f.calls - r.f.calls // what the step programs, from the shadow
			// a step that displaces is the one a refusal of the NEW snapshot must not cost both sides of
			displacing := sh.m.displaced != r.m.displaced
			refusing := programs > 0 && (rng % 5 == 1 || (displacing && rng % 2 == 0))
			if refusing {
				// a REFUSAL, not a cut: the store says no to one snapshot block (the new one, when the
				// step displaces), or to every write (no headroom, a program failure); the ECU runs on
				refusals++
				if displacing {
					held++
					mut newest := 0
					for k in 1 .. sh.m.cap {
						if sh.m.entries[k].stamp > sh.m.entries[newest].stamp {
							newest = k
						}
					}
					r.refuse_id = sh.m.block_id(sh.m.entries[newest].slot, sh.m.entries[newest].blk)
				} else if (rng >> 9) % 3 == 0 {
					r.refuse_id = u16(0x1000 + (rng >> 24) % 3) + if (rng >> 27) & 1 == 0 { u16(0) } else { u16(0x100) }
				} else if (rng >> 9) % 3 == 1 {
					r.refuse_id = r.m.store.id // the image alone: its snapshots and tombstones go through
				} else {
					r.f.refuse = true
				}
			} else if programs > 0 && rng % 3 == 0 {
				r.f.cut_at = r.f.calls + 1 + (rng >> 8) % programs
				r.f.cut_part = (rng >> 16) % 33
			}
			mut loaded := [4]bool{} // which committed claims hold a snapshot of this firmware's schema
			for i in 0 .. r.m.n {
				loaded[i] = r.m.slots[i].claim_ok
			}
			pre := r.m.displaced
			do_step(mut r, op, rng, step, now)
			if r.m.displaced != pre {
				displaced++
			}
			r.refuse_id = 0
			r.f.refuse = false
			// the journal never holds more than the generator budgets: the image, EVERY snapshot
			// block whole, the marker (gen_nvm.v derive_fault_nvm)
			budget := nvm.records_for(u16(2 + r.m.n * image_rec)) + 6 * nvm.records_for(u16(r.m.block_len(0))) + 1
			assert r.j.live_records() <= budget, '${ctx}: ${r.j.live_records()} live records, the budget is ${budget}'
			for k in 0 .. r.m.cap {
				e := r.m.entries[k]
				if e.used {
					key := '${r.m.slots[e.slot].dtc}:${e.stamp}'
					schema_of['${r.m.slots[e.slot].dtc}:${e.data[..e.len].hex()}'] = r.swapped // RAM holds the schema in force
					captured[key] = e.data[..e.len].clone()
				}
			}
			if !r.f.dead {
				r.f.cut_at = 0
				after := stored_image(r)
				if !refusing {
					assert after == new, '${ctx}: the shadow and the ECU wrote different images'
					continue
				}
				// refused: a snapshot the store claimed may stop being claimed only when the DTC no
				// longer holds a failure (healed, aged, cleared) or its replacement is claimed in the
				// same image — never both sides of a displacement gone
				lost := claimed_dtcs(old).filter(it !in claimed_dtcs(after))
				gained := claimed_dtcs(after).filter(it !in claimed_dtcs(old))
				for dtc in lost {
					i := r.m.slot_of(dtc)
					// freed: no failure held any more, or a claim of another schema (an update)
					freed := r.m.slots[i].status & (pending | confirmed) == 0 || !loaded[i]
					assert freed || gained.len > 0, '${ctx}: DTC ${dtc:06X} lost its stored snapshot to a refused write, and nothing replaced it'
				}
				continue
			}
			cuts++
			if old != new {
				mid_image++
			}
			r.reboot()
			r.check_restored(ctx)
			got := stored_image(r)
			assert got == old || got == new, '${ctx}: the store holds ${got}\n  before ${old}\n  writing ${new}'
			for i in 0 .. r.m.n {
				if got.len == 0 || got[2 + i * image_rec + 3] & img_snapshot == 0 {
					continue
				}
				// claimed: the block is there, whole, this DTC's, and exactly what was captured
				mut blk := [max_block]u8{}
				bid := r.claimed_block(got[0], got[2 + i * image_rec..2 + (i + 1) * image_rec])
				n := int(r.j.get(bid, &blk[0], u16(max_block)))
				assert n == r.m.block_len(i), '${ctx}: slot ${i} claims a snapshot the store does not hold (${n} B)'
				dtc := u32(blk[0]) << 16 | u32(blk[1]) << 8 | u32(blk[2])
				stamp := u32(blk[3]) << 24 | u32(blk[4]) << 16 | u32(blk[5]) << 8 | u32(blk[6])
				key := '${dtc}:${stamp}'
				assert dtc == r.m.slots[i].dtc && key in captured
					&& captured[key] == block_body(blk[..n]), '${ctx}: slot ${i} claims a snapshot that is not the one captured'
			}
		}
	}
	println('persistence fuzz: ${cuts} power cuts (${mid_image} of them in a step that changed the image), ${refusals} refusals (${held} of the new snapshot of a displacement), ${displaced} displacements, ${flips} schema changes')
	assert cuts > 300 && mid_image > 50 && displaced > 20 && refusals > 300 && held > 10 && flips > 20
}

// claimed: the DTCs a status image claims a stored snapshot for.
fn claimed_dtcs(img []u8) []u32 {
	mut out := []u32{}
	for o := 2; o + image_rec <= img.len; o += image_rec {
		if img[o + 3] & img_snapshot != 0 {
			out << u32(img[o]) << 16 | u32(img[o + 1]) << 8 | u32(img[o + 2])
		}
	}
	return out
}

// do_step: one random action — a result for a DTC (most of them), a clear, a flush, or a power
// cycle's end and the next's start.
fn do_step(mut r Rig, op u32, rng u32, step int, now u64) {
	if op < 80 {
		k := int((rng >> 4) % 4)
		res := if (rng >> 7) % 3 == 0 { TestResult.failed } else { TestResult.passed }
		r.srv.dids[1].data[0] = u8(step)
		r.pass(k, res, u32(rng >> 12), now)
	} else if op < 86 {
		group := if (rng >> 4) & 1 == 0 { u32(0xFFFFFF) } else { rig_dtcs[(rng >> 5) % 4] }
		r.m.clear(group)
	} else if op < 92 {
		r.m.persist(now, true)
	} else {
		r.m.cycle_end()
		r.m.cycle_start()
		r.m.persist(now, false)
	}
}

// shadow: a copy of the ECU, flash included, wired to itself.
fn shadow(r &Rig) &Rig {
	mut sh := &Rig{}
	unsafe {
		*sh = *r
	}
	sh.j.ops.ctx = &sh.f
	sh.m.store.ctx = sh
	sh.committed = r.committed.clone() // a map is a reference: the shadow keeps its own
	sh.srv.faults = sh.m.uds_ops()
	return sh
}

// stored_image: the status image the store holds, as a fresh mount reads it.
fn stored_image(r &Rig) []u8 {
	mut j := nvm.Journal{}
	j.ops = r.j.ops
	j.cfg = r.j.cfg
	if !j.mount() {
		return []u8{}
	}
	mut b := [max_image]u8{}
	n := j.get(0x0F00, &b[0], u16(max_image))
	return b[..n].clone()
}

fn test_the_scratch_holds_either() {
	assert max_block >= max_image && max_block >= max_snap_block
	assert max_image <= int(nvm.chain_data_max) && max_snap_block <= int(nvm.chain_data_max)
	// a full snapshot's block: its body's DID ids and data, plus the DTC, stamp, format and sizes
	assert max_snap_block == 7 + 1 + max_freeze + max_snapshot
}

// A tombstone waits for the image that stops claiming its snapshot: while the store refuses that
// image, the snapshot block is left alone — a power cut then restores the claim AND its snapshot.
fn test_a_snapshot_is_not_tombstoned_while_an_image_still_claims_it() {
	mut r := new_rig(2)
	r.pass(0, .failed, 9, 1)
	r.refuse_id = r.m.store.id
	r.m.free_entry(0) // what a displacement or an aging does to RAM
	r.pass(-1, .not_tested, 0, 2000)
	mut b := [max_block]u8{}
	assert int(r.j.get(0x1000, &b[0], u16(max_block))) > 1, 'tombstoned while the durable image claims it'
	r.refuse_id = 0
	r.reboot()
	assert r.slot(0).entry != 0, 'the claimed snapshot was lost'
}

// The counters keep their full width across a reset, and a snapshot block that is not this DTC's
// (an update whose id now names another snapshot) is never served as its snapshot.
fn test_counters_keep_their_width_and_a_foreign_snapshot_is_refused() {
	mut r := new_rig(2)
	r.pass(1, .failed, 1, 1)
	r.m.slots[r.order[1]].occurrence = 0x1234
	assert r.m.persist(2, true)
	r.reboot()
	assert r.slot(1).occurrence == 0x1234
	// the block under DTC 1's snapshot id now holds DTC 0's record
	mut b := [max_block]u8{}
	n := r.j.get(0x1001, &b[0], u16(max_block))
	b[2] = 0x00
	assert r.j.put(0x1001, &b[0], n)
	r.reboot()
	assert r.slot(1).entry == 0 && r.slot(1).status & confirmed != 0
	assert r.req([u8(0x19), 0x03]) == [u8(0x59), 0x03]
}

// A refused snapshot that displaced nothing holds nothing back: the image is written without
// claiming it, and a 0x14 of another DTC is answered — the hold is only for a displacement, whose
// victim the durable image must keep claiming until its replacement is in.
fn test_only_a_displacing_snapshot_holds_the_image() {
	mut r := new_rig(2)
	r.refuse_id = 0x1001
	r.pass(1, .failed, 1, 1) // its snapshot is refused; nothing was displaced
	r.pass(0, .failed, 1, 2)
	assert r.req([u8(0x14), 0xC1, 0x00, 0x00]) == [u8(0x54)]
	r.refuse_id = 0
	r.reboot()
	assert r.slot(1).status & confirmed != 0 && r.slot(0).status == status_cleared
}

// A pinned snapshot id kept across an update that changed the snapshot restores nothing rather
// than the old record under the new schema.
fn test_a_kept_pin_does_not_restore_another_schema() {
	mut r := new_rig(2)
	r.pass(0, .failed, 7, 1)
	r.reboot()
	assert r.slot(0).entry != 0
	// the same block id, the same sizes, another first DID
	mut m := Memory{}
	for i in 0 .. r.m.n {
		m.slots[i] = r.m.slots[i]
	}
	m.slots[0].freeze[0] = 0xF1A1
	m.n = r.m.n
	m.cap = r.m.cap
	m.init()
	m.store = r.m.store
	m.restore()
	assert m.slots[0].entry == 0 && m.slots[0].status & confirmed != 0
}

// Power lost with DTC setting off (0x85): the interrupted cycle ends as it would have then —
// changing nothing — and setting is on again after the power-up.
fn test_a_cycle_interrupted_with_setting_off_ends_changing_nothing() {
	mut r := new_rig(2)
	r.pass(0, .failed, 1, 1)
	r.reboot() // cycle 1 failed: pending
	r.pass(0, .passed, 1, 2) // cycle 2 tested and passed ...
	r.m.set_setting(false) // ... and then DTC setting off, and the power goes
	r.m.persist(3, false)
	before := r.slot(0).status & persisted_bits
	r.reboot()
	assert r.slot(0).status & persisted_bits == before, 'the suppressed cycle end cleared pending or aged'
	assert r.slot(0).aging_count == 0 && r.slot(0).entry != 0
	assert !r.m.setting_off
}

// A refused 0x14 stays visible to the owner through the next persist, so a node without NM can
// make room (its runtime erase) instead of refusing (0x22) until the next erase point.
fn test_a_refused_clear_reaches_the_owner() {
	mut r := new_rig(2)
	r.pass(0, .failed, 1, 1)
	r.f.refuse = true
	assert r.req([u8(0x14), 0xFF, 0xFF, 0xFF]) == [u8(0x7F), 0x14, 0x72]
	r.f.refuse = false
	r.m.persist(2, false)
	assert r.m.refused, 'the refused clear was forgotten by the pass that followed it'
	r.m.persist(3, false)
	assert !r.m.refused
}

// ... also inside a refusal's retry pause, when the pass itself writes nothing.
fn test_a_refused_clear_reaches_the_owner_inside_the_retry_pause() {
	mut r := new_rig(2)
	r.f.refuse = true
	r.pass(0, .failed, 1, 1000) // refused: the next write waits until 2000
	r.f.refuse = false
	assert r.m.persist(1100, true) && !r.m.refused // a flush gets through (a sleep edge, a 0x11)
	r.f.refuse = true
	assert r.req([u8(0x14), 0xFF, 0xFF, 0xFF]) == [u8(0x7F), 0x14, 0x72]
	r.m.persist(1500, false)
	assert r.m.refused, 'a refused clear stayed invisible through the retry pause'
	r.f.refuse = false
}

// Two ways to reach a block the committed image claims, each with the store refusing the image at
// the worst moment. A DTC displaced and then reacquired writes its OTHER block — the committed image still claims the old
// one — and an update that lowers `entries` leaves the dropped snapshot claimed (and untouched)
// until an image that drops it commits. The invariant oracle in pf_put fails at the offending write.
fn test_reacquire_after_displacement_writes_the_other_block() {
	mut r := new_rig(1)
	r.m.slots[r.order[0]].priority = 50 // equals: either may displace the other
	r.m.slots[r.order[1]].priority = 50
	r.pass(0, .failed, 1, 1) // DTC 0 takes the one entry: block A, committed
	r.m.cycle_end()
	r.m.cycle_start()
	r.pass(0, .passed, 1, 2)
	r.refuse_id = r.m.store.id // every image refused from here: block A stays committed to DTC 0
	r.pass(1, .failed, 2, 3) // DTC 1 displaces DTC 0 (passive, from an earlier cycle)
	assert r.slot(0).entry == 0 && r.slot(1).entry != 0 && r.slot(0).claim == 1
	r.m.cycle_end()
	r.m.cycle_start()
	r.pass(1, .passed, 2, 40000)
	r.pass(0, .failed, 9, 50000) // DTC 0 reacquires the entry, displacing DTC 1
	assert r.slot(0).entry != 0, 'DTC 0 did not reacquire'
	assert r.m.entries[r.slot(0).entry - 1].blk == 2, 'the reacquired snapshot went to the block the committed image claims'
	assert r.m.entries[r.slot(0).entry - 1].durable
	r.refuse_id = 0
	r.reboot() // nothing new committed: the committed image and its block A come back intact
	assert r.slot(0).entry != 0 && r.m.entries[r.slot(0).entry - 1].blk == 1
}

fn test_lowered_entries_leave_the_dropped_snapshot_claimed() {
	mut r := new_rig(2)
	r.pass(1, .failed, 1, 1)
	r.pass(0, .failed, 2, 2) // two snapshots committed
	r.cap = 1
	r.refuse_id = r.m.store.id
	r.reboot() // the update drops one; the image that would release it is refused
	r.pass(-1, .not_tested, 0, 3)
	mut blk := [max_block]u8{}
	assert int(r.j.get(0x1001, &blk[0], u16(max_block))) > 1, 'the dropped snapshot was tombstoned under a committed claim'
	r.refuse_id = 0
	r.pass(-1, .not_tested, 0, 2000) // now an image without it commits, and then it goes
	r.pass(-1, .not_tested, 0, 3000)
	assert r.j.get(0x1001, &blk[0], u16(max_block)) == 1
}

// check_restored: every snapshot the memory restored is exactly the one the last COMMITTED image
// claimed — never a stale block of another write or another schema standing in for it.
fn (r &Rig) check_restored(ctx string) {
	for k in 0 .. r.m.cap {
		e := r.m.entries[k]
		if !e.used {
			continue
		}
		dtc := r.m.slots[e.slot].dtc
		want := r.committed[dtc] or { []u8{} }
		assert want.len == r.m.block_len(e.slot) && block_body(want) == e.data[..e.len], '${ctx}: DTC ${dtc:06X} restored a snapshot its committed image did not claim'
	}
}

// A claim names its block by ID: an image claiming a block that is not one of this firmware's for
// that DTC is read as no snapshot — even while this firmware's own block A holds a valid snapshot of
// its own schema, which is not the one that image claimed. The claim is dropped by the next
// committed image, and the unclaimed block released.
fn test_a_claim_of_another_block_id_is_no_snapshot() {
	mut r := new_rig(2)
	r.pass(0, .failed, 5, 1)
	mut img := [max_image]u8{}
	n := r.j.get(r.m.store.id, &img[0], u16(max_image))
	o := 2 + r.order[0] * image_rec
	assert img[o + 3] & img_snapshot != 0 && u16(img[o + 8]) << 8 | u16(img[o + 9]) == 0x1000
	img[o + 8] ^= 0x5A // the image claims a block of another firmware's ids
	assert r.j.put(r.m.store.id, &img[0], n)
	r.reboot()
	assert r.slot(0).entry == 0 && r.slot(0).claim == 0 && !r.slot(0).claim_ok && r.m.pruned == 1
	assert r.slot(0).status & confirmed != 0, 'the status went with the snapshot'
	r.pass(-1, .not_tested, 0, 2)
	assert claimed_dtcs(stored_image(r)).len == 0, 'the next committed image kept the claim'
	mut b := [4]u8{}
	assert r.j.get(0x1000, &b[0], 4) == 1, 'the unclaimed block was not released'
}

// A rollback across a schema change that moved the snapshot ids: firmware X stored S1 in its block
// A; firmware Y (other ids) stored S2 and its image claims Y's block. Back on X, X's block A still
// holds S1 — a valid snapshot of X's own schema — and must not stand in for the S2 the image claims.
fn test_a_rollback_does_not_resurrect_a_stale_block() {
	mut r := new_rig(2)
	r.pass(0, .failed, 1, 1) // X: S1 in 0x1000, claimed
	r.ids_base = 0x2000
	r.lens = [u8(6), 18]
	r.dids = [u16(0xF1A0), 0xF190]
	r.reboot() // Y: X's claim names no block of Y's
	assert r.slot(0).entry == 0 && r.slot(0).status & confirmed != 0
	r.m.cycle_end()
	r.m.cycle_start()
	r.pass(0, .passed, 1, 2)
	r.m.cycle_end()
	r.m.cycle_start()
	r.pass(0, .failed, 2, 3)
	assert r.slot(0).entry != 0 && r.m.persist(4, true) // Y: S2 in 0x2000 or 0x2100, claimed
	mut b := [max_block]u8{}
	assert int(r.j.get(0x1000, &b[0], u16(max_block))) == snap_fixed + 2 * snap_per_did + 4 + 18, 'X\'s block was disturbed by Y'
	r.ids_base = 0
	r.lens = []
	r.dids = []
	r.reboot() // X again
	assert r.slot(0).entry == 0, 'a stale block of this firmware stood in for the one the image claims'
}

// Every byte of the structure a block states is compared: the format, the DID count, and each
// DID's id (both bytes) and size. Each one changed alone — the block's length, DTC and data left
// as they are — and the snapshot is not restored.
fn test_every_byte_of_the_stated_structure_is_compared() {
	mut r := new_rig(2)
	r.pass(0, .failed, 3, 1)
	mut b := [max_block]u8{}
	n := r.j.get(0x1000, &b[0], u16(max_block))
	nid := 2 + 2 * snap_per_did
	for x in 0 .. nid {
		mut bad := b
		bad[7 + x] ^= 0x01
		assert r.j.put(0x1000, &bad[0], n)
		r.reboot()
		assert r.slot(0).entry == 0, 'structure byte ${x} changed, and the snapshot was still restored'
		assert r.j.put(0x1000, &b[0], n)
		r.reboot()
		assert r.slot(0).entry != 0, 'the original block, put back, was not restored'
	}
	// and the data must be exactly as long as that structure says: a byte short or a byte over
	for d in [-1, 1] {
		assert r.j.put(0x1000, &b[0], u16(int(n) + d))
		r.reboot()
		assert r.slot(0).entry == 0, 'a block ${d:+} B off the length its structure states was restored'
	}
}

// An update from the image format before (v4: a claim as A or B under a 16-bit fingerprint) keeps
// every DTC's status and counters; its snapshot claims are never loaded — no block of that format
// states its structure — and are counted, and the block a v4 claim names is held until a v5 image
// without it commits (the oracle in pf_put reads the v4 claim too).
fn test_a_v4_image_keeps_status_and_counters_and_drops_its_snapshots() {
	mut r := new_rig(2)
	r.pass(1, .failed, 4, 1)
	r.m.slots[r.order[1]].occurrence = 7
	assert r.m.persist(2, true)
	mut img := [max_image]u8{}
	n := r.j.get(r.m.store.id, &img[0], u16(max_image))
	o := 2 + r.order[1] * image_rec
	assert img[o + 3] & img_snapshot != 0
	// the same content as a v4 image: block B claimed, a fingerprint where v5 names the block
	img[0] = image_v4
	img[o + 3] |= img_v4_block_b
	img[o + 8] = 0x12
	img[o + 9] = 0x34
	mut blk := [max_block]u8{}
	bn := r.j.get(0x1001, &blk[0], u16(max_block)) // the v5 block A moves to B, where v4 claims it
	assert r.j.put(0x1101, &blk[0], bn)
	assert r.j.put(0x1001, &blk[0], 1)
	assert r.j.put(r.m.store.id, &img[0], n)
	r.reboot()
	s := r.slot(1)
	assert s.status & (pending | confirmed) == pending | confirmed && s.occurrence == 7 && s.failed_cycles == 1
	assert s.entry == 0 && s.claim == 2 && !s.claim_ok && r.m.pruned == 1
	r.m.cycle_end()
	r.m.cycle_start()
	r.pass(1, .passed, 4, 3)
	r.m.cycle_end()
	r.m.cycle_start()
	r.pass(1, .failed, 5, 4) // a new snapshot: into A, the block the v4 claim does not name
	assert r.slot(1).entry != 0 && r.m.entries[r.slot(1).entry - 1].blk == 1
	assert r.m.persist(5, true)
	img2 := stored_image(r)
	assert img2[0] == image_version && claimed_dtcs(img2) == [rig_dtcs[1]]
	r.reboot()
	assert r.slot(1).entry != 0 && r.slot(1).claim_ok, 'the snapshot taken after the update did not survive'
}

// old_schema_fp: the 16-bit fingerprint snapshot blocks carried before the exact structure (FNV-1a
// over each DID's id and size, folded) — kept here only to construct its collision.
fn old_schema_fp(dids []u16, lens []u8) u16 {
	mut h := u32(0x811C9DC5)
	for f, d in dids {
		for x in [u8(d >> 8), u8(d), lens[f]] {
			h = (h ^ u32(x)) * 16777619
		}
	}
	return u16(h ^ (h >> 16))
}

// Two schemas the old 16-bit fingerprint confused: the rig's (F1A0 4 B, F190 18 B) and one found
// here with the same fingerprint, the same DID count and the same block length — so the stored
// length, count and fingerprint all agreed, and with the second DID's id planted in the data where
// the new schema looks for it, the old content guard did too. The stored structure tells them apart.
fn test_two_schemas_the_16_bit_fingerprint_confused_are_told_apart() {
	mut found := -1
	for d in 0 .. 0x10000 {
		if d != 0xF190 && old_schema_fp([u16(0xF1A0), u16(d)], [u8(18), 4]) == old_schema_fp([
			u16(0xF1A0),
			0xF190,
		], [u8(4), 18]) {
			found = d
			break
		}
	}
	assert found >= 0, 'no 16-bit collision among 65535 candidates'
	mut r := new_rig(2)
	// where the colliding schema looks for its second DID (body offset 1 + 2 + 18), the old record holds its id
	r.srv.dids[1].data[12] = u8(found >> 8)
	r.srv.dids[1].data[13] = u8(found)
	r.pass(0, .failed, 7, 1)
	r.dids = [u16(0xF1A0), u16(found)]
	r.lens = [u8(18), 4]
	r.reboot()
	assert r.slot(0).entry == 0 && !r.slot(0).claim_ok, 'a snapshot of a colliding schema (DID 0x${found:04X}) was restored'
	assert r.slot(0).status & confirmed != 0
}

// Each change of the snapshot's structure prunes the stored snapshot — a DID resized, the list
// reordered, a DID added or one removed: restore reads it as none, the next committed image drops
// the claim, and the block is released. An unchanged schema keeps it across the same restart.
fn test_a_changed_structure_prunes_and_an_unchanged_one_keeps() {
	cases := [
		[]u16{}, // unchanged
		[u16(0xF1A0), 0xF190], // F1A0 resized
		[u16(0xF190), 0xF1A0], // reordered
		[u16(0xF1A0), 0xF190, 0xF1A2], // one added
		[u16(0xF1A0)], // one removed
	]
	lens := [
		[]u8{},
		[u8(5), 18],
		[u8(18), 4],
		[u8(4), 18, 2],
		[u8(4)],
	]
	for c, dids in cases {
		mut r := new_rig(2)
		r.pass(0, .failed, 9, 1)
		before := r.req([u8(0x19), 0x04, 0xC1, 0x00, 0x00, 0x01])
		r.dids = dids
		r.lens = lens[c]
		r.reboot()
		if c == 0 {
			assert r.slot(0).entry != 0 && r.slot(0).claim_ok && r.m.pruned == 0, 'an unchanged schema lost its snapshot'
			assert r.req([u8(0x19), 0x04, 0xC1, 0x00, 0x00, 0x01])[6..] == before[6..]
			continue
		}
		assert r.slot(0).entry == 0 && !r.slot(0).claim_ok && r.m.pruned == 1, 'case ${c}: a snapshot of another structure was restored'
		assert r.slot(0).status & confirmed != 0, 'case ${c}: the status went with the snapshot'
		r.pass(-1, .not_tested, 0, 2)
		assert claimed_dtcs(stored_image(r)).len == 0, 'case ${c}: the claim survived'
		mut b := [4]u8{}
		assert r.j.get(0x1000, &b[0], 4) == 1, 'case ${c}: the pruned block was not released'
	}
}

// A clear of what is already cleared writes nothing: the store holds that image already — the same
// "write only when stored content changes" rule as every other write.
fn test_repeated_clears_leave_the_journal_alone() {
	mut r := new_rig(2)
	r.pass(0, .failed, 1, 1)
	assert r.req([u8(0x14), 0xFF, 0xFF, 0xFF]) == [u8(0x54)]
	r.pass(-1, .not_tested, 0, 2) // the tombstone of the cleared snapshot
	calls := r.f.calls
	for _ in 0 .. 5 {
		assert r.req([u8(0x14), 0xFF, 0xFF, 0xFF]) == [u8(0x54)]
		assert r.req([u8(0x14), 0xC1, 0x00, 0x00]) == [u8(0x54)]
	}
	assert r.f.calls == calls, 'a repeated clear wrote ${r.f.calls - calls} records'
}

// take_wrote is what an NM owner re-runs its flush choreography on, so the clean marker covers a
// write made in bus sleep (REQ-NVM-014). A 0x14 counts though the pass's own persist after it finds
// the cleared image already durable and writes nothing; a flush settles every write before it and
// counts none of its own, since the choreography that flushed lays the marker itself; and each
// answer is taken once.
fn test_take_wrote_keeps_a_clear_and_leaves_out_a_flush() {
	mut r := new_rig(2)
	r.pass(3, .failed, 0, 1) // DTC 3 keeps no snapshot: its clear leaves nothing to tombstone
	assert r.m.take_wrote(), 'a pass that wrote the image'
	assert !r.m.take_wrote(), 'an answer taken twice'
	assert r.req([u8(0x14), 0xC1, 0x00, 0x03]) == [u8(0x54)]
	puts := r.puts
	r.pass(-1, .not_tested, 0, 2)
	assert r.puts == puts && r.m.wrote == 0, 'the pass after the clear wrote ${r.puts - puts} records'
	assert r.m.take_wrote(), 'the 0x14 lost to the pass that followed it'
	// occurrence counters alone are deferred, and only a flush writes them
	for t in 0 .. 6 {
		r.pass(3, if t % 2 == 0 { TestResult.failed } else { .passed }, 0, u64(10 + t))
	}
	r.m.take_wrote()
	assert !r.m.persist(100, false), 'deferred counters reported as durable'
	assert !r.m.take_wrote(), 'a pass that deferred its write'
	assert r.m.persist(100, true) && r.m.wrote == 1, 'the flush wrote ${r.m.wrote} records'
	assert !r.m.take_wrote(), 'a flush counted as a write the choreography must cover again'
	// a write the pass made before a flush is covered by it too: an edge flush after a late 0x14
	assert r.req([u8(0x14), 0xC1, 0x00, 0x03]) == [u8(0x54)]
	assert r.m.persist(101, true)
	assert !r.m.take_wrote(), 'a 0x14 the flush after it covered counted again'
}

// The cycle a power loss interrupted is ended at restore in RAM, and that end is durable only with
// the next image write — so a power loss right after boot (or a store refusing every write) ends
// the SAME stored cycle again at the next restore. That is idempotent, not cumulative: the end is
// applied to the STORED state, whose aging and open flag the lost end never changed. Aging
// advances at most once per real cycle whatever the losses between.
fn test_repeated_power_loss_after_boot_ends_a_cycle_once() {
	mut r := new_rig(2)
	r.pass(0, .failed, 1, 1) // cycle 1 fails: confirmed
	r.reboot()
	r.pass(0, .passed, 1, 2) // cycle 2 tested and passed: its end ages the DTC by one
	stored := r.slot(0).aging_count
	for k in 0 .. 5 {
		r.reboot() // power lost each time before the first persist after boot
		assert r.slot(0).aging_count == stored + 1, 'loss ${k}: aging ${r.slot(0).aging_count}, stored ${stored}'
		assert r.slot(0).status & confirmed != 0
	}
	r.f.refuse = true // the store refuses everything: nothing the restores end becomes durable
	for k in 0 .. 5 {
		r.reboot()
		r.pass(0, .passed, 1, u64(1000 * k + 5000))
		assert r.slot(0).aging_count == stored + 1, 'refused ${k}: aging ${r.slot(0).aging_count}'
	}
	r.f.refuse = false
	r.reboot()
	r.pass(-1, .not_tested, 0, 90000) // durable now: cycle 2 ended once, this cycle open and untested
	r.reboot()
	assert r.slot(0).aging_count == stored + 1, 'an untested cycle aged the DTC'
}

// The same as a property: a random life of boots — with a persist or power lost right after,
// under refusal or not — and passing tests; stored aging never runs ahead of the cycles in which a
// test really passed, and no restore advances it by more than one.
fn test_aging_advances_at_most_once_per_real_cycle() {
	mut rng := u32(0x1234567)
	for run in 0 .. 50 {
		mut r := new_rig(2)
		r.aging = 255 // never ages out: aging is counted, not reset
		r.reboot()
		r.pass(0, .failed, 1, 1)
		mut passing := 0 // cycles in which the test ran and passed
		mut now := u64(10)
		for step in 0 .. 40 {
			rng ^= rng << 13
			rng ^= rng >> 17
			rng ^= rng << 5
			now += 5000
			before := stored_aging(r)
			r.f.refuse = rng % 4 == 0
			r.reboot()
			assert r.slot(0).aging_count <= before + 1, 'run ${run} step ${step}: a restore aged by more than one'
			if (rng >> 4) % 3 != 0 {
				r.pass(0, .passed, 1, now)
				passing++
			}
			if (rng >> 7) % 2 == 0 {
				r.m.persist(now + 1, true)
			}
			r.f.refuse = false
			assert int(stored_aging(r)) <= passing, 'run ${run} step ${step}: stored aging ${stored_aging(r)} after ${passing} passing cycles'
		}
	}
}

// stored_aging: DTC 0's aging counter as the store holds it.
fn stored_aging(r &Rig) u8 {
	img := stored_image(r)
	if img.len < 2 + image_rec {
		return 0
	}
	return img[2 + r.order[0] * image_rec + 5]
}

// ... and on a node whose cycle waits for NM: the restore ends the interrupted cycle, the first
// image records it CLOSED, and later restores — before any wake — end nothing more.
fn test_an_ended_cycle_is_stored_closed_before_the_next_wake() {
	mut r := new_rig(2)
	r.aging = 255
	r.reboot()
	r.pass(0, .failed, 1, 1)
	r.reboot()
	r.pass(0, .passed, 1, 2) // an open cycle, tested and passed
	stored := r.slot(0).aging_count
	for k in 0 .. 4 {
		r.restart(false) // power-up with no wake: the interrupted cycle ends here
		assert r.slot(0).aging_count == stored + 1, 'restart ${k}: aging ${r.slot(0).aging_count}'
		r.m.persist(u64(1000 * k + 10000), true)
	}
}

// @verifies REQ-NVM-010 (the fault memory's share of the wear check: the bound it multiplies)
// The write budget (cycle_images, clear_images, setting_images, captures_per_cycle) is what
// loom2v's wear check multiplies by the declared rates (REQ-NVM-010), so the memory is held to it:
// a random life of results, cycle boundaries, power cycles, clears, 0x85 changes and flushes —
// displacement included — writes no more images, snapshots or tombstones than the budget allows
// for what happened.
fn test_traffic_stays_inside_the_write_budget() {
	mut rng := u32(0x2468ACE)
	nsnap := 3 // new_rig: DTCs 0..2 keep a snapshot
	for run in 0 .. 40 {
		mut r := new_rig(if run % 2 == 0 { 2 } else { 3 })
		r.image_puts = 0
		r.snap_puts = 0
		r.tomb_puts = 0
		mut cycles := 1 // the power cycle new_rig began
		mut clears := 0
		mut settings := 0
		mut flushes := 0
		mut now := u64(10)
		for step in 0 .. 400 {
			rng ^= rng << 13
			rng ^= rng >> 17
			rng ^= rng << 5
			now += 7
			op := rng % 100
			if op < 85 {
				k := int((rng >> 8) % 4)
				pick := (rng >> 11) % 3
				res := match pick {
					0 { TestResult.failed }
					1 { TestResult.passed }
					else { TestResult.not_tested }
				}
				r.srv.dids[1].data[0] = u8(step)
				r.pass(k, res, u32(rng >> 14), now)
			} else if op < 88 {
				group := if (rng >> 8) & 1 == 0 { u32(0xFFFFFF) } else { rig_dtcs[(rng >> 9) % 4] }
				if r.m.clear(group) == 0 {
					clears++
				}
			} else if op < 91 {
				on := (rng >> 8) & 1 == 0
				if on == r.m.setting_off {
					settings++
				}
				r.m.set_setting(on)
				r.m.persist(now, false)
			} else if op < 94 {
				r.m.persist(now, true)
				flushes++
			} else if op < 98 {
				r.m.cycle_end()
				r.m.persist(now, false)
				r.m.cycle_start()
				r.m.persist(now, false)
				cycles++
			} else {
				r.reboot() // the restore ends the interrupted cycle; the power cycle begins the next
				cycles++
			}
			r.j.erase_pending() // a quiet point after every step: the tiny test sector seldom refuses
		}
		bound := cycles * cycle_images(r.n, nsnap) + clears * clear_images(r.n, nsnap) +
			settings * setting_images + flushes
		assert r.image_puts <= bound, 'run ${run}: ${r.image_puts} images > ${bound} (${cycles} cycles, ${clears} clears, ${settings} 0x85, ${flushes} flushes)'
		snaps := (cycles + clears) * nsnap * captures_per_cycle
		assert r.snap_puts <= snaps, 'run ${run}: ${r.snap_puts} snapshot blocks > ${snaps}'
		assert r.tomb_puts <= r.snap_puts, 'run ${run}: ${r.tomb_puts} tombstones for ${r.snap_puts} snapshot blocks'
		assert r.image_puts > 0 && r.snap_puts > 0, 'run ${run}: the traffic wrote nothing'
	}
}

// A DTC tested once a start writes no more than start_images allows it beside the other DTCs' budget:
// starts that failed and starts that passed, network cycles between them, clears.
// @verifies REQ-DIAG-129
fn test_a_start_test_stays_inside_its_write_budget() {
	mut r := new_rig(3)
	k := 1 // keeps a snapshot
	for run in 0 .. 12 {
		failed := run % 3 == 0
		r.reboot()
		r.image_puts = 0
		r.snap_puts = 0
		mut t := StartTest{
			failed: failed
		}
		mut now := u64(10)
		mut cycles := 1
		mut clears := 0
		r.m.persist(now, false) // the start of the cycle
		for step in 0 .. 30 {
			now += 5000
			t.step(mut r.m, k)
			if r.m.capture_due() {
				r.m.capture(&r.srv)
			}
			r.m.persist(now, false)
			if step == 10 && run % 2 == 0 {
				assert r.m.clear(0xFFFFFF) == 0
				clears++
			}
			if step % 12 == 11 {
				r.m.cycle_end()
				r.m.persist(now, false)
				r.m.cycle_start()
				r.m.persist(now, false)
				cycles++
			}
			r.j.erase_pending()
		}
		assert t.done
		bound := cycles * cycle_images(0, 0) + clears * clear_images(0, 0) + start_images(failed, true)
		assert r.image_puts > 0 && r.image_puts <= bound, 'run ${run}: ${r.image_puts} images > ${bound}'
		assert r.snap_puts == if failed { captures_per_cycle } else { 0 }, 'run ${run}: ${r.snap_puts} snapshots'
	}
}

// ... and the bound is reached but for its claim term: a cycle that begins and ends in passes of
// their own (NM's wake and sleep), and tests then fails every DTC, each in a pass of its own,
// writes exactly the start, the end and two per DTC. The snapshot claims ride with the failures
// they were captured at; cycle_images keeps one per snapshot DTC as the margin for a claim that
// commits in a later pass than its failure.
fn test_the_cycle_budget_is_reached() {
	mut r := new_rig(3)
	r.restart(false)
	r.image_puts = 0
	mut now := u64(10)
	for _ in 0 .. 5 {
		r.m.cycle_start()
		now++
		r.m.persist(now, false)
		for res in [TestResult.passed, .failed] {
			for k in 0 .. r.n {
				now++
				r.pass(k, res, 1, now)
				r.j.erase_pending() // a quiet point after every pass: the tiny test sector never refuses
			}
		}
		r.m.cycle_end()
		now++
		r.m.persist(now, false)
		assert !r.m.refused
		r.j.erase_pending() // the sleep edge's quiet point: the tiny test sector stays writable
	}
	assert r.image_puts == 5 * (2 + 2 * r.n), '${r.image_puts} images in 5 cycles'
	assert r.image_puts <= 5 * cycle_images(r.n, 3)
}
