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

// word is the mode frame's value: the mode in bits 0..7 and the stay-awake reasons of table C held
// now in bits 8..15, a bit each as in Inputs.reasons.
pub fn word(m Mode, reasons u32) u32 {
	return u32(m) | (reasons & 0xFF) << 8
}

// mode_of is the mode in a mode frame's value.
pub fn mode_of(v u32) u32 {
	return v & 0xFF
}

// Role is a participant's part in the power concept, by which it requests its own network (tables
// B and C of docs/vehicle-power.md). The power master's requests follow the mode it decides.
pub enum Role as u8 {
	powertrain // its network in Ignition and Driving
	access     // its network in Comfort, Ignition and Driving
	charging   // its network while the charging reason is held
}

// needs says whether a node of role `r` requests its network while the mode frame carries `v`. A
// value whose mode is none requests nothing by the mode.
pub fn (r Role) needs(v u32) bool {
	mode := mode_of(v)
	return match r {
		.powertrain { mode == u32(Mode.ignition) || mode == u32(Mode.driving) }
		.access { mode == u32(Mode.comfort) || mode == u32(Mode.ignition) || mode == u32(Mode.driving) }
		.charging { (v >> 8) & reason_charging != 0 }
	}
}

// Received is the power-mode frame as a participant keeps it (Q7, SYS-REQ-PWR-027): the last value
// received and whether the frame is current, i.e. within its receive deadline. Past the deadline
// the value is kept for the node's functions and requests nothing; NM keeps the network up while
// another node requests it. The next frame makes it current again.
pub struct Received {
pub mut:
	word    u32 // the last value received current; 0 before any
	current bool
}

// take steps it by the frame's receive status: `current` is that status being ok.
pub fn (mut r Received) take(v u32, current bool) {
	if current {
		r.word = v
	}
	r.current = current
}

// requests says whether a node of role `role` requests its network by the mode: only while the
// frame is current.
pub fn (r Received) requests(role Role) bool {
	return r.current && role.needs(r.word)
}

