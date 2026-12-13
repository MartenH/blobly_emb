module ecu

// @verifies REQ-ECU-007, REQ-ECU-009, REQ-ECU-010, REQ-ECU-011, REQ-ECU-012
// @verifies REQ-ECU-013, REQ-ECU-016, REQ-ECU-017, REQ-ECU-022

const limit = u64(1000)

const awake = Demand{
	init_done:    true
	network_busy: true
}

const idle_d = Demand{
	init_done: true
}

// ack_all has every core take the published command and acknowledge it.
fn ack_all(mut c Coordinator, mut ps []Participant) {
	for mut p in ps {
		p.take(c.cmd)
		assert c.ack(p.ack(), c.since_us)
	}
}

fn participants(c &Coordinator) []Participant {
	mut ps := []Participant{}
	for i in 0 .. c.n {
		ps << Participant{
			core: i
			boot: c.cmd.ident.boot
		}
	}
	return ps
}

fn test_one_core_runs_the_whole_cycle() {
	mut c := new_coordinator(1, limit, 7, 0)
	mut ps := participants(c)
	assert c.cmd.mode == .startup
	ack_all(mut c, mut ps)
	assert c.step(awake, 10) == .waiting
	assert c.cmd.mode == .run
	ack_all(mut c, mut ps)
	assert c.step(awake, 20) == .idle
	assert c.mode == .run
	assert c.step(idle_d, 30) == .waiting
	assert c.cmd.mode == .prepare_sleep
	ack_all(mut c, mut ps)
	assert c.step(idle_d, 40) == .waiting
	assert c.cmd.mode == .sleep
	ack_all(mut c, mut ps)
	assert c.step(idle_d, 50) == .idle
	assert c.mode == .sleep
	assert c.step(Demand{ init_done: true, wakeup: true }, 60) == .waiting
	assert c.cmd.mode == .run
	assert c.cmd.ident == Ident{
		boot: 7
		wake: 1
	}
}

fn test_run_waits_for_every_core_init() {
	mut c := new_coordinator(3, limit, 1, 0)
	mut ps := participants(c)
	for i in 0 .. 2 {
		ps[i].take(c.cmd)
		c.ack(ps[i].ack(), 0)
	}
	assert c.step(awake, 10) == .waiting
	assert c.cmd.mode == .startup, 'Run before core 2 reported init complete'
	ps[2].take(c.cmd)
	c.ack(ps[2].ack(), 15)
	c.step(awake, 20)
	assert c.cmd.mode == .run
}

fn test_timeout_names_the_missing_cores() {
	mut c := new_coordinator(4, limit, 1, 0)
	mut ps := participants(c)
	for i in [0, 2] {
		ps[i].take(c.cmd)
		c.ack(ps[i].ack(), 0)
	}
	assert c.step(awake, limit - 1) == .waiting
	assert c.step(awake, limit) == .failed
	assert c.missing() == 0b1010
	ps[1].take(c.cmd)
	assert !c.ack(ps[1].ack(), limit + 5), 'an acknowledgement after the failure does not count'
	assert c.step(awake, limit + 10) == .failed
}

fn test_wake_during_prepare_sleep_returns_to_run() {
	mut c := new_coordinator(2, limit, 1, 0)
	mut ps := participants(c)
	ack_all(mut c, mut ps)
	c.step(awake, 10)
	ack_all(mut c, mut ps)
	c.step(awake, 20)
	c.step(idle_d, 30)
	assert c.cmd.mode == .prepare_sleep
	ps[0].take(c.cmd)
	c.ack(ps[0].ack(), 35) // core 1 still quiescing
	c.step(awake, 40)
	assert c.cmd.mode == .run, 'a network request before the sleep command aborts it'
	assert !c.ack(Ack{ core: 1, ident: c.cmd.ident, seq: c.cmd.seq - 1 }, 40)
	ack_all(mut c, mut ps)
	assert c.step(awake, 50) == .idle
	assert c.mode == .run
}

fn test_a_wake_source_during_prepare_sleep_returns_to_run() {
	mut c := new_coordinator(2, limit, 1, 0)
	mut ps := participants(c)
	ack_all(mut c, mut ps)
	c.step(idle_d, 10)
	ack_all(mut c, mut ps)
	c.step(idle_d, 20)
	assert c.cmd.mode == .prepare_sleep
	c.step(Demand{ init_done: true, wakeup: true }, 30)
	assert c.cmd.mode == .run
}

