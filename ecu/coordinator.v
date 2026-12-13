module ecu

// Coordinator — the ECU manager's side of the lifecycle across cores. It decides the
// ECU mode by `decide` and carries each change out as a COMMAND that every participating
// core acknowledges once it has done its part; the manager's own core is a participant
// like any other. How the command and the acknowledgements travel is the board's (xioc_n
// channels in shared memory on the H755; in-process, link.v's MemLink, single-writer
// latest-value cells); this file is only the rules. No-alloc: value types, a bitmask per core.

pub const max_cores = 8

// Ident names one startup or one wake: the boot's own value (a new one each boot) and
// a count of the times the cores left a sleep within it. A report carrying another Ident belongs to another
// startup or wake. REQ-ECU-016.
pub struct Ident {
pub:
	boot u32
	wake u32
}

// Command is what the manager publishes for every participant to read. seq 0 is never
// issued, so a zeroed cell commands nothing.
pub struct Command {
pub:
	ident Ident
	seq   u32
	mode  Mode
}

// Ack is a participant's report that it has done what command `seq` of `ident` asked.
// The acknowledgement of a startup command is that core's init complete.
pub struct Ack {
pub:
	core  int
	ident Ident
	seq   u32
}

pub enum Progress {
	idle    // every core has acknowledged the current command, and demand asks no change
	waiting // a command is waiting for acknowledgements
	failed  // a command was not acknowledged in time; `missing` names the cores
}

pub struct Coordinator {
pub:
	n        int // participating cores, the manager's own included (1..max_cores)
	limit_us u64 // the configured time a transition may take
pub mut:
	mode     Mode = .startup // the mode of the last command every core acknowledged
	cmd      Command // the command published now
	acked    u32     // cores that acknowledged `cmd`
	since_us u64     // when `cmd` was issued
	failed   u32     // the cores that had not acknowledged when `cmd` timed out; latched
	woken    bool    // a wake seen since the sleep command, held until Run is commanded
	// the cores whose persistent data the prepare-sleep write could not write, as the core holding
	// the store last reported it; cleared when prepare-sleep is commanded.
	// After `woken`, so the fields before it keep the offsets a debugger reads. REQ-ECU-021.
	unwritten u32
}

// new_coordinator starts the lifecycle: the startup command, under the boot's
// identity, goes to `n` cores (clamped to 1..max_cores).
pub fn new_coordinator(n int, limit_us u64, boot u32, now_us u64) Coordinator {
	cores := if n < 1 {
		1
	} else if n > max_cores {
		max_cores
	} else {
		n
	}
	return Coordinator{
		n:        cores
		limit_us: limit_us
		cmd:      Command{
			ident: Ident{
				boot: boot
			}
			seq:   1
			mode:  .startup
		}
		since_us: now_us
	}
}

fn (c &Coordinator) all() u32 {
	return u32((u64(1) << u64(c.n)) - 1)
}

// pending reports whether a command still waits for an acknowledgement.
pub fn (c &Coordinator) pending() bool {
	return c.acked != c.all()
}

// others_acked reports whether every participant but `core` has acknowledged the current
// command: the core holding the store writes their data only once each has done its part.
pub fn (c &Coordinator) others_acked(core int) bool {
	mut others := c.all()
	if core >= 0 && core < c.n {
		others &= ~(u32(1) << u32(core))
	}
	return c.acked & others == others
}

// write_due reports whether participant `p` — the core holding the store — writes every core's
// persistent data now: it took the current command, a prepare-sleep, has not written for it yet,
// and every other core has acknowledged it or the transition failed (then it writes what it has,
// REQ-ECU-019).
pub fn (c &Coordinator) write_due(p Participant) bool {
	return p.work_due() && p.last.ident == c.cmd.ident && p.last.seq == c.cmd.seq
		&& (c.others_acked(p.core) || c.failed != 0)
}

// note_unwritten records which cores' persistent data the prepare-sleep write could not write,
// replacing what an earlier write of the same transition reported (a retry). REQ-ECU-021.
pub fn (mut c Coordinator) note_unwritten(mask u32) {
	c.unwritten = mask & c.all()
}

// waiting reports whether a transition is live: a command waits for an acknowledgement and has not
// failed. After a failure nothing is waited for (an acknowledgement is ignored) until the caller
// resets the ECU.
pub fn (c &Coordinator) waiting() bool {
	return c.failed == 0 && c.pending()
}

// missing names the cores that have not acknowledged the current command: after a
// timeout, the ones that had not when it expired. REQ-ECU-013.
pub fn (c &Coordinator) missing() u32 {
	if c.failed != 0 {
		return c.failed
	}
	return c.all() & ~c.acked
}

fn (mut c Coordinator) issue(m Mode, now_us u64) {
	mut seq := c.cmd.seq + 1
	if seq == 0 {
		seq = 1
	}
	mut ident := c.cmd.ident
	if c.cmd.mode == .sleep && m != .sleep { // the cores leave a sleep command, done or not
		ident = Ident{
			boot: ident.boot
			wake: ident.wake + 1
		}
	}
	c.cmd = Command{
		ident: ident
		seq:   seq
		mode:  m
	}
	c.acked = 0
	c.since_us = now_us
	if m != .sleep {
		c.woken = false
	}
	if m == .prepare_sleep {
		c.unwritten = 0
	}
}

