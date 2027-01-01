module power

// @verifies SYS-REQ-PWR-002 SYS-REQ-PWR-003 SYS-REQ-PWR-004 SYS-REQ-PWR-027

const t = Timing{
	comfort_ms:   60000
	after_run_ms: 5000
}

const charging = u32(1)

// every sender heard, nothing requested
const h = Inputs{
	access_heard: true
	start_heard:  true
}

fn started(now u32) Master {
	mut m := Master{}
	m.step(now, h, t)
	return m
}

// SYS-REQ-PWR-004 and 012: power-on is ParkedAwake in the after-run, then ParkedSleep.
fn test_power_on_is_the_after_run_then_parked_sleep() {
	mut m := Master{}
	assert m.step(1000, h, t) == .parked_awake
	assert m.after_run
	assert m.step(5999, h, t) == .parked_awake
	assert m.step(6000, h, t) == .parked_sleep
	assert !m.after_run
	assert m.step(100000, h, t) == .parked_sleep
}

// counts held before a reset are not requests
fn test_counts_at_power_on_are_not_requests() {
	mut m := Master{}
	inp := Inputs{
		...h
		unlocks: 7
		starts:  3
	}
	assert m.step(0, inp, t) == .parked_awake
	assert m.step(20, inp, t) == .parked_awake
}

fn test_a_reason_at_power_on_holds_parked_awake() {
	mut m := Master{}
	assert m.step(0, Inputs{ ...h, reasons: charging }, t) == .parked_awake
	assert !m.after_run
	assert m.step(100000, Inputs{ ...h, reasons: charging }, t) == .parked_awake
	// the reason ends: the after-run, then ParkedSleep
	assert m.step(100020, h, t) == .parked_awake
	assert m.after_run
	assert m.step(105020, h, t) == .parked_sleep
}

fn test_a_reason_wakes_parked_sleep_and_the_after_run_follows_it() {
	mut m := started(0)
	m.step(5000, h, t)
	assert m.mode == .parked_sleep
	assert m.step(9000, Inputs{ ...h, reasons: charging }, t) == .parked_awake
	assert m.step(9020, Inputs{ ...h, reasons: charging }, t) == .parked_awake
	assert !m.after_run
	assert m.step(9040, h, t) == .parked_awake
	assert m.after_run
	// the after-run does not start again when it ends
	assert m.step(14040, h, t) == .parked_sleep
}

fn test_a_reason_during_the_after_run_cancels_it() {
	mut m := started(0)
	assert m.step(4000, Inputs{ ...h, reasons: charging }, t) == .parked_awake
	assert !m.after_run
	assert m.step(20000, h, t) == .parked_awake
	assert m.after_run
	assert m.step(24999, h, t) == .parked_awake
	assert m.step(25000, h, t) == .parked_sleep
}

// the transitions table, a row each
fn test_unlock_from_parked_sleep_and_parked_awake_is_comfort() {
	mut m := started(0)
	assert m.step(20, Inputs{ ...h, unlocks: 1 }, t) == .comfort
	m = started(0)
	m.step(5000, h, t)
	assert m.mode == .parked_sleep
	assert m.step(9000, Inputs{ ...h, unlocks: 1 }, t) == .comfort
}

fn test_start_drive_standstill_and_ignition_off() {
	mut m := started(0)
	m.step(20, Inputs{ ...h, unlocks: 1 }, t)
	assert m.step(40, Inputs{ ...h, unlocks: 1, starts: 1 }, t) == .ignition
	assert m.step(60, Inputs{ ...h, unlocks: 1, starts: 1, moving: true }, t) == .driving
	// a start press and a lock while driving are ignored
	assert m.step(80, Inputs{ ...h, unlocks: 1, starts: 2, locks: 1, moving: true }, t) == .driving
	assert m.step(100, Inputs{ ...h, unlocks: 1, starts: 2, locks: 1 }, t) == .ignition
	// a lock in Ignition is ignored; a start press is ignition off
	assert m.step(120, Inputs{ ...h, unlocks: 1, starts: 2, locks: 2 }, t) == .ignition
	assert m.step(140, Inputs{ ...h, unlocks: 1, starts: 3, locks: 2 }, t) == .comfort
}

fn test_a_start_press_outside_comfort_and_ignition_is_ignored() {
	mut m := started(0)
	assert m.step(20, Inputs{ ...h, starts: 1 }, t) == .parked_awake
	m.step(5000, Inputs{ ...h, starts: 1 }, t)
	assert m.step(9000, Inputs{ ...h, starts: 2 }, t) == .parked_sleep
}

