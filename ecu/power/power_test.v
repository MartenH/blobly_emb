module power

// @verifies SYS-REQ-PWR-002 SYS-REQ-PWR-003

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

// a wake is named by who woke the network and why: this node for the power-on, the mode or a
// reason, another node for its own reason (SYS-REQ-PWR-018)
fn test_a_wake_is_named_by_its_source() {
	mut m := Master{}
	m.step(0, Inputs{}, t)
	m.demand(0, 0, nets)
	assert m.woke_for(waker_own | 0x11, 0x14, 0) == .power_on
	m.demand(2000, 0, nets) // past the wake time
	assert m.woke_for(waker_own | 0x11, 0x14, 0) == .node
	assert m.woke_for(waker_own | 0x11, 0x14, reason_diagnostics) == .diagnostics
	assert m.woke_for(waker_own | 0x11, 0x14, reason_charging | reason_diagnostics) == .charging
	assert m.woke_for(waker_own | 0x11, 0x14, reason_remote) == .remote
	assert m.woke_for(waker_named | 0x14, 0x14, 0) == .remote
	assert m.woke_for(0, 0x14, 0) == .network // no frame named a waker
	assert m.woke_for(waker_named | 0x00, 0x14, reason_charging) == .network
	m.mode = .comfort
	assert m.woke_for(waker_own | 0x11, 0x14, reason_charging) == .access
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