// ready is ready() of the last mode received, past the deadline too: a car whose power master went
// silent while it drove is not parked. Before any frame the node takes the car for parked, so one
// without a power master can be programmed.
pub fn (r Received) ready() bool {
	m := mode_of(r.word)
	return m == u32(Mode.parked_sleep) || m == u32(Mode.parked_awake)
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
	power_on  bool // that after-run is the one that follows power-on or a reset
	since_ms  u32  // when the comfort time or the after-run began
	unlocks   Count
	locks     Count
	starts    Count
	started   bool
	boot      bool // within the wake time of power-on: every network is requested
	boot_at   u32
	held      u32 // the reasons held when the networks were last asked
	wake      u32 // the networks requested for a reason that began
	wake_at   u32 // since when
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
		m.power_on = true
		m.boot = true
		m.boot_at = now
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

// keep_word is what the master keeps across a reset (Q15): the mode in bits 0..7, and the
// stand-in's levels, its reasons in bits 8..15 and `moving` in bit 16.
pub fn keep_word(m Mode, s StandIn) u32 {
	return u32(m) | (s.reasons & 0xFF) << 8 | (if s.moving { u32(1) << 16 } else { u32(0) })
}

// resume is the start after a reset, given the word kept before it, 0 when nothing was kept (a
// power-on). The stand-in's levels come back. The car in use, Comfort, Ignition or Driving, stays
// in its mode with the comfort time begun again, and a wake its networks make now is the reset's
// (A0); anything else is power-on, the first step's. Nothing once the master has stepped
// (SYS-REQ-PWR-004).
pub fn (mut m Master) resume(now u32, kept u32, mut s StandIn) {
	if m.started {
		return
	}
	s.reasons = (kept >> 8) & 0xFF
	s.moving = kept & (u32(1) << 16) != 0
	mode := kept & 0xFF
	if mode == u32(Mode.comfort) || mode == u32(Mode.ignition) || mode == u32(Mode.driving) {
		m.started = true
		m.mode = unsafe { Mode(mode) }
		m.since_ms = now
		m.boot = true
		m.boot_at = now
	}
}

fn (mut m Master) enter_comfort(now u32) {
	m.mode = .comfort
	m.after_run = false
	m.since_ms = now
}

fn (mut m Master) begin_after_run(now u32) {
	m.after_run = true
	m.power_on = false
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

// Nets is the master's CAN networks, one bit each, as its NM demand numbers them.
pub struct Nets {
pub:
	every    u32
	charging u32 // the charging node's
	wake_ms  u32 // how long a reason that begins has its node's networks requested
}

// Demand is what the master asks of its CAN networks: `request` wakes a network and holds it,
// `keep` holds one that is awake as its bit rises and wakes none.
pub struct Demand {
pub:
	request u32
	keep    u32
}

// demand is what the master asks after a step that held `reasons` (tables B and C): every network
// in Comfort, Ignition and Driving and in the after-run that follows power-on; in any other
// after-run each network awake as it begins; nothing in ParkedSleep. A reason that begins has its
// node's networks requested for `wake_ms`, so that node hears the mode frame naming the reason and
// requests them itself from then; power-on has every network requested for as long, so every node
// hears the mode once though a reason held then leaves no after-run to request them.
pub fn (mut m Master) demand(now u32, reasons u32, n Nets) Demand {
	began := reasons & ~m.held
	m.held = reasons
	if began & reason_charging != 0 {
		m.wake = n.charging
		m.wake_at = now
	} else if now - m.wake_at >= n.wake_ms {
		m.wake = 0
	}
	m.boot = m.boot && now - m.boot_at < n.wake_ms
	if m.mode == .parked_sleep {
		return Demand{}
	}
	if m.mode != .parked_awake || (m.after_run && m.power_on) || m.boot {
		return Demand{
			request: n.every
		}
	}
	return Demand{
		request: m.wake
		keep:    if m.after_run { n.every } else { u32(0) }
	}
}

// Bench is one request of the bench stand-in, a frame the tester sends for every input that has
// no hardware (docs/vehicle-power.md, "The power master's inputs on the bench").
pub enum Bench as u8 {
	open = 1 // an unlock, or a door opened
	lock = 2
	push = 3 // a start press
	plug = 4 // the charge plug in: the charging reason of table C
	pull = 5 // the charge plug out
	move = 6 // the vehicle moves
	stop = 7 // standstill
}

// reason_charging is the charging reason's bit in Inputs.reasons.
pub const reason_charging = u32(1)

// reason_remote is the remote reason's bit in Inputs.reasons: the connected unit requests its
// network, and holds it itself.
pub const reason_remote = u32(2)

// reason_diagnostics is the diagnostics reason's bit in Inputs.reasons: the master's own diagnostic
// server is engaged (a session open or an answer owed), and its diagnostic hold keeps the network up.
pub const reason_diagnostics = u32(4)

// StandIn is the master's inputs as the bench stand-in's requests made them.
pub struct StandIn {
pub mut:
	count   u32 // of the last request taken
	unlocks u32
	locks   u32
	starts  u32
	moving  bool
	reasons u32
}

// take reads the stand-in's value, a Bench request in bits 0..7 and a count in bits 8..31, and
// returns the master's inputs. A count that is not 0 and differs from the last one taken is one
// request, so a frame sent twice is one, and 0 (no frame received yet) is none.
pub fn (mut s StandIn) take(v u32) Inputs {
	count := v >> 8
	if count != 0 && count != s.count {
		s.count = count
		s.request(v & 0xFF)
	}
	return Inputs{
		unlocks:      s.unlocks
		locks:        s.locks
		access_heard: true
		starts:       s.starts
		start_heard:  true
		moving:       s.moving
		reasons:      s.reasons
	}
}

// request applies one request, a Bench value; any other value is none.
pub fn (mut s StandIn) request(r u32) {
	match r {
		u32(Bench.open) { s.unlocks++ }
		u32(Bench.lock) { s.locks++ }
		u32(Bench.push) { s.starts++ }
		u32(Bench.plug) { s.reasons |= reason_charging }
		u32(Bench.pull) { s.reasons &= ~reason_charging }
		u32(Bench.move) { s.moving = true }
		u32(Bench.stop) { s.moving = false }
		else {}
	}
}

// Press is a press of a Start or Stop button: the screen's on the power master (docs/display.md).
pub enum Press as u8 {
	start = 1 // to Ignition
	stop  = 2 // to a parked mode
}

// Button is a Start and Stop button as the master reads it: the last press, held until the mode
// it asks for is reached, which takes two steps. A stand-in request in between does not end it.
// A press is a count, as a stand-in request is.
pub struct Button {
pub mut:
	count u32 // of the last press taken
	want  u32 // a Press, 0 for none
}

// next reads the button's value, a Press in bits 0..7 and a count in bits 8..31, and returns the
// stand-in request that moves mode `m` one transition toward the last press: Start is an unlock,
// then a start press; Stop a start press, then a lock. None once the press is reached, and a press
// the mode cannot reach (Stop while driving) is dropped.
pub fn (mut b Button) next(v u32, m Mode) ?Bench {
	count := v >> 8
	if count != 0 && count != b.count {
		b.count = count
		b.want = v & 0xFF
	}
	if b.want == u32(Press.start) {
		match m {
			.parked_sleep, .parked_awake { return .open }
			.comfort { return .push }
			else {}
		}
	} else if b.want == u32(Press.stop) {
		match m {
			.ignition { return .push }
			.comfort { return .lock }
			else {}
		}
	}
	b.want = 0
	return none
}

// ready is whether the power mode allows diagnostics that change a node, a programming session
// above all: a parked mode, never Comfort, Ignition or Driving (SYS-REQ-PWR-026, Q11).
pub fn ready(m Mode) bool {
	return m == .parked_awake || m == .parked_sleep
}

// Source is a wake's source as the wake record names it (SYS-REQ-PWR-018): a row of table A, or
// a wake the master holds no reason for. 4 is kept for the timer (A3) once it exists.
pub enum Source as u8 {
	none        = 0 // an empty record
	power_on    = 1 // A0
	access      = 2 // A1
	remote      = 3 // A2: the connected unit
	diagnostics = 5 // A4, A5
	charging    = 6 // A6
	network     = 7 // another node woke the network, for no reason the master holds
	node        = 8 // this node woke it, for no reason the master holds (its shell's `nm req`, or a diagnostic exchange that opens no session)
}

// a waker word as an NM instance publishes it (comm/nm `woken_by`): bits 0..7 a node id, with
// `waker_own` when this node woke the network, `waker_named` when that node's NM frame carried the
// active wake-up bit, neither while no frame has
pub const waker_own = u32(0x100)
pub const waker_named = u32(0x200)

// own_source is the source of a wake this node made of one of the master's networks, named as
// the master sees it: `demanded` when the master's demand requested that network, and the reasons
// held. A demand wakes for the power-on, the mode or the charging reason; anything else this node
// woke is its diagnostic hold, while the diagnostics reason is held, else no reason the master holds.
pub fn (m Master) own_source(demanded bool, reasons u32) Source {
	if demanded {
		if m.boot {
			return .power_on
		}
		if m.mode == .comfort || m.mode == .ignition || m.mode == .driving {
			return .access
		}
		if reasons & reason_charging != 0 {
			return .charging
		}
	}
	return if reasons & reason_diagnostics != 0 { Source.diagnostics } else { Source.node }
}

// WakeLog is the master's last four wakes (SYS-REQ-PWR-018, 019), newest in the top 16 bits, a
// record each: the networks woken in bits 12..15 (as Nets numbers them), the source in bits 8..11
// and the active waker's NM node id in bits 0..7 (0 when no NM frame of the wake carried the active
// wake-up bit). Read as a big-endian u64, the newest record is its first two bytes.
pub struct WakeLog {
pub mut:
	word u64
}

// note records a wake of the networks `nets` from `s`, woken by `waker`.
pub fn (mut l WakeLog) note(nets u32, s Source, waker u32) {
	r := u64(nets & 0xF) << 12 | u64(u32(s) & 0xF) << 8 | u64(waker & 0xFF)
	l.word = l.word >> 16 | r << 48
}

// waker_wait_ms is how long a wake the master has seen waits for an NM frame to name its active
// waker before it is recorded with none: an NM message cycle
pub const waker_wait_ms = u32(1000)

// WakeSeen is one of the master's networks as its NM published it: its wake count, the latest
// wake's waker word, and the source the master would name a wake this node made of it now
// (`own_source`).
pub struct WakeSeen {
pub:
	count u32
	waker u32
	own   Source
}

// a wake seen and not yet recorded: its source were this node its waker, and when it was seen
struct Pending {
	on  bool
	own Source
	at  u32
}

// WakeTaker turns the wake counts the master reads into its wake record. A network whose count
// moved is pending, with the source named as it was seen; the pending wakes are recorded once an
// activation sees no count move (so wakes of one comm pass read in two activations are one) and
// each has a named waker, or `waker_wait_ms` has passed. Those with one waker and source are one
// record; records go in the order their wakes were seen, in network order within an activation.
pub struct WakeTaker {
mut:
	counts [4]u32
	pend   [4]Pending
pub mut:
	log WakeLog
}

// take reads the networks at `now` (bit i of a record's networks is seen[i], a network the master
// does not have left zero); `remote_nid` is the connected unit's NM node id, whose wake is the
// remote source.
pub fn (mut w WakeTaker) take(now u32, seen [4]WakeSeen, remote_nid u32) {
	mut moved := false
	for i in 0 .. seen.len {
		if seen[i].count != w.counts[i] {
			w.counts[i] = seen[i].count
			if !w.pend[i].on {
				w.pend[i] = Pending{true, seen[i].own, now}
			}
			moved = true
		}
	}
	if moved {
		return
	}
	for i in 0 .. seen.len {
		if w.pend[i].on && seen[i].waker == 0 && now - w.pend[i].at < waker_wait_ms {
			return
		}
	}
	for {
		mut first := -1
		for i in 0 .. seen.len {
			if w.pend[i].on && (first < 0 || w.pend[i].at < w.pend[first].at) {
				first = i
			}
		}
		if first < 0 {
			return
		}
		by := seen[first].waker
		src := w.source(first, by, remote_nid)
		mut woken := u32(0)
		for i in 0 .. seen.len {
			if w.pend[i].on && seen[i].waker == by && w.source(i, by, remote_nid) == src {
				woken |= u32(1) << i
				w.pend[i] = Pending{}
			}
		}
		w.log.note(woken, src, by)
	}
}

fn (w WakeTaker) source(i int, word u32, remote_nid u32) Source {
	return if word & waker_own != 0 {
		w.pend[i].own
	} else if word == waker_named | remote_nid {
		Source.remote
	} else {
		Source.network
	}
}

// sleep_margin_ms is the sleep bound's fixed margin, beside the network's NM timings (SYS-REQ-PWR-016)
pub const sleep_margin_ms = u32(1000)

// Keepers names the nodes that keep a network awake after the master released it (SYS-REQ-PWR-020).
// A network neither asked of by the master (no request, no keep) nor held by a reason's node is
// judged: once it has been so for the sleep bound (SYS-REQ-PWR-016: its NM repeat, timeout and
// wait-sleep times, and sleep_margin_ms), the nodes requesting it then are named, and any that join
// them while it stays requested. The judgment ends at the first activation nobody requests it,
// within the bound or past it, so a node that wakes it later is not named; one that ends within the
// bound names nobody. The names stay readable until the next judgment ends.
pub struct Keepers {
mut:
	quiet_at [4]u32 // the first activation the network was neither asked of nor held
	phase    [4]Phase
pub mut:
	named [4]u64 // per network, a bit per NM node id (0..63)
}

enum Phase as u8 {
	kept    // asked of or held
	waiting // for the bound
	judging
	judged
}

// note reads one activation at `now`: `kept` the networks the master's demand requests or keeps,
// or a held reason's node holds (a bit each, as Nets numbers them), per network the nodes whose NM
// frames request it (`heard[i]` for bit i), and per network repeat_ms + timeout_ms + wait_sleep_ms.
pub fn (mut k Keepers) note(now u32, kept u32, heard [4]u64, nm_sleep_ms [4]u32) {
	for i in 0 .. heard.len {
		if kept & (u32(1) << i) != 0 {
			k.phase[i] = .kept
			continue
		}
		match k.phase[i] {
			.kept {
				k.quiet_at[i] = now
				k.phase[i] = .waiting
			}
			.waiting {
				if heard[i] == 0 {
					k.named[i] = 0
					k.phase[i] = .judged
				} else if now - k.quiet_at[i] >= nm_sleep_ms[i] + sleep_margin_ms {
					k.named[i] = heard[i]
					k.phase[i] = .judging
				}
			}
			.judging {
				if heard[i] == 0 {
					k.phase[i] = .judged
				}
				k.named[i] |= heard[i]
			}
			.judged {}
		}
	}
}