fn test_lock_ends_comfort_with_the_after_run() {
	mut m := started(0)
	m.step(20, Inputs{ ...h, unlocks: 1 }, t)
	assert m.step(40, Inputs{ ...h, unlocks: 1, locks: 1 }, t) == .parked_awake
	assert m.after_run
	assert m.step(5040, Inputs{ ...h, unlocks: 1, locks: 1 }, t) == .parked_sleep
}

// a reason that lasts past Comfort keeps ParkedAwake after the lock; the after-run follows it
fn test_lock_keeps_a_held_reason() {
	mut m := started(0)
	m.step(20, Inputs{ ...h, unlocks: 1, reasons: charging }, t)
	assert m.step(40, Inputs{ ...h, unlocks: 1, locks: 1, reasons: charging }, t) == .parked_awake
	assert !m.after_run
	assert m.step(60000, Inputs{ ...h, unlocks: 1, locks: 1, reasons: charging }, t) == .parked_awake
	assert m.step(60020, Inputs{ ...h, unlocks: 1, locks: 1 }, t) == .parked_awake
	assert m.after_run
	assert m.step(65020, Inputs{ ...h, unlocks: 1, locks: 1 }, t) == .parked_sleep
}

fn test_the_comfort_time_ends_comfort_and_an_unlock_restarts_it() {
	mut m := started(0)
	m.step(20, Inputs{ ...h, unlocks: 1 }, t)
	assert m.step(30000, Inputs{ ...h, unlocks: 2 }, t) == .comfort
	assert m.step(89999, Inputs{ ...h, unlocks: 2 }, t) == .comfort
	assert m.step(90000, Inputs{ ...h, unlocks: 2 }, t) == .parked_awake
	assert m.after_run
}

fn test_the_clock_wraps() {
	start := u32(0xFFFF_F000)
	mut m := started(start)
	assert m.step(start + 4999, h, t) == .parked_awake
	assert m.step(start + 5000, h, t) == .parked_sleep
}

// a sender first heard after the master started: its count is where counting starts
fn test_a_count_first_heard_is_not_a_request() {
	mut m := Master{}
	m.step(20, Inputs{}, t)
	assert m.step(100, Inputs{ unlocks: 7, access_heard: true, starts: 3, start_heard: true }, t) == .parked_awake
	assert m.step(120, Inputs{ ...h, unlocks: 8, starts: 3 }, t) == .comfort
}

// a sender that resets counts from 0 again: the 0 is not a request, its next press is
fn test_a_count_back_to_0_is_not_a_request() {
	mut m := started(0)
	m.step(20, Inputs{ ...h, unlocks: 1 }, t)
	m.step(40, Inputs{ ...h, unlocks: 1, locks: 1 }, t)
	assert m.step(60, Inputs{ ...h, unlocks: 0, locks: 1 }, t) == .parked_awake
	assert m.step(80, Inputs{ ...h, unlocks: 1, locks: 1 }, t) == .comfort
}

// the access node's frame stops while its network sleeps: not heard, its count read as 0, which is
// what a receive timeout publishes. The count that ends the silence is held against the last one
// heard.
fn test_a_silence_keeps_the_last_count() {
	mut m := Master{}
	m.step(0, Inputs{ ...h, unlocks: 4 }, t)
	m.step(5000, Inputs{ ...h, unlocks: 4 }, t)
	assert m.mode == .parked_sleep
	// the sender returns with the count it had: no request
	m.step(9000, Inputs{ start_heard: true }, t)
	assert m.step(9500, Inputs{ ...h, unlocks: 4 }, t) == .parked_sleep
	// the unlock that wakes the car is the first count heard after the silence
	m.step(20000, Inputs{ start_heard: true }, t)
	assert m.step(20500, Inputs{ ...h, unlocks: 5 }, t) == .comfort
}

// a start press made while the start node is not heard (its network asleep) does not start the car
// when the node is heard again; the next press does
fn test_a_start_press_made_in_a_silence_is_not_held() {
	mut m := Master{}
	m.step(0, Inputs{ ...h, starts: 3 }, t)
	m.step(5000, Inputs{ ...h, starts: 3 }, t)
	assert m.mode == .parked_sleep
	m.step(9000, Inputs{ access_heard: true }, t)
	assert m.step(9500, Inputs{ access_heard: true, unlocks: 1 }, t) == .comfort
	assert m.step(9600, Inputs{ ...h, unlocks: 1, starts: 4 }, t) == .comfort
	assert m.step(9620, Inputs{ ...h, unlocks: 1, starts: 5 }, t) == .ignition
}

