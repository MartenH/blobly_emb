module nm

// Network Management: coordinated bus sleep/wakeup (lean CAN network management).
//
// Every node periodically transmits an NM message while it needs the bus awake.
// Hearing ANY NM message keeps the network awake. When no node needs the bus and
// NM traffic stops, all nodes time out together and the bus sleeps. This module
// is the transport-agnostic state machine + timers (no-alloc); the partition glue
// turns `tick() == true` into an actual NM frame and feeds `on_rx` on reception.

pub enum State {
	bus_sleep         // dormant; request() or on_rx() wakes it
	repeat_message    // just awake: announce presence so all nodes synchronise
	normal_operation  // locally needed: transmit NM periodically
	ready_sleep       // not needed locally; stay awake only while others transmit
	prepare_bus_sleep // grace period with no traffic before sleeping
}

pub struct Timings {
pub:
	msg_cycle_us  u64 // period between our NM transmissions
	timeout_us    u64 // no NM heard for this long -> head toward sleep
	repeat_us     u64 // time spent in repeat_message after waking
	wait_sleep_us u64 // grace time in prepare_bus_sleep before bus_sleep
}

pub struct Nm {
pub:
	cfg Timings
pub mut:
	state          State = .bus_sleep
	requested      bool // local "I need the bus awake" flag
	// a platform service needs the bus (the diagnostic server mid-exchange): a request of its own,
	// so neither the application's request nor its release touches it
	held bool
	// the node's power demand ([nm] demand): a request of its own, set every comm pass, which
	// neither the application's release nor a hold touches
	demanded bool
	// the power demand's keep: a request that never wakes the bus — `kept` is whether the network
	// was up as the keep (`keep_on`) rose
	keep_on bool
	kept    bool
	active_woke    bool // did WE wake the network (local request) vs passively (rx)?
	// the network's wakes since start, counted as it leaves bus_sleep or prepare_bus_sleep for a
	// request or a frame (a keep wakes nothing), and the node whose frame first carried the active
	// wake-up bit since the last of them, while `named`
	wakes u32
	waker u8
	named bool
	// per remote node, its latest partial-network request (replaced, not OR-ed,
	// and expired when the node goes silent) and whether its last frame requested the
	// network (its ready-to-sleep bit clear) — see frame.v.
	pn_nid  [max_nm_nodes]u8
	pn_mask [max_nm_nodes]u64
	pn_seen [max_nm_nodes]u64
	pn_req  [max_nm_nodes]bool
	tx_armed       bool // a transmission is due as soon as we tick
	last_tx_us     u64
	last_activity_us u64 // last NM message due for tx OR heard — the inactivity timer base
	state_since_us u64
}

// awake reports whether the network is up (anything but bus_sleep).
pub fn (n Nm) awake() bool {
	return n.state != .bus_sleep
}

fn (mut n Nm) enter(s State, now u64) {
	n.state = s
	n.state_since_us = now
	// transmitting states announce presence immediately on entry
	n.tx_armed = s == .repeat_message || s == .normal_operation
	if s == .bus_sleep {
		n.active_woke = false // clear wake cause + remote PN demand once asleep
		n.named = false
		for i in 0 .. max_nm_nodes {
			n.pn_nid[i] = 0
			n.pn_mask[i] = 0
			n.pn_seen[i] = 0
			n.pn_req[i] = false
		}
	}
}

// request: the application needs the bus awake.
pub fn (mut n Nm) request(now u64) {
	n.requested = true
	n.wake_for_request(now)
}

// hold: a platform service needs the bus awake while `on` — the diagnostic server with an
// exchange in flight or a non-default session, as a diagnostic session keeps an ECU's network up.
pub fn (mut n Nm) hold(now u64, on bool) {
	n.held = n.level(now, n.held, on)
}

// demand: the node's power demand needs the bus while `on`.
pub fn (mut n Nm) demand(now u64, on bool) {
	n.demanded = n.level(now, n.demanded, on)
}

// keep: the node's power demand needs the bus to stay up while `on`, if it is awake (not in
// bus_sleep) as `on` rises; a bus asleep is left there. From prepare_bus_sleep the bus goes back to
// repeat_message without this node becoming its waker: a keep wakes nothing.
pub fn (mut n Nm) keep(now u64, on bool) {
	if on && !n.keep_on && n.state != .bus_sleep {
		n.kept = true
		if n.state == .prepare_bus_sleep {
			n.enter(.repeat_message, now)
		} else {
			n.wake_for_request(now)
		}
	}
	n.keep_on = on
	n.kept = n.kept && on
}