fn test_a_late_acknowledgement_does_not_complete() {
	mut c := new_coordinator(1, limit, 1, 0)
	mut ps := participants(c)
	ps[0].take(c.cmd)
	assert !c.ack(ps[0].ack(), limit + 1)
	assert c.step(awake, limit + 2) == .failed
	assert c.missing() == 1
}

fn test_a_shutdown_at_the_deadline_is_commanded() {
	mut c := new_coordinator(2, limit, 1, 0)
	assert c.step(Demand{ shutdown_req: true }, limit) == .waiting
	assert c.cmd.mode == .shutdown
}

fn test_one_wake_is_one_identity() {
	mut c := new_coordinator(1, limit, 9, 0)
	mut ps := participants(c)
	for d in [idle_d, idle_d, idle_d] { // startup -> Run -> prepare-sleep -> sleep
		ack_all(mut c, mut ps)
		c.step(d, c.since_us + 1)
	}
	ack_all(mut c, mut ps)
	assert c.step(idle_d, c.since_us + 1) == .idle
	assert c.mode == .sleep
	c.step(Demand{ init_done: true, wakeup: true }, c.since_us + 1)
	assert c.cmd.ident.wake == 1
	c.step(Demand{ shutdown_req: true }, c.since_us + 1) // aborts the waking Run
	assert c.cmd.mode == .shutdown
	assert c.cmd.ident.wake == 1, 'the abort belongs to the same wake'
}

fn test_a_wake_while_sleep_is_acknowledged_is_kept() {
	mut c := new_coordinator(2, limit, 1, 0)
	mut ps := participants(c)
	for _ in 0 .. 3 { // startup -> Run -> prepare-sleep -> sleep
		ack_all(mut c, mut ps)
		c.step(idle_d, c.since_us + 1)
	}
	assert c.cmd.mode == .sleep
	ps[0].take(c.cmd)
	c.ack(ps[0].ack(), c.since_us + 1)
	assert c.step(Demand{ init_done: true, wakeup: true }, c.since_us + 2) == .waiting
	ps[1].take(c.cmd)
	c.ack(ps[1].ack(), c.since_us + 3)
	c.step(idle_d, c.since_us + 4) // the pulse has ended
	assert c.cmd.mode == .run, 'the wake was lost'
	ack_all(mut c, mut ps)
	c.step(idle_d, c.since_us + 1)
	assert c.cmd.mode == .prepare_sleep, 'the wake once served keeps the ECU awake'
}

fn test_shutdown_during_startup_aborts_it() {
	mut c := new_coordinator(2, limit, 1, 0)
	c.step(Demand{ shutdown_req: true }, 10)
	assert c.cmd.mode == .shutdown
}

fn test_only_an_abort_replaces_a_command() {
	mut c := new_coordinator(2, limit, 1, 0)
	mut ps := participants(c)
	ack_all(mut c, mut ps)
	c.step(idle_d, 10) // Run commanded
	ack_all(mut c, mut ps)
	c.step(idle_d, 20) // prepare-sleep commanded
	ack_all(mut c, mut ps)
	c.step(idle_d, 30) // committed: sleep commanded
	assert c.cmd.mode == .sleep
	seq := c.cmd.seq
	c.step(awake, 40) // a wake once committed waits for the sleep acknowledgements
	assert c.cmd.seq == seq && c.cmd.mode == .sleep
	ack_all(mut c, mut ps)
	c.step(awake, 50)
	assert c.cmd.mode == .run
	assert is_abort(.prepare_sleep, .run)
	assert is_abort(.startup, .shutdown)
	assert is_abort(.sleep, .shutdown)
	assert !is_abort(.shutdown, .shutdown)
	assert !is_abort(.sleep, .run)
	assert !is_abort(.run, .prepare_sleep)
}

fn test_a_foreign_identity_does_not_count() {
	mut c := new_coordinator(2, limit, 5, 0)
	assert !c.ack(Ack{ core: 0, ident: Ident{
		boot: 4
	}, seq: 1 }, 0)
	assert !c.ack(Ack{ core: 2, ident: c.cmd.ident, seq: 1 }, 0)
	assert !c.ack(Ack{ core: -1, ident: c.cmd.ident, seq: 1 }, 0)
	assert c.acked == 0
}