fn test_a_lock_and_an_unlock_in_one_step_are_a_lock() {
	mut m := started(0)
	assert m.step(20, Inputs{ ...h, unlocks: 1, locks: 1 }, t) == .parked_awake
	m.step(40, Inputs{ ...h, unlocks: 2, locks: 1 }, t)
	assert m.step(60, Inputs{ ...h, unlocks: 3, locks: 2 }, t) == .parked_awake
}

// a start press as the car begins to move is ignored, as in Driving
fn test_a_start_press_while_moving_is_driving() {
	mut m := started(0)
	m.step(20, Inputs{ ...h, unlocks: 1 }, t)
	m.step(40, Inputs{ ...h, unlocks: 1, starts: 1 }, t)
	assert m.step(60, Inputs{ ...h, unlocks: 1, starts: 2, moving: true }, t) == .driving
}

// an unlock on the activation the comfort time ends restarts it
fn test_an_unlock_as_the_comfort_time_ends_restarts_it() {
	mut m := started(0)
	m.step(20, Inputs{ ...h, unlocks: 1 }, t)
	assert m.step(60020, Inputs{ ...h, unlocks: 2 }, t) == .comfort
	assert m.step(120019, Inputs{ ...h, unlocks: 2 }, t) == .comfort
	assert m.step(120020, Inputs{ ...h, unlocks: 2 }, t) == .parked_awake
}

// table B: a participant requests its network by the mode it receives, and by its role
fn test_a_role_requests_its_network_by_the_mode() {
	for v in u32(0) .. 6 {
		assert Role.powertrain.needs(v) == (v == 3 || v == 4), v.str()
		assert Role.access.needs(v) == (v >= 2 && v <= 4), v.str()
		assert !Role.charging.needs(v)
	}
}

// Q7: a receiver requests by the power-mode frame only while it is current; past its deadline the
// mode is kept for the node's functions and requests nothing, and the next frame requests again
fn test_a_receiver_keeps_the_mode_and_stops_requesting_past_its_deadline() {
	mut r := Received{}
	assert !r.requests(.access) && !r.requests(.powertrain) && r.word == 0
	r.take(0, false) // never received: a deadline before any frame
	assert !r.requests(.access) && r.word == 0
	r.take(word(.comfort, 0), true)
	assert r.requests(.access) && !r.requests(.powertrain)
	r.take(0, false) // past the deadline the published value is 0
	assert !r.requests(.access) && r.word == word(.comfort, 0)
	r.take(word(.driving, 0), true)
	assert r.requests(.powertrain) && r.requests(.access)
	r.take(word(.parked_awake, charging), true)
	assert r.requests(.charging)
	r.take(0, false)
	assert !r.requests(.charging) && Role.charging.needs(r.word)
}

// the mode frame carries the reasons beside the mode: the charging node requests by its reason,
// and a role that requests by the mode reads the mode alone
fn test_the_mode_frame_carries_the_reasons() {
	v := word(.parked_awake, charging)
	assert v == 0x101 && mode_of(v) == 1
	assert Role.charging.needs(v) && !Role.powertrain.needs(v) && !Role.access.needs(v)
	assert Role.powertrain.needs(word(.driving, 0)) && !Role.charging.needs(word(.driving, 0))
}

const nets = Nets{
	every:    3
	charging: 1
	wake_ms:  1000
}

// one step and what the master then asks of its networks
fn ask(mut m Master, now u32, inp Inputs) Demand {
	m.step(now, inp, t)
	return m.demand(now, inp.reasons, nets)
}

// SYS-REQ-PWR-004: the after-run that follows power-on requests every network; ParkedSleep none
fn test_power_on_requests_every_network_until_parked_sleep() {
	mut m := Master{}
	assert ask(mut m, 0, h) == Demand{
		request: 3
	}
	assert ask(mut m, 4999, h) == Demand{
		request: 3
	}
	assert ask(mut m, 5000, h) == Demand{}
}