// is_abort says whether `next` may replace the unacknowledged command `cur`: a
// shutdown replaces any command but a shutdown, and Run replaces a prepare-sleep. Any
// other command waits for every acknowledgement. REQ-ECU-012.
pub fn is_abort(cur Mode, next Mode) bool {
	return (next == .shutdown && cur != .shutdown) || (cur == .prepare_sleep && next == .run)
}

// start counts the current command's time from `now_us`. A manager that publishes the startup
// command before its clock runs (a kernel that clears the cycle counter as it starts) starts it
// once it can step, so the transition is timed from when the cores can act on it.
pub fn (mut c Coordinator) start(now_us u64) {
	c.since_us = now_us
}

fn (c &Coordinator) elapsed(now_us u64) u64 {
	return if now_us > c.since_us { now_us - c.since_us } else { 0 }
}

// ack records a participant's acknowledgement received at `now_us`. One for another
// command or identity, from a core that does not take part, or after the command's
// time has run out is ignored; the result says whether it counted. REQ-ECU-013,
// REQ-ECU-016.
pub fn (mut c Coordinator) ack(a Ack, now_us u64) bool {
	if a.core < 0 || a.core >= c.n || a.ident != c.cmd.ident || a.seq != c.cmd.seq
		|| c.failed != 0 || c.elapsed(now_us) >= c.limit_us {
		return false
	}
	c.acked |= u32(1) << u32(a.core)
	return true
}

// step advances the lifecycle from the demand at `now_us` (a monotonic clock, the one
// `ack` is given):
//   - while a command waits, only an abort replaces it (REQ-ECU-012), so a wake or a
//     network request before the sleep command returns every core to Run (REQ-ECU-022);
//   - a command past its time with a core missing fails, naming them (REQ-ECU-013). The
//     failure is latched: the caller resets the ECU (REQ-ECU-014, REQ-ECU-029);
//   - once every core has acknowledged, the command's mode is the ECU's (REQ-ECU-010),
//     so Run follows only a startup every core acknowledged (REQ-ECU-017), and the
//     next change `decide` asks for is commanded to every core (REQ-ECU-009).
pub fn (mut c Coordinator) step(d Demand, now_us u64) Progress {
	if c.failed != 0 {
		return .failed
	}
	// a wake pulse during or after the sleep command is not lost because it ended
	// before the command completed (REQ-ECU-022)
	if c.cmd.mode == .sleep && d.wakeup {
		c.woken = true
	}
	dd := Demand{
		...d
		wakeup: d.wakeup || c.woken
	}
	if c.pending() {
		next := decide(c.mode, dd)
		if next != c.cmd.mode && is_abort(c.cmd.mode, next) {
			c.issue(next, now_us)
			return .waiting
		}
		if c.elapsed(now_us) >= c.limit_us {
			c.failed = c.all() & ~c.acked
			return .failed
		}
		return .waiting
	}
	c.mode = c.cmd.mode
	next := decide(c.mode, dd)
	if next == c.mode {
		return .idle
	}
	c.issue(next, now_us)
	return .waiting
}

// Participant — a core's side: it takes each command once, however often the cell it
// reads is read again, and acknowledges the last one it took. It is bound to the boot
// whose release started it, and takes no other boot's command; a new boot restarts the
// core, and with it the participant. REQ-ECU-011.
pub struct Participant {
pub:
	core int
	boot u32 // the boot identity its release carried
pub mut:
	last Command // the last command taken
	done Command // the last command whose work this core finished (`finish`)
}

// take returns true the first time it is given a command of its boot, and never for
// one older than the last it took (an older wake, or within the same wake an older
// seq): a stale read of the cell is not taken again.
pub fn (mut p Participant) take(c Command) bool {
	if c.seq == 0 || c.ident.boot != p.boot {
		return false
	}
	if p.last.seq != 0 {
		if c.ident.wake < p.last.ident.wake {
			return false
		}
		if c.ident.wake == p.last.ident.wake && i32(c.seq - p.last.seq) <= 0 {
			return false
		}
	}
	p.last = c
	return true
}

// ack is this core's acknowledgement of the last command it took, sent once it has
// done what the command asked.
pub fn (p &Participant) ack() Ack {
	return Ack{
		core:  p.core
		ident: p.last.ident
		seq:   p.last.seq
	}
}

// work_due reports whether this core took a prepare-sleep and has not finished the work it
// asks of it (on the core holding the store, writing every core's persistent data).
pub fn (p &Participant) work_due() bool {
	return p.last.seq != 0 && p.last.mode == .prepare_sleep && p.done != p.last
}

// finish records that this core did the work the last command it took asks of it.
pub fn (mut p Participant) finish() {
	p.done = p.last
}