fn test_a_command_read_again_is_taken_once() {
	mut p := Participant{
		core: 0
		boot: 3
	}
	assert !p.take(Command{ ident: Ident{
		boot: 2
	}, seq: 9, mode: .startup }), 'another boot is never taken'
	cmd := Command{
		ident: Ident{
			boot: 3
		}
		seq:   4
		mode:  .run
	}
	assert p.take(cmd)
	assert !p.take(cmd)
	assert !p.take(Command{})
	assert !p.take(Command{ ...cmd, seq: 3 }), 'an older seq is a stale read'
	assert p.take(Command{ ...cmd, ident: Ident{
		boot: 3
		wake: 1
	} }), 'the same seq after a wake is a new command'
	assert !p.take(cmd), 'an older wake is a stale read'
}

fn test_core_count_is_clamped() {
	assert new_coordinator(0, limit, 1, 0).n == 1
	assert new_coordinator(max_cores + 1, limit, 1, 0).n == max_cores
	assert new_coordinator(max_cores, limit, 1, 0).all() == 0xFF
}

// --- the model -----------------------------------------------------------------
// The coordinator driven through random interleavings: each core reads the published
// cell when it likes (often more than once), finishes its part after a random delay,
// and its acknowledgement arrives after another; one core may hang; stale and foreign
// acknowledgements are injected; demand moves at random. After every step, the promises.

struct Rng {
mut:
	s u64
}

fn (mut r Rng) next() u64 {
	r.s ^= r.s << 13
	r.s ^= r.s >> 7
	r.s ^= r.s << 17
	return r.s
}

fn (mut r Rng) below(n int) int {
	return int(r.next() % u64(n))
}

fn (mut r Rng) chance(pct int) bool {
	return r.below(100) < pct
}

struct SimCore {
mut:
	p        Participant
	done_at  u64 // when its part of the command taken is done; 0 = nothing in hand
	sent     Ack // the acknowledgement in flight
	arrive   u64 // when it reaches the manager; 0 = none in flight
	hung     bool
	taken    map[string]int // times each (ident, seq) was taken
	reported Ack // the last acknowledgement that reached the manager
}

fn key(i Ident, seq u32) string {
	return '${i.boot}/${i.wake}/${seq}'
}

fn random_demand(mut r Rng) Demand {
	return Demand{
		init_done:    r.chance(80)
		network_busy: r.chance(50)
		diag_active:  r.chance(10)
		wakeup:       r.chance(20)
		shutdown_req: r.chance(2)
	}
}