// a reason held at power-on leaves no after-run: every network is still requested, for the wake time
fn test_power_on_with_a_reason_held_wakes_every_network_once() {
	mut m := Master{}
	assert ask(mut m, 0, Inputs{ ...h, reasons: charging }) == Demand{
		request: 3
	}
	assert ask(mut m, 999, Inputs{ ...h, reasons: charging }) == Demand{
		request: 3
	}
	assert ask(mut m, 1000, Inputs{ ...h, reasons: charging }) == Demand{}
	// a reason that begins as that time ends has its own network alone
	m = Master{}
	ask(mut m, 0, h)
	assert ask(mut m, 1000, Inputs{ ...h, reasons: charging }) == Demand{
		request: 1
	}
}

// table B and SYS-REQ-PWR-012: every network from Comfort to Driving; the after-run that follows
// keeps what is awake and wakes nothing
fn test_the_mode_requests_every_network_and_its_after_run_keeps_them() {
	mut m := Master{}
	ask(mut m, 0, h)
	assert ask(mut m, 5000, h) == Demand{}
	assert ask(mut m, 5020, Inputs{ ...h, unlocks: 1 }) == Demand{
		request: 3
	}
	assert ask(mut m, 5040, Inputs{ ...h, unlocks: 1, starts: 1 }) == Demand{
		request: 3
	}
	m.step(5060, Inputs{ ...h, unlocks: 1, starts: 2 }, t)
	assert ask(mut m, 5080, Inputs{ ...h, unlocks: 1, starts: 2, locks: 1 }) == Demand{
		keep: 3
	}
	assert ask(mut m, 10079, Inputs{ ...h, unlocks: 1, starts: 2, locks: 1 }) == Demand{
		keep: 3
	}
	assert ask(mut m, 10080, Inputs{ ...h, unlocks: 1, starts: 2, locks: 1 }) == Demand{}
}

// table C and SYS-REQ-PWR-011: a reason's own node requests its network; the master requests it
// only for the wake time from the reason's start, then nothing until the after-run
fn test_a_reason_has_its_network_woken_then_left_to_its_node() {
	mut m := Master{}
	ask(mut m, 0, h)
	ask(mut m, 5000, h)
	assert ask(mut m, 9000, Inputs{ ...h, reasons: charging }) == Demand{
		request: 1
	}
	assert ask(mut m, 9999, Inputs{ ...h, reasons: charging }) == Demand{
		request: 1
	}
	assert ask(mut m, 10000, Inputs{ ...h, reasons: charging }) == Demand{}
	assert ask(mut m, 90000, Inputs{ ...h, reasons: charging }) == Demand{}
	assert ask(mut m, 90020, h) == Demand{
		keep: 3
	}
	assert ask(mut m, 95020, h) == Demand{}
}

// table C: the remote and diagnostics reasons hold ParkedAwake, and their own node (the connected
// unit; the master's diagnostic hold) keeps the network up, so the master requests nothing for them until the after-run
fn test_a_reason_its_own_node_holds_is_given_no_request() {
	for r in [reason_remote, reason_diagnostics] {
		mut m := Master{}
		ask(mut m, 0, h)
		ask(mut m, 5000, h)
		assert m.mode == .parked_sleep
		held := Inputs{
			...h
			reasons: r
		}
		assert ask(mut m, 9000, held) == Demand{}
		assert m.mode == .parked_awake
		assert ask(mut m, 60000, held) == Demand{}
		assert !Role.charging.needs(word(.parked_awake, r))
		assert ask(mut m, 60020, h) == Demand{
			keep: 3
		}
		assert ask(mut m, 65020, h) == Demand{}
		assert m.mode == .parked_sleep
	}
}

// the stand-in's value: count `n` in bits 8..31, the request in bits 0..7
fn bench(n u32, r Bench) u32 {
	return n << 8 | u32(r)
}

fn test_the_stand_in_drives_the_daily_cycle() {
	mut s := StandIn{}
	mut m := Master{}
	assert m.step(0, s.take(0), t) == .parked_awake
	assert m.step(5000, s.take(0), t) == .parked_sleep
	assert m.step(5020, s.take(bench(1, .open)), t) == .comfort
	assert m.step(5040, s.take(bench(2, .push)), t) == .ignition
	assert m.step(5060, s.take(bench(3, .move)), t) == .driving
	assert m.step(5080, s.take(bench(4, .stop)), t) == .ignition
	assert m.step(5100, s.take(bench(5, .push)), t) == .comfort
	assert m.step(5120, s.take(bench(6, .lock)), t) == .parked_awake
	assert m.step(10120, s.take(bench(6, .lock)), t) == .parked_sleep
}

