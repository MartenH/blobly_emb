module power

const t = Timing{
	comfort_ms:   60000
	after_run_ms: 5000
}

const charging = u32(1)

fn started(now u32) Master {
	mut m := Master{}
	m.step(now, Inputs{}, t)
	return m
}

// SYS-REQ-PWR-004 and 012: power-on is ParkedAwake in the after-run, then ParkedSleep.
fn test_power_on_is_the_after_run_then_parked_sleep() {
	mut m := Master{}
	assert m.step(1000, Inputs{}, t) == .parked_awake
	assert m.after_run
	assert m.step(5999, Inputs{}, t) == .parked_awake
	assert m.step(6000, Inputs{}, t) == .parked_sleep
	assert !m.after_run
	assert m.step(100000, Inputs{}, t) == .parked_sleep
}

// counts held before a reset are not requests
fn test_counts_at_power_on_are_not_requests() {
	mut m := Master{}
	inp := Inputs{
		unlocks: 7
		starts:  3
	}
	assert m.step(0, inp, t) == .parked_awake
	assert m.step(20, inp, t) == .parked_awake
}

fn test_a_reason_at_power_on_holds_parked_awake() {
	mut m := Master{}
	assert m.step(0, Inputs{ reasons: charging }, t) == .parked_awake
	assert !m.after_run
	assert m.step(100000, Inputs{ reasons: charging }, t) == .parked_awake
	// the reason ends: the after-run, then ParkedSleep
	assert m.step(100020, Inputs{}, t) == .parked_awake
	assert m.after_run
	assert m.step(105020, Inputs{}, t) == .parked_sleep
}

fn test_a_reason_wakes_parked_sleep_and_the_after_run_follows_it() {
	mut m := started(0)
	m.step(5000, Inputs{}, t)
	assert m.mode == .parked_sleep
	assert m.step(9000, Inputs{ reasons: charging }, t) == .parked_awake
	assert m.step(9020, Inputs{ reasons: charging }, t) == .parked_awake
	assert !m.after_run
	assert m.step(9040, Inputs{}, t) == .parked_awake
	assert m.after_run
	// the after-run does not start again when it ends
	assert m.step(14040, Inputs{}, t) == .parked_sleep
}

fn test_a_reason_during_the_after_run_cancels_it() {
	mut m := started(0)
	assert m.step(4000, Inputs{ reasons: charging }, t) == .parked_awake
	assert !m.after_run
	assert m.step(20000, Inputs{}, t) == .parked_awake
	assert m.after_run
	assert m.step(24999, Inputs{}, t) == .parked_awake
	assert m.step(25000, Inputs{}, t) == .parked_sleep
}

// the transitions table, a row each
fn test_unlock_from_parked_sleep_and_parked_awake_is_comfort() {
	mut m := started(0)
	assert m.step(20, Inputs{ unlocks: 1 }, t) == .comfort
	m = started(0)
	m.step(5000, Inputs{}, t)
	assert m.mode == .parked_sleep
	assert m.step(9000, Inputs{ unlocks: 1 }, t) == .comfort
}

fn test_start_drive_standstill_and_ignition_off() {
	mut m := started(0)
	m.step(20, Inputs{ unlocks: 1 }, t)
	assert m.step(40, Inputs{ unlocks: 1, starts: 1 }, t) == .ignition
	assert m.step(60, Inputs{ unlocks: 1, starts: 1, moving: true }, t) == .driving
	// a start press and a lock while driving are ignored
	assert m.step(80, Inputs{ unlocks: 1, starts: 2, locks: 1, moving: true }, t) == .driving
	assert m.step(100, Inputs{ unlocks: 1, starts: 2, locks: 1 }, t) == .ignition
	// a lock in Ignition is ignored; a start press is ignition off
	assert m.step(120, Inputs{ unlocks: 1, starts: 2, locks: 2 }, t) == .ignition
	assert m.step(140, Inputs{ unlocks: 1, starts: 3, locks: 2 }, t) == .comfort
}

fn test_a_start_press_outside_comfort_and_ignition_is_ignored() {
	mut m := started(0)
	assert m.step(20, Inputs{ starts: 1 }, t) == .parked_awake
	m.step(5000, Inputs{ starts: 1 }, t)
	assert m.step(9000, Inputs{ starts: 2 }, t) == .parked_sleep
}

fn test_lock_ends_comfort_with_the_after_run() {
	mut m := started(0)
	m.step(20, Inputs{ unlocks: 1 }, t)
	assert m.step(40, Inputs{ unlocks: 1, locks: 1 }, t) == .parked_awake
	assert m.after_run
	assert m.step(5040, Inputs{ unlocks: 1, locks: 1 }, t) == .parked_sleep
}

// a reason that lasts past Comfort keeps ParkedAwake after the lock; the after-run follows it
fn test_lock_keeps_a_held_reason() {
	mut m := started(0)
	m.step(20, Inputs{ unlocks: 1, reasons: charging }, t)
	assert m.step(40, Inputs{ unlocks: 1, locks: 1, reasons: charging }, t) == .parked_awake
	assert !m.after_run
	assert m.step(60000, Inputs{ unlocks: 1, locks: 1, reasons: charging }, t) == .parked_awake
	assert m.step(60020, Inputs{ unlocks: 1, locks: 1 }, t) == .parked_awake
	assert m.after_run
	assert m.step(65020, Inputs{ unlocks: 1, locks: 1 }, t) == .parked_sleep
}

fn test_the_comfort_time_ends_comfort_and_an_unlock_restarts_it() {
	mut m := started(0)
	m.step(20, Inputs{ unlocks: 1 }, t)
	assert m.step(30000, Inputs{ unlocks: 2 }, t) == .comfort
	assert m.step(89999, Inputs{ unlocks: 2 }, t) == .comfort
	assert m.step(90000, Inputs{ unlocks: 2 }, t) == .parked_awake
	assert m.after_run
}

fn test_the_clock_wraps() {
	start := u32(0xFFFF_F000)
	mut m := started(start)
	assert m.step(start + 4999, Inputs{}, t) == .parked_awake
	assert m.step(start + 5000, Inputs{}, t) == .parked_sleep
}
