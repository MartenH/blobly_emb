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
		assert c.ack(p.ack())
	}
}

fn participants(n int) []Participant {
	mut ps := []Participant{}
	for i in 0 .. n {
		ps << Participant{
			core: i
		}
	}
	return ps
}

fn test_one_core_runs_the_whole_cycle() {
	mut c := new_coordinator(1, limit, 7, 0)
	mut ps := participants(1)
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
	mut ps := participants(3)
	for i in 0 .. 2 {
		ps[i].take(c.cmd)
		c.ack(ps[i].ack())
	}
	assert c.step(awake, 10) == .waiting
	assert c.cmd.mode == .startup, 'Run before core 2 reported init complete'
	ps[2].take(c.cmd)
	c.ack(ps[2].ack())
	c.step(awake, 20)
	assert c.cmd.mode == .run
}

fn test_timeout_names_the_missing_cores() {
	mut c := new_coordinator(4, limit, 1, 0)
	mut ps := participants(4)
	for i in [0, 2] {
		ps[i].take(c.cmd)
		c.ack(ps[i].ack())
	}
	assert c.step(awake, limit - 1) == .waiting
	assert c.step(awake, limit) == .failed
	assert c.missing() == 0b1010
	ps[1].take(c.cmd)
	assert !c.ack(ps[1].ack()), 'an acknowledgement after the failure does not count'
	assert c.step(awake, limit + 10) == .failed
}

fn test_wake_during_prepare_sleep_returns_to_run() {
	mut c := new_coordinator(2, limit, 1, 0)
	mut ps := participants(2)
	ack_all(mut c, mut ps)
	c.step(awake, 10)
	ack_all(mut c, mut ps)
	c.step(awake, 20)
	c.step(idle_d, 30)
	assert c.cmd.mode == .prepare_sleep
	ps[0].take(c.cmd)
	c.ack(ps[0].ack()) // core 1 still quiescing
	c.step(awake, 40)
	assert c.cmd.mode == .run, 'a network request before the sleep command aborts it'
	assert !c.ack(Ack{ core: 1, ident: c.cmd.ident, seq: c.cmd.seq - 1 })
	ack_all(mut c, mut ps)
	assert c.step(awake, 50) == .idle
	assert c.mode == .run
}

fn test_shutdown_during_startup_aborts_it() {
	mut c := new_coordinator(2, limit, 1, 0)
	c.step(Demand{ shutdown_req: true }, 10)
	assert c.cmd.mode == .shutdown
}

fn test_only_an_abort_replaces_a_command() {
	mut c := new_coordinator(2, limit, 1, 0)
	mut ps := participants(2)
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
	}, seq: 1 })
	assert !c.ack(Ack{ core: 2, ident: c.cmd.ident, seq: 1 })
	assert !c.ack(Ack{ core: -1, ident: c.cmd.ident, seq: 1 })
	assert c.acked == 0
}

fn test_a_command_read_again_is_taken_once() {
	mut p := Participant{
		core: 0
	}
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
	assert p.take(Command{ ...cmd, ident: Ident{
		boot: 3
		wake: 1
	} }), 'the same seq after a wake is a new command'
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

fn run_scenario(seed u64) {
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
			}
		}
	}
	hang_at := if r.chance(25) { r.below(40) } else { -1 }
	mut d := random_demand(mut r)
	mut published := map[string]bool{}
	published[key(c.cmd.ident, c.cmd.seq)] = true
	mut startup_done := false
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
			if s.done_at != 0 && now >= s.done_at && !s.hung {
				s.sent = s.p.ack()
				s.arrive = now + u64(r.below(100)) + 1
				s.done_at = 0
			}
			if s.arrive != 0 && now >= s.arrive {
				if c.ack(s.sent) {
					s.reported = s.sent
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
			assert !c.ack(junk)
			assert c.acked == before
		}
		prev := c.cmd
		prev_pending := c.pending()
		prev_mode := c.mode
		prev_acked := c.acked
		prog := c.step(d, now)
		if prog == .failed {
			// REQ-ECU-013: only past the limit, naming exactly the cores missing
			assert now - c.since_us >= limit
			assert c.missing() == c.all() & ~prev_acked
			assert c.missing() != 0
			taken_once(sims)
			return
		}
		if c.mode != prev_mode {
			// REQ-ECU-010: a mode is the ECU's only once every core reported it done
			for s in sims {
				assert s.reported.ident == prev.ident && s.reported.seq == prev.seq
			}
			// REQ-ECU-017: Run follows a startup every core acknowledged
			if prev_mode == .startup {
				startup_done = true
			}
		}
		if c.mode == .run {
			assert startup_done
		}
		if c.cmd.seq != prev.seq {
			published[key(c.cmd.ident, c.cmd.seq)] = true
			// REQ-ECU-012: a waiting command is replaced only by an abort
			if prev_pending {
				assert is_abort(prev.mode, c.cmd.mode), '${prev.mode} replaced by ${c.cmd.mode}'
			}
			// REQ-ECU-022: no sleep command while anything still asks for the network
			if c.cmd.mode == .sleep {
				assert !d.any_demand() && !d.shutdown_req
			}
			// REQ-ECU-016: a wake is a new identity
			if c.cmd.ident != prev.ident {
				assert c.mode == .sleep
			}
		}
	}
	taken_once(sims)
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
	for seed in u64(1) .. 401 {
		run_scenario(seed)
	}
}
