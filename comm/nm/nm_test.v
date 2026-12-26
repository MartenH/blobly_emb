module nm

// @verifies REQ-NM-001, REQ-NM-002, REQ-NM-003, REQ-NM-004, REQ-NM-006, REQ-NM-007, REQ-NM-008, REQ-NM-014
// Deterministic NM state-machine tests: drive `now` (microseconds) by hand.

fn timings() Timings {
	return Timings{
		msg_cycle_us:  100
		timeout_us:    300
		repeat_us:     200
		wait_sleep_us: 150
	}
}

fn test_active_wakeup_to_normal() {
	mut n := Nm{
		cfg: timings()
	}
	assert n.state == .bus_sleep
	n.request(0)
	assert n.state == .repeat_message
	n.tick(100) // before repeat_us elapses
	assert n.state == .repeat_message
	n.tick(200) // repeat_us elapsed, still requested -> normal
	assert n.state == .normal_operation
	assert n.awake()
}

fn test_passive_wakeup_then_ready_sleep() {
	mut n := Nm{
		cfg: timings()
	}
	n.on_rx(0) // heard another node while asleep
	assert n.state == .repeat_message
	n.tick(200) // repeat elapsed, not requested -> ready_sleep
	assert n.state == .ready_sleep
	assert n.awake()
}

fn test_release_leads_to_sleep() {
	mut n := Nm{
		cfg: timings()
	}
	n.request(0)
	n.tick(200) // -> normal_operation
	assert n.state == .normal_operation
	n.release()
	n.tick(250) // not requested -> ready_sleep
	assert n.state == .ready_sleep
	n.tick(600) // no rx since 0; timeout 300 exceeded -> prepare_bus_sleep
	assert n.state == .prepare_bus_sleep
	n.tick(760) // wait_sleep 150 from 600 -> bus_sleep
	assert n.state == .bus_sleep
	assert !n.awake()
}

fn test_rx_keeps_network_awake() {
	mut n := Nm{
		cfg: timings()
	}
	n.request(0)
	n.tick(200) // normal
	n.release()
	n.tick(250) // ready_sleep
	mut t := u64(300)
	for t < 3000 {
		n.on_rx(t) // another node keeps transmitting
		n.tick(t)
		assert n.state == .ready_sleep // never times out
		t += 100
	}
	assert n.awake()
}

fn test_tx_cadence() {
	mut n := Nm{
		cfg: timings()
	}
	n.request(0)
	assert n.tick(0) == true // armed: announce immediately on wakeup
	assert n.tick(50) == false // before next cycle
	assert n.tick(100) == true // one msg_cycle later
	assert n.state == .repeat_message // repeat_us (200) not yet elapsed
}

// A node that transmitted alone (no rx) must still wait `timeout` after its OWN
// last NM message before heading to sleep — not drop immediately on release.
fn test_lone_transmitter_waits_timeout() {
	mut n := Nm{
		cfg: timings()
	}
	n.request(0)
	mut t := u64(0)
	for t <= 5000 {
		n.tick(t) // active alone for a long time; last tx at 5000
		t += 50
	}
	assert n.state == .normal_operation
	n.release()
	n.tick(5050)
	assert n.state == .ready_sleep
	n.tick(5100) // only 100us since last tx (<300) -> must stay awake
	assert n.state == .ready_sleep
	n.tick(5400) // 400us since last tx (>=300) -> now head to sleep
	assert n.state == .prepare_bus_sleep
}

fn test_request_during_prepare_sleep_rewakes() {
	mut n := Nm{
		cfg: timings()
	}
	n.on_rx(0)
	n.tick(200) // ready_sleep
	n.tick(600) // prepare_bus_sleep
	assert n.state == .prepare_bus_sleep
	n.request(650) // application needs the bus again
	assert n.state == .repeat_message
	assert n.awake()
}

// a platform service's hold is a request of its own: it keeps the network up through the
// application's release, and wakes it out of prepare_bus_sleep
fn test_a_hold_keeps_the_network_up_independently_of_the_request() {
	mut n := Nm{
		cfg: timings()
	}
	n.request(0)
	n.tick(200)
	assert n.state == .normal_operation
	n.hold(250, true)
	n.release()
	n.tick(300)
	assert n.state == .normal_operation, 'the release dropped a held network'
	n.hold(350, false)
	n.tick(400)
	assert n.state == .ready_sleep
	n.tick(800) // timeout_us without NM traffic
	assert n.state == .prepare_bus_sleep
	n.hold(850, true) // a request served on the way to sleep
	assert n.state == .repeat_message
	assert n.awake()
}

// a keep holds a network that is awake as it rises, on its way to sleep included, and never
// wakes one that is asleep
fn test_a_keep_holds_a_network_that_is_up_and_wakes_none() {
	mut n := Nm{
		cfg: timings()
	}
	n.keep(0, true)
	assert n.state == .bus_sleep, 'a keep woke the bus'
	n.on_rx(10) // woken by another node while the keep is asked: not kept
	n.tick(250)
	assert n.state == .ready_sleep
	n.keep(260, false)
	n.keep(270, true) // rises in network mode: kept
	assert n.state == .normal_operation
	n.keep(280, true)
	n.tick(900)
	assert n.state == .normal_operation, 'a kept network went towards sleep'
	n.keep(910, false)
	n.tick(920)
	assert n.state == .ready_sleep
	n.tick(1300)
	assert n.state == .prepare_bus_sleep
	n.keep(1310, true) // on its way to sleep, still awake: kept, and not as its waker
	assert n.state == .repeat_message
	assert !n.active_woke
	n.keep(1320, false)
	n.tick(1600)
	n.tick(2000)
	n.tick(2200)
	assert n.state == .bus_sleep
	n.keep(2210, true) // asleep: left there
	assert n.state == .bus_sleep
}

