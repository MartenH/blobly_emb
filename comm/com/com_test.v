module com

// @verifies SYS-REQ-COMMS-003 REQ-COM-003 REQ-COM-005 REQ-COM-006
// (REQ-COM-003: cyclic/mixed period decisions; REQ-COM-005: the rx deadline edge/latch/
//  disable tests; REQ-COM-006: backpressure retry.)
// NOT tagged, both gaps recorded in requirements/com.toml:
//  - REQ-COM-004: the EVENT leg (on-change, min-delay-debounced) is covered and
//    generated, but the TRIGGERED leg is unwired — TxState.trigger() is called only in
//    these unit tests; loom2v generates no application/diagnostic path that sets
//    `pending`, so an FB cannot request a triggered send. The should_send decision is
//    correct (incl. the min_delay fix); the missing piece is the generated trigger API.
//  - REQ-E2E-002: its total-loss leg must live INSIDE the ASIL-B E2E mechanism per its
//    own text — this COM rx deadline is the complementary QM monitor, not that evidence.

fn payload(b u8) [max_pdu]u8 {
	mut d := [max_pdu]u8{}
	d[0] = b
	return d
}

// should_send is now a pure decision; a real send is committed by mark_sent(). These
// tests emulate the bridge: when should_send() is true and the (imagined) channel
// accepts the frame, they call mark_sent() with the same payload/time.
fn test_cyclic_sends_every_cycle() {
	mut t := TxState{
		mode:     .cyclic
		cycle_us: 100
	}
	assert t.should_send(0, payload(1), 1) // first send
	t.mark_sent(0, payload(1), 1)
	assert !t.should_send(50, payload(1), 1) // before cycle
	assert !t.should_send(50, payload(2), 1) // change is irrelevant for cyclic
	assert t.should_send(100, payload(2), 1) // cycle elapsed
	t.mark_sent(100, payload(2), 1)
}

fn test_event_sends_on_change_debounced() {
	mut t := TxState{
		mode:         .event
		min_delay_us: 100
	}
	assert t.should_send(0, payload(1), 1) // first value
	t.mark_sent(0, payload(1), 1)
	assert !t.should_send(1000, payload(1), 1) // unchanged -> never
	assert !t.should_send(50, payload(2), 1) // changed but within min_delay
	assert t.should_send(100, payload(2), 1) // changed and debounce elapsed
	t.mark_sent(100, payload(2), 1)
}

fn test_mixed_is_cyclic_plus_change() {
	mut t := TxState{
		mode:         .mixed
		cycle_us:     1000
		min_delay_us: 0
	}
	assert t.should_send(0, payload(1), 1) // first
	t.mark_sent(0, payload(1), 1)
	assert !t.should_send(10, payload(1), 1) // unchanged, within cycle
	assert t.should_send(20, payload(9), 1) // change -> immediate
	t.mark_sent(20, payload(9), 1)
	assert t.should_send(1020, payload(9), 1) // cyclic heartbeat even unchanged
	t.mark_sent(1020, payload(9), 1)
}

fn test_triggered_only_on_trigger() {
	mut t := TxState{
		mode: .triggered
	}
	assert !t.should_send(0, payload(1), 1)
	t.trigger()
	assert t.should_send(0, payload(1), 1)
	t.mark_sent(0, payload(1), 1)
	assert !t.should_send(1, payload(1), 1)
}

// REQ-COM-006: when the transmit path can't accept a frame (the bridge does NOT call
// mark_sent), an event or triggered PDU retains its request and retries until accepted;
// a cyclic PDU re-sends its current value at the next opportunity. should_send being a
// pure decision is exactly what makes the retry safe — nothing is consumed on a drop.
fn test_triggered_respects_min_delay() {
	mut t := TxState{
		mode:         .triggered
		min_delay_us: 100
	}
	t.pending = true
	assert t.should_send(0, payload(1), 1) // first ever: no previous tx to delay from
	t.mark_sent(0, payload(1), 1)
	t.pending = true // re-triggered immediately
	assert !t.should_send(50, payload(1), 1) // inside min_delay: held (REQ-COM-004)
	assert t.should_send(100, payload(1), 1) // window open: the retained trigger fires
}

fn test_backpressure_retries_until_accepted() {
	// event: a change while the Tx path is full must not be lost
	mut e := TxState{
		mode:         .event
		min_delay_us: 0
	}
	assert e.should_send(0, payload(7), 1) // change -> wants to send
	// channel full: DON'T mark_sent. The change must still be pending next ticks.
	assert e.should_send(1, payload(7), 1)
	assert e.should_send(2, payload(7), 1)
	e.mark_sent(2, payload(7), 1) // accepted at last
	assert !e.should_send(3, payload(7), 1) // now consumed (unchanged)

	// triggered: a trigger survives a full Tx path until it is accepted
	mut g := TxState{
		mode: .triggered
	}
	g.trigger()
	assert g.should_send(0, payload(1), 1)
	assert g.should_send(5, payload(1), 1) // not dropped by the failed attempt
	g.mark_sent(5, payload(1), 1)
	assert !g.should_send(6, payload(1), 1) // trigger consumed only on success

	// cyclic: a missed cycle re-sends the current value at the next opportunity
	mut c := TxState{
		mode:     .cyclic
		cycle_us: 100
	}
	assert c.should_send(0, payload(1), 1)
	// full: skip mark_sent -> still due next tick (no stale queue, just the latest value)
	assert c.should_send(1, payload(1), 1)
	c.mark_sent(1, payload(1), 1)
	assert !c.should_send(50, payload(1), 1) // sent -> waits for the cycle
}