// level: a requester that is set while `on`; it wakes the bus as it rises.
fn (mut n Nm) level(now u64, was bool, on bool) bool {
	if on && !was {
		n.wake_for_request(now)
	}
	return on
}

// requesting reports whether somebody on this node needs the bus (a request, a hold, the demand or
// its keep): exactly when this node's NM frames lack the ready-to-sleep bit.
pub fn (n &Nm) requesting() bool {
	return n.requested || n.held || n.demanded || n.kept
}

fn (mut n Nm) wake_for_request(now u64) {
	match n.state {
		.bus_sleep, .prepare_bus_sleep {
			n.active_woke = true // we are the active waker
			n.woke()
			n.enter(.repeat_message, now)
		}
		.ready_sleep { n.enter(.normal_operation, now) }
		else {}
	}
}

// release: the application no longer needs the bus.
pub fn (mut n Nm) release() {
	n.requested = false
}

// on_rx: an NM message from another node was received. Keeps the network awake
// and wakes it from the sleep states (passive wakeup).
pub fn (mut n Nm) on_rx(now u64) {
	n.last_activity_us = now
	if n.state == .bus_sleep || n.state == .prepare_bus_sleep {
		n.active_woke = false // woken by someone else's traffic (passive)
		n.woke()
		n.enter(.repeat_message, now)
	}
}

// woke counts a wake; its waker is not known yet.
fn (mut n Nm) woke() {
	n.wakes++
	n.named = false
}

// the waker word's flags (`woken_by`): this node woke the network, or another node's frame
// carried the active wake-up bit; bits 0..7 are that node's id
pub const waker_own = u32(0x100)
pub const waker_named = u32(0x200)

// woken_by is the latest wake's active waker: `own` (this node's id) with `waker_own` when this
// node woke the network, else the node whose frame first carried the active wake-up bit since
// with `waker_named`, 0 while none has.
pub fn (n Nm) woken_by(own u8) u32 {
	return if n.active_woke {
		waker_own | own
	} else if n.named {
		waker_named | n.waker
	} else {
		0
	}
}

// tick advances the state machine for a caller that can always send: true when an NM message is due
// now, which the caller sends (that counts as our presence).
pub fn (mut n Nm) tick(now u64) bool {
	return n.advance(now, true)
}

// advance is tick for a caller whose transmit queue may be full: `room` is whether it takes a frame
// now, and the answer is true only when one is due and there is room. Call it every pass, room or
// not (REQ-NM-014): the timers run while a due message waits, so a node whose queue nothing drains
// (alone on its bus, nobody acknowledging) still goes to sleep once it is released. A waiting message
// goes out when there is room again, unless the node has left the sending states by then.
pub fn (mut n Nm) advance(now u64, room bool) bool {
	mut due := false
	match n.state {
		.repeat_message {
			due = n.tx_due(now)
			if now - n.state_since_us >= n.cfg.repeat_us {
				n.enter(if n.requesting() { State.normal_operation } else { State.ready_sleep },
					now)
			}
		}
		.normal_operation {
			due = n.tx_due(now)
			if !n.requesting() {
				n.enter(.ready_sleep, now)
			}
		}
		.ready_sleep {
			// silent: kept awake only by others' NM traffic
			if n.requesting() {
				n.enter(.normal_operation, now)
			} else if now - n.last_activity_us >= n.cfg.timeout_us {
				n.enter(.prepare_bus_sleep, now)
			}
		}
		.prepare_bus_sleep {
			if n.requesting() {
				n.enter(.repeat_message, now)
			} else if now - n.state_since_us >= n.cfg.wait_sleep_us {
				n.enter(.bus_sleep, now)
			}
		}
		.bus_sleep {}
	}
	if !due {
		return false
	}
	// our own NM message counts as bus activity from when it is due, sent or not: the timeout before
	// sleep starts when we stop needing the bus, however long the queue was full before that
	n.last_activity_us = now
	if room {
		n.tx_armed = false
		n.last_tx_us = now
	}
	return room
}

// tx_due: transmit on entry (armed) or once per msg_cycle thereafter.
fn (n Nm) tx_due(now u64) bool {
	return n.tx_armed || now - n.last_tx_us >= n.cfg.msg_cycle_us
}
