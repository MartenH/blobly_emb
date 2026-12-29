module com

// COM per-PDU transmission/reception behaviour, no-alloc. The generated bus
// bridge holds one TxState per tx PDU and one RxState per rx PDU and steps them
// each tick. The timing + change-detection live here so they are shared across
// every example and unit-tested independently of any DBC.

// max_pdu bounds a PDU payload (one CAN-FD frame). TX change-detection compares
// up to this many bytes.
pub const max_pdu = 64

// TxMode is how a tx PDU is scheduled onto the bus.
pub enum TxMode {
	cyclic    // every cycle_us
	event     // on change, debounced by min_delay_us
	mixed     // cyclic heartbeat + immediate on change
	triggered // only when trigger() was called
}

pub struct TxState {
pub mut:
	mode         TxMode
	cycle_us     u64
	min_delay_us u64
	last_us      u64
	sent         bool
	pending      bool        // explicit trigger requested
	last         [max_pdu]u8 // last payload sent (change detection)
}

// should_send decides whether the freshly packed payload `data` (len bytes) should go
// out now. It is a PURE decision — it does NOT mutate state. The caller commits the
// send by calling mark_sent() only after the frame is actually accepted by the channel;
// if the transmit path is full the caller skips mark_sent(), leaving the change/trigger
// state intact so this PDU retries next tick (REQ-COM-006: an event/triggered PDU
// retains its request and retries until accepted, and a cyclic PDU re-sends its current
// value at the next opportunity — never a silent drop). Called once per bridge tick.
pub fn (t &TxState) should_send(now u64, data [max_pdu]u8, len u8) bool {
	changed := !t.sent || !same(t.last, data, len)
	return due(t.mode, now, t.last_us, t.sent, t.cycle_us, t.min_delay_us, changed)
		|| (t.mode == .triggered && t.pending && spaced(now, t.last_us, t.sent, t.min_delay_us)) // min_delay applies to a trigger too (REQ-COM-004 'in both cases'); it stays pending until the window opens
}

// due is the ONE rule for when a PDU goes out by its period or a change, whoever keeps the payload.
fn due(mode TxMode, now u64, last_us u64, sent bool, cycle_us u64, min_delay_us u64, changed bool) bool {
	cyclic := (mode == .cyclic || mode == .mixed) && spaced(now, last_us, sent, cycle_us)
	event := (mode == .event || mode == .mixed) && changed && spaced(now, last_us, sent, min_delay_us)
	return cyclic || event
}

// spaced: `gap_us` has passed since the last send, or there was none.
fn spaced(now u64, last_us u64, sent bool, gap_us u64) bool {
	return !sent || now - last_us >= gap_us
}

// cyclic_slot: the instant a purely cyclic PDU sent `now` counts as sent at. A bridge looks at its PDUs once
// a pass, so nearly every send is a little late. Counted from when it was due, the next one makes that good
// and the PDU keeps its period; one that is late by half a period or more (the channel full, the bus silenced)
// starts the period again, so two never follow each other closer than that.
fn cyclic_slot(now u64, last_us u64, sent bool, cycle_us u64) u64 {
	slot := last_us + cycle_us
	return if sent && now >= slot && now - slot < cycle_us / 2 { slot } else { now }
}

// mark_sent commits a successful transmission: it records the payload (for change
// detection) and timestamp, and clears a pending trigger. The caller invokes it ONLY
// after the channel accepted the frame — pass the same pre-protection payload that was
// given to should_send (not the E2E/SecOC-stamped bytes), so change detection compares
// application data, not the ever-incrementing counter.
pub fn (mut t TxState) mark_sent(now u64, data [max_pdu]u8, len u8) {
	for i in 0 .. int(len) {
		t.last[i] = data[i]
	}
	// a mixed PDU's minimum delay, and its period with it, run from the send itself
	t.last_us = if t.mode == .cyclic { cyclic_slot(now, t.last_us, t.sent, t.cycle_us) } else { now }
	t.sent = true
	t.pending = false
}