fn run_scenario(seed u64) int {
	mut writes := 0
	mut r := Rng{
		s: seed * 2654435761 + 1
	}
	n := [1, 2, 4, 8][r.below(4)]
	mut now := u64(0)
	mut c := new_coordinator(n, limit, u32(seed), now)
	mut sims := []SimCore{}
	for i in 0 .. n {
		sims << SimCore{
			p: Participant{
				core: i
				boot: u32(seed)
			}
		}
	}
	hang_at := if r.chance(25) { r.below(40) } else { -1 }
	mut d := random_demand(mut r)
	mut wake_owed := false
	mut published := map[string]bool{}
	published[key(c.cmd.ident, c.cmd.seq)] = true
	for tick in 0 .. 400 {
		now += u64(1 + r.below(60))
		if tick == hang_at {
			sims[r.below(n)].hung = true
		}
		if r.chance(15) {
			d = random_demand(mut r)
		}
		for mut s in sims {
			// read the cell, perhaps again
			if r.chance(60) && s.p.take(c.cmd) {
				k := key(s.p.last.ident, s.p.last.seq)
				assert published[k], 'took a command that was never published'
				s.taken[k] = s.taken[k] + 1
				s.done_at = now + u64(r.below(300)) + 1
			}
			// core 0 holds the store: it does a prepare-sleep's work, and acknowledges it, only
			// after every other core acknowledged, or once the transition failed
			if s.done_at != 0 && now >= s.done_at && !s.hung
				&& (s.p.core != 0 || !s.p.work_due() || c.write_due(s.p)) {
				if s.p.core == 0 && s.p.work_due() {
					assert s.p.last == c.cmd, 'the write is for the command published now'
					s.p.finish()
					assert !s.p.work_due()
					writes++
				}
				s.sent = s.p.ack()
				s.arrive = now + u64(r.below(100)) + 1
				s.done_at = 0
			}
			if s.arrive != 0 && now >= s.arrive {
				if c.ack(s.sent, now) {
					s.reported = s.sent
					if s.p.core == 0 && c.cmd.mode == .prepare_sleep {
						assert c.acked == c.all(), 'core 0 acknowledged a prepare-sleep before another core'
					}
				}
				s.arrive = 0
			}
		}
		// stale and foreign acknowledgements never count (REQ-ECU-016)
		if r.chance(20) {
			before := c.acked
			junk := match r.below(3) {
				0 { Ack{
						core:  r.below(n)
						ident: Ident{
							boot: c.cmd.ident.boot + 1
							wake: c.cmd.ident.wake
						}
						seq:   c.cmd.seq
					} }
				1 { Ack{
						core:  r.below(n)
						ident: c.cmd.ident
						seq:   c.cmd.seq - 1
					} }
				else { Ack{
						core:  n + r.below(4)
						ident: c.cmd.ident
						seq:   c.cmd.seq
					} }
			}
			assert !c.ack(junk, now)
			assert c.acked == before
		}
		if c.cmd.mode == .sleep && d.wakeup {
			wake_owed = true
		}
		prev := c.cmd
		prev_pending := c.pending()
		prev_acked := c.acked
		prog := c.step(d, now)
		if prog == .failed {
			// REQ-ECU-013: only past the limit, naming exactly the cores missing
			assert now - c.since_us >= limit
			assert c.missing() == c.all() & ~prev_acked
			assert c.missing() != 0
			// a failed prepare-sleep still has core 0 write what it holds (REQ-ECU-019)
			if sims[0].p.work_due() && sims[0].p.last == c.cmd {
				assert c.write_due(sims[0].p)
			}
			taken_once(sims)
			return writes
		}
		// REQ-ECU-022: a wake seen during the sleep command is never dropped
		if prog == .idle {
			assert !(c.mode == .sleep && wake_owed)
		}
		if c.cmd.seq != prev.seq {
			if c.cmd.mode != .sleep {
				wake_owed = false
			}
			published[key(c.cmd.ident, c.cmd.seq)] = true
			if prev_pending {
				// REQ-ECU-012: a waiting command is replaced only by an abort
				assert is_abort(prev.mode, c.cmd.mode), '${prev.mode} replaced by ${c.cmd.mode}'
			} else {
				// REQ-ECU-010: a command is complete, and the next one issued, only once
				// every core reported it done — so Run follows a startup every core
				// reported (REQ-ECU-017)
				for s in sims {
					assert s.reported.ident == prev.ident && s.reported.seq == prev.seq
				}
				assert c.mode == prev.mode
			}
			// REQ-ECU-022: no sleep command while anything still asks for the network
			if c.cmd.mode == .sleep {
				assert !d.any_demand() && !d.wakeup && !d.shutdown_req
			}
			// REQ-ECU-016: a wake is a new identity
			if c.cmd.ident != prev.ident {
				assert prev.mode == .sleep // the cores leave a sleep command, finished or not
			}
		}
	}
	taken_once(sims)
	return writes
}

// REQ-ECU-011: no core took a command twice
fn taken_once(sims []SimCore) {
	for s in sims {
		for _, times in s.taken {
			assert times == 1
		}
	}
}

fn test_model() {
	mut writes := 0
	for seed in u64(1) .. 401 {
		writes += run_scenario(seed)
	}
	assert writes > 100, 'core 0 wrote for ${writes} prepare-sleeps: the model exercises too few'
}

fn test_start_times_the_command_from_then() {
	mut c := new_coordinator(2, limit, 7, 0)
	c.start(5000)
	mut ps := participants(c)
	ps[0].take(c.cmd)
	assert c.ack(ps[0].ack(), 5000 + limit - 1), 'within its time, counted from the start'
	assert c.step(awake, 5000 + limit - 1) == .waiting
	assert c.step(awake, 5000 + limit) == .failed
	assert c.missing() == u32(0b10)
}

fn test_waiting_ends_with_a_failure() {
	mut c := new_coordinator(2, limit, 7, 0)
	assert c.waiting()
	assert c.step(awake, limit) == .failed
	assert c.pending(), 'core 1 never acknowledged'
	assert !c.waiting(), 'nothing is waited for once it failed'
	mut p := Participant{
		core: 1
		boot: 7
	}
	p.take(c.cmd)
	assert !c.ack(p.ack(), limit + 1), 'a late acknowledgement is ignored'
	assert !c.waiting()
}

