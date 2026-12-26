module nm_can

// @verifies REQ-NM-002 REQ-NM-003 REQ-NM-004 REQ-NM-006 REQ-NM-008 REQ-NM-014

import comm.nm
import driver.can

// The push-model module under the bus owner's contract: on_peers gets routed rx frames,
// produce is drained for tx. Timings are µs-scale so the tests are instant.
const t_cycle = u64(100)
const t_timeout = u64(300)
const t_repeat = u64(200)
const t_wait = u64(150)

fn mk() NmModule {
	mut m := NmModule{}
	m.init(0x12, 0x512, 0, nm.Timings{
		msg_cycle_us:  t_cycle
		timeout_us:    t_timeout
		repeat_us:     t_repeat
		wait_sleep_us: t_wait
	})
	return m
}

fn peer_frame(id u32) can.Frame {
	mut f := can.Frame{}
	f.id = id
	f.len = 8
	f.data[0] = 0x07 // peer NID
	return f
}

// wake on local request -> announce on the bound tx id, active-wakeup bit set, then
// periodic every msg_cycle while requested (REQ-NM-004, REQ-NM-008).
fn test_request_announces_and_cycles() {
	mut m := mk()
	mut f := can.Frame{}
	assert !m.produce(0, true, mut f) // asleep, silent
	m.request(1000)
	assert m.produce(1000, true, mut f) // announce immediately on wake
	assert f.id == 0x512
	assert f.len == 8
	assert f.data[0] == 0x12 // our NID
	assert f.data[1] & nm.cbv_active_wakeup != 0 // we woke the bus
	assert !m.produce(1000 + t_cycle / 2, true, mut f) // not due yet
	assert m.produce(1000 + t_cycle, true, mut f) // one per cycle
}

// released + silent bus -> ready_sleep -> timeout -> prepare -> bus_sleep, transmitting
// nothing on the way down (REQ-NM-002, REQ-NM-006).
fn test_release_then_timeout_sleeps_silently() {
	mut m := mk()
	mut f := can.Frame{}
	m.request(0)
	assert m.produce(0, true, mut f)
	m.release()
	// the wake-announce (repeat_message) phase completes even when already released —
	// its remaining transmissions are legitimate; drive through it cycle by cycle.
	m.produce(t_cycle, true, mut f)
	m.produce(t_repeat, true, mut f) // final repeat tx + transition (last activity = t_repeat)
	assert !m.produce(t_repeat + t_cycle, true, mut f) // ready_sleep: silent
	assert m.state() == .ready_sleep
	assert !m.produce(t_repeat + t_timeout, true, mut f) // timeout since the last activity
	assert m.state() == .prepare_bus_sleep
	assert !m.produce(t_repeat + t_timeout + t_wait, true, mut f)
	assert m.state() == .bus_sleep
}

// a channel that takes no frame (alone on the bus, its transmit queue full) keeps nothing awake: the
// owner calls produce every pass, and the released node sleeps with its last frame unsent (REQ-NM-014)
fn test_a_channel_without_room_does_not_keep_the_node_awake() {
	mut m := mk()
	mut f := can.Frame{}
	m.request(0)
	mut now := u64(0)
	for now < 10 * t_timeout {
		assert !m.produce(now, false, mut f)
		now += t_cycle / 4
	}
	assert m.state() == .normal_operation
	m.release()
	released := now
	for now <= released + t_timeout + t_wait {
		assert !m.produce(now, false, mut f)
		now += t_cycle / 4
	}
	assert m.state() == .bus_sleep
	assert !m.produce(now, true, mut f), 'a frame from a sleeping node'
}

// peer NM traffic keeps a released node awake (REQ-NM-003); our own echo does not.
fn test_peer_traffic_holds_awake_echo_does_not() {
	mut m := mk()
	mut f := can.Frame{}
	m.request(0)
	assert m.produce(0, true, mut f)
	m.release()
	m.produce(t_cycle, true, mut f)
	m.produce(t_repeat, true, mut f) // finish the announce phase -> ready_sleep
	mut now := t_repeat
	for _ in 0 .. 10 { // keep feeding peer frames well past the timeout
		now += t_timeout / 2
		m.on_peers(now, peer_frame(0x507))
		assert !m.produce(now, true, mut f)
		assert m.state() == .ready_sleep // held awake by the peer
	}
	// our own tx id must NOT count as peer activity
	now += t_timeout / 2
	m.on_peers(now, peer_frame(0x512))
	now += t_timeout
	assert !m.produce(now, true, mut f)
	assert m.state() == .prepare_bus_sleep // echo ignored -> timed out
}

// requesters names this node while it requests the network, beside the remote nodes
fn test_requesters_name_this_node_while_it_requests() {
	mut m := mk()
	m.on_peers(0, peer_frame(0x507))
	assert m.requesters(0) == u64(1) << 0x07
	m.request(0)
	assert m.requesters(0) == u64(1) << 0x07 | u64(1) << 0x12
	m.release()
	m.hold(0, true)
	assert m.requesters(0) & (u64(1) << 0x12) != 0, 'a hold'
	m.hold(0, false)
	assert m.requesters(0) == u64(1) << 0x07
	mut anon := NmModule{}
	anon.init(0, 0x500, 0, nm.Timings{
		msg_cycle_us:  t_cycle
		timeout_us:    t_timeout
		repeat_us:     t_repeat
		wait_sleep_us: t_wait
	})
	anon.request(0)
	assert anon.requesters(0) == 0, 'no own bit without a node id'
}

// a peer frame wakes a sleeping node passively: it announces WITHOUT active-wakeup (REQ-NM-004).
fn test_passive_wake() {
	mut m := mk()
	mut f := can.Frame{}
	m.on_peers(5000, peer_frame(0x507))
	assert m.state() == .repeat_message
	assert m.produce(5000, true, mut f)
	assert f.data[1] & nm.cbv_active_wakeup == 0 // woken by the bus, not by us
	n, by := m.wakes()
	assert n == 1 && by == 0 // the peer's frame did not carry the active wake-up bit
}

// the wakes and their waker, this node's id when it woke the network
fn test_wakes_name_their_waker() {
	mut m := mk()
	m.request(0)
	n, by := m.wakes()
	assert n == 1 && by == nm.waker_own | 0x12
}

// the power demand wakes the module and, dropped, lets it go to ready_sleep
// a keep holds a network that is up and wakes none
fn test_keep_holds_a_network_that_is_up() {
	mut m := mk()
	mut f := can.Frame{}
	m.keep(0, true)
	assert !m.awake()
	m.keep(0, false)
	m.demand(0, true)
	m.produce(t_repeat, true, mut f)
	m.keep(t_repeat, true)
	m.demand(t_repeat + t_cycle, false)
	m.produce(t_repeat + t_cycle, true, mut f)
	assert m.state() == .normal_operation
	m.keep(t_repeat + 2 * t_cycle, false)
	m.produce(t_repeat + 2 * t_cycle, true, mut f)
	assert m.state() == .ready_sleep
}

fn test_demand_wakes_and_releases() {
	mut m := mk()
	mut f := can.Frame{}
	m.demand(0, true)
	assert m.produce(0, true, mut f)
	m.produce(t_cycle, true, mut f)
	m.produce(t_repeat, true, mut f)
	assert m.state() == .normal_operation
	m.demand(t_repeat + t_cycle, false)
	m.produce(t_repeat + t_cycle, true, mut f)
	assert m.state() == .ready_sleep
}