fn test_a_stand_in_frame_sent_twice_is_one_request() {
	mut s := StandIn{}
	mut m := started(0)
	assert m.step(20, s.take(bench(9, .open)), t) == .comfort
	// the same frame again is no second start press, whatever its request says
	assert m.step(40, s.take(bench(9, .push)), t) == .comfort
	assert s.starts == 0
}

fn test_the_stand_in_takes_no_request_from_count_0_or_an_unknown_one() {
	mut s := StandIn{}
	assert s.take(u32(Bench.open)).unlocks == 0
	assert s.take(bench(1, .open) + 200).unlocks == 0
	// the unknown request used its count
	assert s.take(bench(1, .open)).unlocks == 0
	assert s.take(bench(2, .open)).unlocks == 1
}

fn test_the_stand_in_plug_is_the_charging_reason_until_pulled() {
	mut s := StandIn{}
	mut m := started(0)
	m.step(5000, s.take(0), t)
	assert m.step(5020, s.take(bench(1, .plug)), t) == .parked_awake
	assert m.step(900000, s.take(bench(1, .plug)), t) == .parked_awake
	assert m.step(900020, s.take(bench(2, .pull)), t) == .parked_awake
	assert m.step(905020, s.take(bench(2, .pull)), t) == .parked_sleep
}

// the button's value: count `n` in bits 8..31, the press in bits 0..7
fn press(n u32, p Press) u32 {
	return n << 8 | u32(p)
}

// the request the button gives, 0 for none
fn next_of(mut b Button, v u32, m Mode) u32 {
	r := b.next(v, m) or { return 0 }
	return u32(r)
}

// one activation of the master FB: the button's request to the stand-in, then the step
fn fb_step(mut m Master, mut s StandIn, mut b Button, now u32, v u32) Mode {
	if r := b.next(v, m.mode) {
		s.request(u32(r))
	}
	return m.step(now, s.take(0), t)
}

fn test_start_and_stop_move_the_mode_one_transition_a_step() {
	mut s := StandIn{}
	mut b := Button{}
	mut m := Master{}
	assert fb_step(mut m, mut s, mut b, 0, 0) == .parked_awake
	assert fb_step(mut m, mut s, mut b, 5000, 0) == .parked_sleep
	assert fb_step(mut m, mut s, mut b, 5020, press(1, .start)) == .comfort
	assert fb_step(mut m, mut s, mut b, 5040, press(1, .start)) == .ignition
	assert fb_step(mut m, mut s, mut b, 5060, press(1, .start)) == .ignition
	assert s.unlocks == 1 && s.starts == 1 && b.want == 0
	assert fb_step(mut m, mut s, mut b, 5080, press(2, .stop)) == .comfort
	assert fb_step(mut m, mut s, mut b, 5100, press(2, .stop)) == .parked_awake
	assert fb_step(mut m, mut s, mut b, 10100, press(2, .stop)) == .parked_sleep
	assert s.starts == 2 && s.locks == 1 && b.want == 0
}

fn test_a_press_is_a_new_count_and_ends_where_its_mode_is() {
	mut b := Button{}
	assert next_of(mut b, u32(Press.start), .parked_sleep) == 0
	assert next_of(mut b, press(1, .start), .ignition) == 0
	// reached, so the same count asks nothing again
	assert next_of(mut b, press(1, .start), .parked_sleep) == 0
	assert next_of(mut b, press(2, .start), .parked_awake) == u32(Bench.open)
	assert next_of(mut b, press(3, .stop), .parked_sleep) == 0
	assert next_of(mut b, press(4, .start), .driving) == 0
}

fn test_stop_while_driving_is_dropped() {
	mut b := Button{}
	assert next_of(mut b, press(1, .stop), .driving) == 0
	assert next_of(mut b, press(1, .stop), .ignition) == 0
}

fn test_a_later_press_replaces_the_one_under_way() {
	mut b := Button{}
	assert next_of(mut b, press(1, .start), .parked_sleep) == u32(Bench.open)
	assert next_of(mut b, press(2, .stop), .comfort) == u32(Bench.lock)
	assert next_of(mut b, press(2, .stop), .parked_awake) == 0
}

