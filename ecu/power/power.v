module power

// The vehicle power mode and the rules that move it (docs/vehicle-power.md): what the power
// master's FB runs, one step per activation, on the master's own clock in milliseconds. No-alloc:
// a value struct the FB keeps in its state.

// Mode is the vehicle power mode (SYS-REQ-PWR-002); its value is what the mode frame carries.
pub enum Mode as u8 {
	parked_sleep = 0
	parked_awake = 1
	comfort      = 2
	ignition     = 3
	driving      = 4
}

// Inputs is what the master sees on one step. A request is a count that moves once per request, so
// a press shorter than the master's period is not missed and two equal requests are two. A count is
// a request only once its sender has been heard (`access_heard`, `start_heard`): the first value
// heard, and a count back to 0 (its sender reset), are where counting starts, not requests.
pub struct Inputs {
pub:
	unlocks      u32 // an unlock, or a door opened
	locks        u32
	access_heard bool // unlocks and locks are their sender's
	starts       u32  // a start press
	start_heard  bool
	moving       bool
	reasons      u32 // the stay-awake reasons of table C held now, one bit each (the after-run is not one)
}

pub struct Timing {
pub:
	comfort_ms   u32 // Comfort with no unlock, door or start press for this long ends as a lock does
	after_run_ms u32
}

// Master is the mode and what moves it. Its zero value has not stepped: the first step is
// power-on (SYS-REQ-PWR-004).
pub struct Master {
pub mut:
	mode      Mode
	after_run bool // in ParkedAwake's after-run
	since_ms  u32  // when the comfort time or the after-run began
	seen      Inputs
	started   bool
}

// step applies one activation's inputs at `now` and returns the mode. The transitions are the
// transitions table of docs/vehicle-power.md (SYS-REQ-PWR-003).
pub fn (mut m Master) step(now u32, inp Inputs, t Timing) Mode {
	if !m.started {
		// a count held before a reset is not a request
		m.started = true
		m.seen = inp
		m.mode = .parked_awake
		m.begin_after_run(now)
		m.park(now, inp, t)
		return m.mode
	}
	// a lock and an unlock in one step: the lock wins
	locked := moved(m.seen.locks, m.seen.access_heard, inp.locks, inp.access_heard)
	unlock := !locked && moved(m.seen.unlocks, m.seen.access_heard, inp.unlocks, inp.access_heard)
	start := moved(m.seen.starts, m.seen.start_heard, inp.starts, inp.start_heard)
	m.seen = inp
	match m.mode {
		.parked_sleep {
			if unlock {
				m.enter_comfort(now)
			} else if inp.reasons != 0 {
				m.mode = .parked_awake
			}
		}
		.parked_awake {
			if unlock {
				m.enter_comfort(now)
			} else {
				m.park(now, inp, t)
			}
		}
		.comfort {
			if start {
				m.mode = .ignition
			} else if unlock {
				m.since_ms = now
			} else if locked || now - m.since_ms >= t.comfort_ms {
				m.mode = .parked_awake
				m.after_run = false
				m.park(now, inp, t)
			}
		}
		.ignition {
			if inp.moving {
				m.mode = .driving
			} else if start {
				m.enter_comfort(now)
			}
		}
		.driving {
			if !inp.moving {
				m.mode = .ignition
			}
		}
	}
	return m.mode
}

// moved says whether a count is a new request.
fn moved(was u32, was_heard bool, now u32, heard bool) bool {
	return was_heard && heard && now != was && now != 0
}

fn (mut m Master) enter_comfort(now u32) {
	m.mode = .comfort
	m.after_run = false
	m.since_ms = now
}

fn (mut m Master) begin_after_run(now u32) {
	m.after_run = true
	m.since_ms = now
}

// park is ParkedAwake: a reason held cancels the after-run; the last one ending starts it, and its
// end is ParkedSleep, never a second after-run (SYS-REQ-PWR-012).
fn (mut m Master) park(now u32, inp Inputs, t Timing) {
	if inp.reasons != 0 {
		m.after_run = false
	} else if !m.after_run {
		m.begin_after_run(now)
	} else if now - m.since_ms >= t.after_run_ms {
		m.mode = .parked_sleep
		m.after_run = false
	}
}