// trigger requests one transmission (TxMode.triggered).
pub fn (mut t TxState) trigger() {
	t.pending = true
}

// TxCyclic schedules a purely cyclic PDU, which is most of them: when it last went out, and no copy
// of the payload — a cyclic frame goes out whether or not it changed. The generated send (loom2v
// gen_tx.v) keeps one of these for mode = "cyclic" and a TxState for the modes that look at the
// payload. Same split as TxState: due() decides, mark_sent() commits once the channel accepted.
pub struct TxCyclic {
pub mut:
	last_us u64
	sent    bool
}

// due: the period has passed, or the PDU has never gone out.
pub fn (t &TxCyclic) due(now u64, cycle_us u64) bool {
	return spaced(now, t.last_us, t.sent, cycle_us)
}

// mark_sent commits a transmission the channel accepted; until then the PDU stays due (REQ-COM-006).
pub fn (mut t TxCyclic) mark_sent(now u64, cycle_us u64) {
	t.last_us = cyclic_slot(now, t.last_us, t.sent, cycle_us)
	t.sent = true
}

// TxEvent schedules a PDU sent on a change (mode event or mixed) whose last payload the caller keeps,
// in a buffer of that PDU's own size: a SOME/IP event may be twenty times a CAN frame's TxState.
pub struct TxEvent {
pub mut:
	last_us u64
	sent    bool
}

// ready: could the PDU go out now if its payload changed? While false the payload need not be read.
pub fn (t &TxEvent) ready(now u64, mode TxMode, cycle_us u64, min_delay_us u64) bool {
	return due(mode, now, t.last_us, t.sent, cycle_us, min_delay_us, true)
}

// should_send decides for the payload just packed, `changed` being whether it differs from the last one
// sent (`differs`). Pure, as TxState's: mark_sent() commits once the channel accepted.
pub fn (t &TxEvent) should_send(now u64, mode TxMode, cycle_us u64, min_delay_us u64, changed bool) bool {
	return due(mode, now, t.last_us, t.sent, cycle_us, min_delay_us, changed || !t.sent)
}

// mark_sent commits a transmission the channel accepted; the caller keeps the payload.
pub fn (mut t TxEvent) mark_sent(now u64) {
	t.last_us = now
	t.sent = true
}

// differs: two payloads of `len` bytes are not the same.
pub fn differs(a &u8, b &u8, len int) bool {
	for i in 0 .. len {
		if unsafe { a[i] != b[i] } {
			return true
		}
	}
	return false
}

fn same(a [max_pdu]u8, b [max_pdu]u8, len u8) bool {
	for i in 0 .. int(len) {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// RxState monitors a reception deadline for a periodic rx PDU.
pub struct RxState {
pub mut:
	timeout_us u64
	last_us    u64
	received   bool // monitoring: a frame arrived, or the deadline was armed without one
	timedout   bool
}

// on_receive records a fresh reception of the PDU.
pub fn (mut r RxState) on_receive(now u64) {
	r.last_us = now
	r.received = true
	r.timedout = false
}

// arm starts the deadline without a reception — at bridge start, so a sender that has been absent
// since boot still times out; the first frame then restarts it (on_receive).
// It is also what a frame that fails its protection check does: the deadline then runs from that
// frame, so `integrity` is followed by `timeout` once silence is the newer fact.
pub fn (mut r RxState) arm(now u64) {
	r.on_receive(now)
}

// expired returns true exactly once, on the edge where the deadline passes — the
// bridge then invalidates the PDU's signals. timeout_us == 0 disables monitoring.
pub fn (mut r RxState) expired(now u64) bool {
	if r.timeout_us == 0 || !r.received || r.timedout {
		return false
	}
	if now - r.last_us > r.timeout_us {
		r.timedout = true
		return true
	}
	return false
}