// a wake this node made is named by the master's demand and the reasons it holds
// (SYS-REQ-PWR-018)
fn test_an_own_wake_is_named_by_the_demand_and_the_reasons() {
	mut m := Master{}
	m.step(0, Inputs{}, t)
	m.demand(0, 0, nets)
	assert m.own_source(true, 0) == .power_on
	assert m.own_source(false, 0) == .node // the shell's request in the power-on window
	m.demand(2000, 0, nets) // past the wake time
	assert m.own_source(true, reason_charging) == .charging
	assert m.own_source(true, reason_charging | reason_diagnostics) == .charging
	assert m.own_source(false, reason_charging) == .node // a network the charging reason does not request
	assert m.own_source(false, reason_charging | reason_diagnostics) == .diagnostics
	assert m.own_source(true, reason_remote) == .node
	m.mode = .comfort
	assert m.own_source(true, reason_charging) == .access
}

fn own(c u32, s Source) WakeSeen {
	return WakeSeen{c, waker_own | 0x11, s}
}

// seen is the master's networks, the rest left zero
fn seen(a ...WakeSeen) [4]WakeSeen {
	mut r := [4]WakeSeen{}
	for i, x in a {
		r[i] = x
	}
	return r
}

fn named(c u32, nid u32) WakeSeen {
	return WakeSeen{c, waker_named | nid, .node}
}

// a wake is recorded once no count moves and its waker is named: wakes read in two activations
// are one record, another node's is remote or network by its waker (SYS-REQ-PWR-018)
fn test_the_taker_records_a_wake_once_it_is_whole() {
	mut w := WakeTaker{}
	w.take(0, seen(own(0, .node), own(0, .node)), 0x14)
	assert w.log.word == 0
	w.take(20, seen(own(0, .access), own(1, .access)), 0x14) // canfd_net's count read before can_net's moved
	w.take(40, seen(own(1, .access), own(1, .access)), 0x14)
	assert w.log.word == 0
	w.take(60, seen(own(1, .access), own(1, .access)), 0x14)
	assert w.log.word == u64(0x3211) << 48
	w.take(80, seen(named(2, 0x14), own(1, .node)), 0x14)
	w.take(100, seen(named(2, 0x14), own(1, .node)), 0x14)
	assert w.log.word >> 48 == 0x1314
	w.take(120, seen(named(3, 0x00), own(1, .node)), 0x14)
	w.take(140, seen(named(3, 0x00), own(1, .node)), 0x14)
	assert w.log.word >> 48 == 0x1700 // NM node 0 is not the connected unit
}

// a wake waits for an NM frame to name its waker, and is recorded with none once it has waited
// an NM message cycle
fn test_the_taker_waits_for_the_waker() {
	mut w := WakeTaker{}
	w.take(0, seen(WakeSeen{1, 0, .node}), 0x14)
	w.take(20, seen(WakeSeen{1, 0, .node}), 0x14)
	assert w.log.word == 0
	w.take(40, seen(named(1, 0x14)), 0x14) // the active waker's frame came after the one that woke it
	assert w.log.word >> 48 == 0x1314
	w.take(60, seen(WakeSeen{2, 0, .node}), 0x14)
	w.take(60 + waker_wait_ms - 20, seen(WakeSeen{2, 0, .node}), 0x14)
	assert w.log.word >> 48 == 0x1314
	w.take(60 + waker_wait_ms, seen(WakeSeen{2, 0, .node}), 0x14)
	assert w.log.word >> 48 == 0x1700
}

// wakes are recorded in the order they were seen, one record per waker and source
fn test_the_taker_keeps_the_order_and_splits_by_source() {
	mut w := WakeTaker{}
	w.take(0, seen(WakeSeen{0, 0, .node}, WakeSeen{1, 0, .node}), 0x14) // canfd_net woke first
	w.take(20, seen(WakeSeen{1, 0, .node}, WakeSeen{1, 0, .node}), 0x14)
	w.take(40, seen(named(1, 0x14), named(1, 0x13)), 0x14)
	assert w.log.word >> 32 == 0x1314_2713 // can_net's, newest, then canfd_net's
	w.take(60, seen(own(2, .charging), own(2, .node)), 0x14)
	w.take(80, seen(own(2, .charging), own(2, .node)), 0x14)
	assert w.log.word >> 32 == 0x2811_1611
}

// the log keeps the last four wakes, newest first (SYS-REQ-PWR-019)
fn test_the_wake_log_keeps_the_last_four() {
	mut l := WakeLog{}
	l.note(3, .power_on, 0x11)
	assert l.word == u64(0x3111) << 48
	l.note(1, .remote, 0x14)
	l.note(2, .network, 0)
	l.note(1, .diagnostics, 0x11)
	assert l.word == 0x1511_2700_1314_3111
	l.note(3, .access, 0x11)
	assert l.word == 0x3211_1511_2700_1314
}