fn test_rx_deadline_edge() {
	mut r := RxState{
		timeout_us: 100
	}
	assert !r.expired(1000) // never received -> not expired
	r.on_receive(1000)
	assert !r.expired(1050) // within deadline
	assert r.expired(1200) // crossed -> true once
	assert !r.expired(1300) // stays latched until next receive
	r.on_receive(1300)
	assert !r.expired(1350)
}

fn test_rx_timeout_zero_disables() {
	mut r := RxState{
		timeout_us: 0
	}
	r.on_receive(0)
	assert !r.expired(1_000_000)
}

// REQ-COM-008: arm() starts the deadline with no frame, so a sender absent since start times out;
// a first frame restarts it.
fn test_arm_starts_the_deadline_without_a_frame() {
	mut r := RxState{
		timeout_us: 1000
	}
	assert !r.expired(5000), 'an unarmed deadline must not fire'
	r.arm(10_000)
	assert !r.expired(11_000)
	assert r.expired(11_001)
	assert !r.expired(12_000), 'fires once'
	r.arm(20_000) // e.g. a frame that failed its protection check
	assert r.expired(21_001), 'a re-arm lets the deadline fire again'
}

fn test_a_cyclic_pdu_goes_out_from_boot_then_each_period() {
	mut t := TxCyclic{}
	assert t.due(5, 100_000) // from boot, whatever the clock says
	t.mark_sent(5, 100_000)
	assert !t.due(100_004, 100_000)
	assert t.due(100_005, 100_000)
}

// a bridge whose passes fall beside the period sends late every time, and still 100 a second
fn test_a_cyclic_pdu_keeps_its_period() {
	mut t := TxCyclic{}
	mut n := 0
	mut last := u64(0)
	mut now := u64(0)
	for i := u64(0); now < 10_000_000; i++ {
		now += 900 + i * 37 % 200 // a pass about every millisecond
		if t.due(now, 10_000) {
			assert n == 0 || (now - last > 8_900 && now - last < 11_100), 'send ${n} came ${now - last} us after the one before'
			t.mark_sent(now, 10_000)
			last = now
			n++
		}
	}
	assert n >= 999 && n <= 1001, '${n} in 10 s'
}

// the first send starts the period, wherever the clock is
fn test_a_cyclic_pdus_period_runs_from_its_first_send() {
	mut t := TxCyclic{}
	t.mark_sent(14_000, 10_000)
	assert !t.due(23_999, 10_000)
	assert t.due(24_000, 10_000)
}

// after a send late by half a period the period starts again: no send follows it sooner than that
fn test_a_cyclic_pdu_that_is_very_late_starts_its_period_again() {
	mut t := TxCyclic{}
	t.mark_sent(0, 10_000)
	t.mark_sent(14_999, 10_000)
	assert !t.due(19_999, 10_000)
	assert t.due(20_000, 10_000)
	t.mark_sent(25_000, 10_000)
	assert !t.due(34_999, 10_000)
	assert t.due(35_000, 10_000)
}

fn test_a_cyclic_pdu_the_channel_refused_stays_due() {
	mut t := TxCyclic{}
	t.mark_sent(0, 100_000)
	assert t.due(100_000, 100_000)
	assert t.due(100_010, 100_000) // not marked: the next pass asks again (REQ-COM-006)
	t.mark_sent(100_010, 100_000)
	assert !t.due(199_999, 100_000)
}

fn test_a_cyclic_pdu_decides_as_a_cyclic_tx_state_does() {
	mut a := TxCyclic{}
	mut b := TxState{
		mode:     .cyclic
		cycle_us: 30_000
	}
	data := [max_pdu]u8{}
	for i in 0 .. 40 {
		now := u64(i) * 7_000
		assert a.due(now, 30_000) == b.should_send(now, data, 8)
		if a.due(now, 30_000) && i % 3 != 0 { // every third send refused by the channel
			a.mark_sent(now, 30_000)
			b.mark_sent(now, data, 8)
		}
	}
}

// TxEvent decides exactly as TxState does, for each of its modes, every spacing and change
fn test_tx_event_follows_the_tx_state_rule() {
	for mode in [TxMode.event, .mixed] {
		mut whole := TxState{
			mode:         mode
			cycle_us:     50
			min_delay_us: 20
		}
		mut ev := TxEvent{}
		mut last := [max_pdu]u8{}
		mut data := [max_pdu]u8{}
		mut sends := 0
		for step in 0 .. 400 {
			now := u64(step) * 7
			if step % 5 == 0 && step / 50 % 2 == 0 {
				data[step % 8]++
			}
			changed := differs(&data[0], &last[0], 8)
			want := whole.should_send(now, data, 8)
			assert ev.should_send(now, mode, 50, 20, changed) == want, '${mode} at ${now}'
			assert ev.ready(now, mode, 50, 20) || !want, 'not ready, yet due'
			if want && step % 11 != 0 { // some sends are refused by the channel
				whole.mark_sent(now, data, 8)
				ev.mark_sent(now)
				last = data
				sends++
			}
		}
		assert sends > 5
	}
}

fn test_differs_looks_at_len_bytes_only() {
	a := [u8(1), 2, 3]!
	b := [u8(1), 2, 4]!
	assert !differs(&a[0], &b[0], 2)
	assert differs(&a[0], &b[0], 3)
}
