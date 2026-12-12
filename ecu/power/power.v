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

// Role is a participant's part in the power concept, by which it requests its own network (table B
// of docs/vehicle-power.md). The power master's requests follow the mode it decides.
pub enum Role as u8 {
	powertrain // its network in Ignition and Driving
	access     // its network in Comfort, Ignition and Driving
}

// needs says whether a node of role `r` requests its network while the mode frame carries `v`. A
// value that is no mode requests nothing.
pub fn (r Role) needs(v u32) bool {
	return match r {
		.powertrain { v == u32(Mode.ignition) || v == u32(Mode.driving) }
		.access { v == u32(Mode.comfort) || v == u32(Mode.ignition) || v == u32(Mode.driving) }
	}
}

// Inputs is what the master sees on one step. A request is a count that moves once per request, so
// a press shorter than the master's period is not missed and two equal requests are two. A count is
// read only on a step its sender is heard (`access_heard`, `start_heard`): the value is the one
// its sender sent, not one put in place of a frame that was lost or refused. Count.take.
pub struct Inputs {
pub:
	unlocks      u32 // an unlock, or a door opened
	locks        u32
	access_heard bool
	starts       u32 // a start press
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
	unlocks   Count
	locks     Count
	starts    Count
	started   bool
}

// Count is a request count as its sender last said it.
pub struct Count {
pub mut:
	n     u32
	heard bool // n is its sender's: the next count heard is held against it
}

// take reads this step's count and says whether it is a new request. The first count heard, and a
// count back at 0 (its sender reset), are where counting starts, not requests. A count is read
// only while its sender is heard, and `kept` says what a silence (the sender's network asleep, its
// frame timed out) does to the last one. Kept, it stands: the count that ends the silence is a
// request if it moved, and a sender that returns with the count it had asks nothing. Not kept,
// counting starts again with the next count heard.
fn (mut c Count) take(n u32, heard bool, kept bool) bool {
	if !heard {
		c.heard = c.heard && kept
		return false
	}
	request := c.heard && n != c.n && n != 0
	c.n = n
	c.heard = true
	return request
}

// step applies one activation's inputs at `now` and returns the mode. The transitions are the
// transitions table of docs/vehicle-power.md (SYS-REQ-PWR-003).
pub fn (mut m Master) step(now u32, inp Inputs, t Timing) Mode {
	// an access request wakes its network, so the first count heard after a sleep is the unlock
	// that woke the car: kept. A lock and an unlock in one step: the lock wins.
	locked := m.locks.take(inp.locks, inp.access_heard, true)
	unlock := m.unlocks.take(inp.unlocks, inp.access_heard, true) && !locked
	// a start press wakes nothing, so one made in a silence is old when it is heard: not kept
	start := m.starts.take(inp.starts, inp.start_heard, false)
	if !m.started {
		// a count held before a reset is first heard here, so it is not a request
		m.started = true
		m.mode = .parked_awake
		m.begin_after_run(now)
		m.park(now, inp, t)
		return m.mode
	}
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