// only a parked mode is ready for diagnostics that change a node (SYS-REQ-PWR-026)
fn test_only_a_parked_mode_is_ready() {
	assert ready(.parked_sleep) && ready(.parked_awake)
	assert !ready(.comfort) && !ready(.ignition) && !ready(.driving)
}

// a receiver's: by the last mode it received, which a silent master does not change, and parked before any
fn test_a_receiver_is_ready_by_the_last_mode_received() {
	mut r := Received{}
	assert r.ready()
	r.take(0, false)
	assert r.ready(), 'a deadline passed before any frame'
	for m in [Mode.comfort, .ignition, .driving] {
		r.take(word(m, charging), true)
		assert !r.ready(), '${m}'
		r.take(0, false)
		assert !r.ready(), '${m}, then silence'
	}
	for m in [Mode.parked_awake, .parked_sleep] {
		r.take(word(m, charging), true)
		assert r.ready(), '${m}'
	}
	r.take(5, true)
	assert !r.ready(), 'a value that is no mode'
}

// system_full's NM timings on every network: 200 + 3000 + 150 ms, a bound of 4350 ms
const nm_sleep = [u32(3350), 3350, 3350, 3350]!

fn test_the_keepers_are_named_past_the_bound_after_the_release() {
	mut k := Keepers{}
	stuck := [u64(1) << 63, u64(1) << 0x13, 0, 0]!
	k.note(0, 3, stuck, nm_sleep) // both asked of
	k.note(20, 0, stuck, nm_sleep) // released: the bound counts from here
	k.note(4369, 0, stuck, nm_sleep)
	assert k.named == [u64(0), 0, 0, 0]!, 'within the bound nobody is named'
	k.note(4370, 0, stuck, nm_sleep)
	assert k.named == stuck
	k.note(4390, 0, [u64(1) << 63 | u64(1) << 0x12, u64(1) << 0x13, 0, 0]!, nm_sleep)
	assert k.named[0] == u64(1) << 63 | u64(1) << 0x12, 'a node that joins while the network is requested'
	// can_net asked of again: its names stay, nothing more is added; canfd_net is still judged
	k.note(5000, 1, [u64(1), u64(1) << 0x13 | 1, 0, 0]!, nm_sleep)
	assert k.named[0] == u64(1) << 63 | u64(1) << 0x12
	assert k.named[1] == u64(1) << 0x13 | 1
	// the next judgment of can_net starts afresh: its names stay while somebody requests it
	k.note(5020, 0, [u64(1), 0, 0, 0]!, nm_sleep)
	k.note(5040, 0, [u64(1), 0, 0, 0]!, nm_sleep)
	assert k.named[0] == u64(1) << 63 | u64(1) << 0x12
	k.note(5060, 0, [u64(0), 0, 0, 0]!, nm_sleep)
	assert k.named[0] == 0, 'a judgment that ends within the bound names nobody'
}

fn test_a_node_that_wakes_the_network_within_the_bound_after_it_was_let_go_is_not_named() {
	mut k := Keepers{}
	k.note(0, 1, [u64(1) << 0x12, 0, 0, 0]!, nm_sleep)
	k.note(20, 0, [u64(1) << 0x12, 0, 0, 0]!, nm_sleep)
	k.note(1000, 0, [u64(0), 0, 0, 0]!, nm_sleep) // everybody let go: the network sleeps
	k.note(4000, 0, [u64(1) << 63, 0, 0, 0]!, nm_sleep) // a node wakes it afresh
	k.note(4380, 0, [u64(1) << 63, 0, 0, 0]!, nm_sleep)
	assert k.named[0] == 0
}

fn test_a_node_that_wakes_the_network_after_the_judgment_is_not_named() {
	mut k := Keepers{}
	k.note(0, 1, [u64(0), 0, 0, 0]!, nm_sleep)
	k.note(20, 0, [u64(1) << 63, 0, 0, 0]!, nm_sleep)
	k.note(4370, 0, [u64(1) << 63, 0, 0, 0]!, nm_sleep)
	k.note(4390, 0, [u64(0), 0, 0, 0]!, nm_sleep) // the stuck node let go and the network slept
	k.note(90000, 0, [u64(1) << 0x13, 0, 0, 0]!, nm_sleep) // a node wakes it the next morning
	assert k.named[0] == u64(1) << 63
}