fn test_others_acked_leaves_out_one_core_at_any_count() {
	for n in 1 .. max_cores + 1 {
		for out in 0 .. n {
			mut c := new_coordinator(n, limit, 7, 0)
			mut ps := participants(c)
			assert c.others_acked(out) == (n == 1), 'nothing acknowledged yet'
			for mut p in ps {
				if p.core != out {
					p.take(c.cmd)
					assert c.ack(p.ack(), 0)
				}
			}
			assert c.others_acked(out), '${n} cores, all but core ${out}'
			for other in 0 .. n {
				if other != out {
					assert !c.others_acked(other), 'core ${out} has not acknowledged'
				}
			}
			assert !c.others_acked(-1) && !c.others_acked(n), 'a core outside leaves none out'
		}
	}
}

// a coordinator of `n` cores that has just commanded prepare-sleep, and its participants
fn at_prepare_sleep(n int) (Coordinator, []Participant) {
	mut c := new_coordinator(n, limit, 7, 0)
	mut ps := participants(c)
	ack_all(mut c, mut ps)
	assert c.step(awake, 10) == .waiting
	ack_all(mut c, mut ps)
	assert c.step(awake, 20) == .idle
	assert c.step(idle_d, 30) == .waiting
	assert c.cmd.mode == .prepare_sleep
	return c, ps
}

fn test_the_write_waits_for_the_other_cores() {
	mut c, mut ps := at_prepare_sleep(3)
	assert !ps[0].work_due() && !c.write_due(ps[0]), 'not taken yet'
	ps[0].take(c.cmd)
	assert ps[0].work_due()
	assert !c.write_due(ps[0]), 'no other core has acknowledged'
	ps[1].take(c.cmd)
	assert c.ack(ps[1].ack(), 31)
	assert !c.write_due(ps[0]), 'core 2 has not'
	ps[2].take(c.cmd)
	assert c.ack(ps[2].ack(), 32)
	assert c.write_due(ps[0])
	ps[0].finish()
	assert !ps[0].work_due() && !c.write_due(ps[0]), 'written once'
	assert c.ack(ps[0].ack(), 33)
	assert c.step(idle_d, 34) == .waiting
	assert c.cmd.mode == .sleep
	ps[0].take(c.cmd)
	assert !ps[0].work_due(), 'a sleep command asks no write'
}

fn test_a_failed_prepare_sleep_still_writes() {
	mut c, mut ps := at_prepare_sleep(2)
	ps[0].take(c.cmd)
	assert !c.write_due(ps[0])
	assert c.step(idle_d, 30 + limit) == .failed
	assert c.missing() == u32(0b11)
	assert c.write_due(ps[0]), 'core 1 never acknowledged: core 0 writes what it holds'
}

fn test_an_aborted_prepare_sleep_asks_no_write() {
	mut c, mut ps := at_prepare_sleep(2)
	ps[0].take(c.cmd)
	ps[1].take(c.cmd)
	assert c.ack(ps[1].ack(), 31)
	assert c.step(awake, 32) == .waiting, 'the network is asked for again'
	assert c.cmd.mode == .run
	assert ps[0].work_due(), 'core 0 has not read the abort yet'
	assert !c.write_due(ps[0]), 'its prepare-sleep was replaced'
	ps[0].take(c.cmd)
	assert !ps[0].work_due()
}

fn test_unwritten_is_masked_and_cleared_by_the_next_prepare_sleep() {
	mut c, mut ps := at_prepare_sleep(2)
	c.note_unwritten(0xFF)
	assert c.unwritten == u32(0b11), 'only the participants'
	c.note_unwritten(0b10)
	assert c.unwritten == u32(0b10), 'a retry replaces the first result'
	ack_all(mut c, mut ps)
	assert c.step(idle_d, 40) == .waiting
	assert c.cmd.mode == .sleep
	assert c.unwritten == u32(0b10), 'kept through the sleep command'
	ack_all(mut c, mut ps)
	assert c.step(Demand{ init_done: true, wakeup: true }, 50) == .waiting
	assert c.cmd.mode == .run
	assert c.unwritten == u32(0b10), 'and through Run'
	ack_all(mut c, mut ps)
	assert c.step(idle_d, 60) == .waiting
	assert c.cmd.mode == .prepare_sleep
	assert c.unwritten == 0, 'cleared by the next prepare-sleep'
}