// the power demand is a requester of its own: a release or a hold dropping does not end it
fn test_a_demand_is_a_requester_of_its_own() {
	mut n := Nm{
		cfg: timings()
	}
	n.demand(0, true)
	assert n.state == .repeat_message
	assert n.active_woke
	n.tick(200)
	assert n.state == .normal_operation
	n.demand(210, true) // set again every pass: no new repeat_message
	assert n.state == .normal_operation
	n.hold(220, true)
	n.hold(230, false)
	n.release()
	n.tick(300)
	assert n.state == .normal_operation, 'a release or a hold dropped the demand'
	n.demand(350, false)
	n.tick(400)
	assert n.state == .ready_sleep
	n.tick(800)
	assert n.state == .prepare_bus_sleep
	n.demand(850, true)
	assert n.state == .repeat_message
}

// a wake is counted as the network leaves bus_sleep or prepare_bus_sleep, for a request or a frame,
// and its waker is this node, or the first node whose frame carries the active wake-up bit
fn test_wakes_are_counted_with_their_waker() {
	mut n := Nm{
		cfg: timings()
	}
	n.demand(0, true)
	assert n.wakes == 1 && n.woken_by(0x11) == waker_own | 0x11
	n.demand(10, false)
	n.tick(200)
	n.tick(600)
	n.tick(760)
	assert n.state == .bus_sleep && n.woken_by(0x11) == 0
	n.on_frame(800, Frame{ nid: 0x12, cbv: cbv_ready_to_sleep })
	assert n.wakes == 2 && n.woken_by(0x11) == 0, 'a frame without the bit named a waker'
	n.on_frame(810, Frame{ nid: 0x00, cbv: cbv_active_wakeup }) // node 0 is a waker, not none
	n.on_frame(820, Frame{ nid: 0x13, cbv: cbv_active_wakeup })
	assert n.wakes == 2 && n.woken_by(0x11) == waker_named | 0x00
	n.tick(1000)
	n.tick(1400)
	assert n.state == .prepare_bus_sleep
	n.keep(1410, true) // a keep returns the network to repeat_message: not a wake
	assert n.wakes == 2
	n.keep(1420, false)
	n.tick(1700)
	n.tick(2100)
	assert n.state == .prepare_bus_sleep
	n.request(2110) // a request in the sleep sequence is a wake
	assert n.wakes == 3 && n.woken_by(0x11) == waker_own | 0x11
}

// pass runs the machine every 10 µs from `from` up to and with `to`, the transmit queue taking a
// frame or not, and returns how many NM messages went out and when the machine reached bus_sleep (0:
// it did not)
fn pass(mut n Nm, from u64, to u64, room bool) (int, u64) {
	mut sent := 0
	mut asleep := u64(0)
	for now := from; now <= to; now += 10 {
		if n.advance(now, room) {
			sent++
		}
		if asleep == 0 && n.state == .bus_sleep {
			asleep = now
		}
	}
	return sent, asleep
}

// a transmit queue that takes nothing (alone on the bus, nobody acknowledges) stops no timer: the node
// sleeps the timeout and the grace time after its release, as it does with room in the queue, however long
// the queue had been full before — neither never, nor at once because its last message is long ago
fn test_a_full_transmit_queue_does_not_keep_the_node_awake() {
	for full_for in [u64(0), 100, 5000] {
		mut times := [2]u64{}
		for i, room in [true, false]! {
			mut n := Nm{
				cfg: timings()
			}
			n.request(0)
			pass(mut n, 0, 1000, true)
			assert n.state == .normal_operation
			released := 1000 + full_for
			sent, early := pass(mut n, 1010, released, room)
			assert n.state == .normal_operation && early == 0
			assert room || sent == 0
			n.release()
			_, times[i] = pass(mut n, released + 10, released + 2000, room)
			assert n.state == .bus_sleep, 'full for ${full_for}, room ${room}: ${n.state}'
			assert times[i] >= released + 300 + 150, 'full for ${full_for}, room ${room}: asleep at ${times[i]}, released at ${released}'
			assert times[i] <= released + 10 + 300 + 150, 'full for ${full_for}, room ${room}: asleep at ${times[i]}, released at ${released}'
		}
	}
}

// woken by a frame with a queue that takes nothing, a node nobody requests goes back to sleep: the
// repeat-message phase ends on its time too
fn test_a_full_transmit_queue_does_not_hold_the_repeat_phase() {
	mut n := Nm{
		cfg: timings()
	}
	n.on_rx(0)
	sent, asleep := pass(mut n, 0, 2000, false)
	assert sent == 0
	assert asleep == 200 + 300 + 150
}

// a due message waits for room and goes out once, then the cycle runs from there; one still waiting
// when the node stops sending is never sent
fn test_a_due_message_waits_for_room() {
	mut n := Nm{
		cfg: timings()
	}
	n.request(0)
	assert !n.advance(0, false)
	assert !n.advance(210, false) // repeat elapsed with nothing sent
	assert n.state == .normal_operation
	assert !n.advance(900, false)
	assert n.advance(910, true)
	assert !n.advance(910, true), 'one message, not one per cycle missed'
	assert !n.advance(1000, true)
	assert n.advance(1010, true)
	assert !n.advance(1110, false) // due again
	n.release()
	assert !n.advance(1120, false)
	assert n.state == .ready_sleep
	assert !n.advance(1130, true), 'a message sent after the release'
}