fn test_a_network_held_for_a_reason_is_not_judged() {
	mut k := Keepers{}
	held := [u64(1) << 0x12, u64(1) << 0x13, 0, 0]!
	k.note(0, 3, held, nm_sleep)
	k.note(20, 1, held, nm_sleep) // the charging reason holds can_net
	k.note(60000, 1, held, nm_sleep)
	assert k.named[0] == 0, "the reason's node holds its network"
	assert k.named[1] == u64(1) << 0x13, 'canfd_net, held by no reason, is judged'
	k.note(60020, 0, held, nm_sleep) // the reason ends
	k.note(64369, 0, held, nm_sleep)
	assert k.named[0] == 0, 'the bound counts from the reason'
	k.note(64370, 0, held, nm_sleep)
	assert k.named[0] == u64(1) << 0x12
}

fn test_each_network_is_judged_by_its_own_bound() {
	mut k := Keepers{}
	heard := [u64(1) << 0x12, u64(1) << 0x13, 0, 0]!
	bounds := [u32(3350), 1350, 0, 0]!
	k.note(0, 3, heard, bounds)
	k.note(20, 0, heard, bounds)
	k.note(2370, 0, heard, bounds)
	assert k.named[0] == 0, 'can_net within its 4350 ms'
	assert k.named[1] == u64(1) << 0x13, 'canfd_net past its 2350 ms'
	k.note(4370, 0, heard, bounds)
	assert k.named[0] == u64(1) << 0x12
}

// SYS-REQ-PWR-004 and Q15: a reset with the car in use keeps its mode; a parked one, or nothing
// kept (a power-on), is power-on
fn test_a_reset_keeps_a_mode_in_use_and_power_on_does_not() {
	for mode in [Mode.comfort, .ignition, .driving] {
		mut s := StandIn{
			moving: mode == .driving
		}
		mut m := Master{}
		m.resume(500, keep_word(mode, s), mut s)
		assert m.step(520, s.take(0), t) == mode
		assert !m.after_run
		// a wake the reset makes is named as power-on's, and every network is requested
		assert m.own_source(true, 0) == .power_on
		assert m.demand(520, 0, Nets{ every: 3, wake_ms: 1000 }).request == 3
		m.demand(1520, 0, Nets{ every: 3, wake_ms: 1000 })
		assert m.own_source(true, 0) == .access
	}
	for kept in [u32(0), keep_word(.parked_awake, StandIn{}), keep_word(.parked_sleep, StandIn{}), 9] {
		mut s := StandIn{}
		mut m := Master{}
		m.resume(500, kept, mut s)
		assert m.step(520, s.take(0), t) == .parked_awake
		assert m.boot && m.after_run && m.power_on
	}
}

fn test_a_reset_keeps_the_stand_in_levels() {
	mut s := StandIn{}
	s.request(u32(Bench.plug))
	s.request(u32(Bench.move))
	mut r := StandIn{}
	mut m := Master{}
	m.resume(0, keep_word(.driving, s), mut r)
	assert r.reasons == reason_charging && r.moving
	assert m.step(20, r.take(0), t) == .driving
	// a parked mode keeps the levels too: the charging reason holds ParkedAwake from power-on
	mut p := StandIn{}
	mut q := Master{}
	q.resume(0, keep_word(.parked_awake, s), mut p)
	assert q.step(20, p.take(0), t) == .parked_awake
	assert !q.after_run
}

fn test_the_comfort_time_begins_again_after_a_reset() {
	mut s := StandIn{}
	mut m := Master{}
	m.resume(1000, keep_word(.comfort, s), mut s)
	assert m.step(60999, s.take(0), t) == .comfort
	assert m.step(61000, s.take(0), t) == .parked_awake
}

fn test_resume_does_nothing_once_the_master_has_stepped() {
	mut s := StandIn{}
	mut m := started(0)
	m.resume(20, keep_word(.driving, StandIn{ moving: true }), mut s)
	assert m.mode == .parked_awake && !s.moving
}

// counts held before a reset are first heard after it, so they are not requests in a kept mode
// either
fn test_counts_after_a_reset_into_a_kept_mode_are_not_requests() {
	mut s := StandIn{}
	mut m := Master{}
	m.resume(0, keep_word(.comfort, s), mut s)
	inp := Inputs{
		...h
		starts: 3
		locks:  2
	}
	assert m.step(20, inp, t) == .comfort
	assert m.step(40, inp, t) == .comfort
}
