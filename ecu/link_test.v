module ecu

// @verifies REQ-ECU-009, REQ-ECU-010, REQ-ECU-011, REQ-ECU-016, REQ-ECU-017

fn test_a_command_round_trips_through_its_lanes() {
	for m in [Mode.startup, .run, .prepare_sleep, .sleep, .shutdown] {
		c := Command{
			ident: Ident{
				boot: 0xDEADBEEF
				wake: 7
			}
			seq:   0xFFFF_FFFF
			mode:  m
		}
		got := command_of(c.lanes()) or { panic('${m} did not round-trip') }
		assert got == c
	}
}

fn test_a_zeroed_or_foreign_command_cell_commands_nothing() {
	if _ := command_of([u32(1), 0, 0, 1]!) {
		assert false, 'seq 0 commands nothing'
	}
	if _ := command_of([u32(1), 0, 1, 5]!) {
		assert false, 'a mode no Mode names'
	}
}

fn test_an_ack_round_trips_through_its_lanes() {
	a := Ack{
		core:  3
		ident: Ident{
			boot: 9
			wake: 2
		}
		seq:   41
	}
	got := ack_of(3, a.lanes()) or { panic('the ack did not round-trip') }
	assert got == a
	if _ := ack_of(3, [u32(9), 2, 0]!) {
		assert false, 'seq 0 acknowledges nothing'
	}
}

fn test_mem_link_reads_nothing_before_the_first_write() {
	mut k := MemLink{}
	if _ := k.command() {
		assert false
	}
	if _ := k.ack(1) {
		assert false
	}
	if _ := k.ack(max_cores) {
		assert false
	}
	k.acknowledge(Ack{ core: -1, seq: 1 })
	k.acknowledge(Ack{ core: max_cores, seq: 1 })
	for i in 0 .. max_cores {
		if _ := k.ack(i) {
			assert false, 'a core outside the link writes no cell'
		}
	}
}

fn test_mem_link_carries_the_last_value() {
	mut k := MemLink{}
	c := new_coordinator(2, 1000, 5, 0)
	k.publish(c.cmd)
	assert k.command() or { panic('none') } == c.cmd
	a := Ack{
		core:  1
		ident: c.cmd.ident
		seq:   c.cmd.seq
	}
	k.acknowledge(a)
	assert k.ack(1) or { panic('none') } == a
	if _ := k.ack(0) {
		assert false, 'only core 1 acknowledged'
	}
}

// a participant on its own thread: take each command it reads once, acknowledge it, until
// `stop` is raised; returns what it took
fn participant_thread(k &MemLink, core int, boot u32, stop &u32) []Command {
	mut p := Participant{
		core: core
		boot: boot
	}
	mut taken := []Command{}
	mut lk := unsafe { k }
	for C.atomic_load_u32(voidptr(stop)) == 0 {
		c := lk.command() or { continue }
		if p.take(c) {
			taken << c
			lk.acknowledge(p.ack())
		}
	}
	return taken
}

// drive steps the coordinator under `d`, collecting acknowledgements from the link, until it
// is idle; every new command is published
fn drive(mut c Coordinator, mut k MemLink, d Demand, mut now &u64) {
	for _ in 0 .. 10_000_000 {
		for i in 0 .. c.n {
			if a := k.ack(i) {
				c.ack(a, *now)
			}
		}
		seq := c.cmd.seq
		pr := c.step(d, *now)
		assert pr != .failed
		if c.cmd.seq != seq {
			k.publish(c.cmd)
		}
		if pr == .idle {
			return
		}
		unsafe {
			*now += 1
		}
	}
	assert false, 'the cores never acknowledged'
}

// The whole cycle with every participant on a thread of its own, reading the command and
// writing its acknowledgement through the link: Run only once each has acknowledged startup,
// and each command taken exactly once by each, in order.
fn test_a_cycle_over_the_link_with_a_thread_per_core() {
	n := 4
	mut k := &MemLink{}
	mut c := new_coordinator(n, u64(1) << 62, 11, 0)
	k.publish(c.cmd)
	stop := u32(0)
	mut ts := []thread []Command{}
	for i in 0 .. n {
		ts << spawn participant_thread(k, i, 11, &stop)
	}
	mut now := u64(0)
	drive(mut c, mut k, Demand{ init_done: true, network_busy: true }, mut &now)
	assert c.mode == .run
	drive(mut c, mut k, Demand{ init_done: true }, mut &now)
	assert c.mode == .sleep
	drive(mut c, mut k, Demand{ init_done: true, wakeup: true }, mut &now)
	assert c.mode == .run
	assert c.cmd.ident.wake == 1
	drive(mut c, mut k, Demand{ init_done: true, network_busy: true, shutdown_req: true }, mut
		&now)
	assert c.mode == .shutdown
	C.atomic_store_u32(voidptr(&stop), 1)
	for t in ts {
		taken := t.wait()
		// startup, run, prepare_sleep, sleep, run (the wake), shutdown: every transition waits for
		// every core, so each took all six
		assert taken.len == 6, 'core took ${taken.len} of 6 commands'
		assert taken.last() == c.cmd
		for j in 1 .. taken.len {
			prev := taken[j - 1]
			cur := taken[j]
			assert cur.ident.wake > prev.ident.wake
				|| (cur.ident.wake == prev.ident.wake && cur.seq > prev.seq), 'each command once, in order'
		}
	}
}

fn tear_writer(k &MemLink, n u32) {
	mut lk := unsafe { k }
	for i in u32(1) .. n {
		lk.acknowledge(Ack{
			core:  2
			ident: Ident{
				boot: i
				wake: i * u32(2654435761)
			}
			seq:   ~i
		})
	}
}

// a reader on another thread takes every acknowledgement whole: all three lanes from one write
fn test_a_reader_never_takes_a_half_written_cell() {
	mut k := &MemLink{}
	n := u32(300_000)
	t := spawn tear_writer(k, n)
	mut reads := 0
	mut last := u32(0)
	for {
		if a := k.ack(2) {
			reads++
			assert a.ident.wake == a.ident.boot * u32(2654435761) && a.seq == ~a.ident.boot, 'torn'
			assert a.ident.boot >= last, 'never an older value'
			last = a.ident.boot
			if last == n - 1 {
				break
			}
		}
	}
	t.wait()
	assert reads > 0
}

// The whole cycle with core 0 in the manager's own loop, as a generated image runs it, and every
// other core on a thread of its own over the link: core 0 takes each command directly, writes for a
// prepare-sleep only once every other core has acknowledged it, and acknowledges it last.
fn test_a_cycle_over_the_link_with_core_0_last() {
	n := 4
	mut k := &MemLink{}
	mut c := new_coordinator(n, u64(1) << 62, 13, 0)
	k.publish(c.cmd)
	stop := u32(0)
	mut ts := []thread []Command{}
	for i in 1 .. n {
		ts << spawn participant_thread(k, i, 13, &stop)
	}
	mut self := Participant{
		core: 0
		boot: 13
	}
	mut writes := 0
	mut now := u64(0)
	for d in [Demand{
		init_done:    true
		network_busy: true
	}, Demand{
		init_done: true
	}, Demand{
		init_done: true
		wakeup:    true
	}] {
		for _ in 0 .. 10_000_000 {
			for i in 1 .. n {
				if a := k.ack(i) {
					c.ack(a, now)
				}
			}
			if self.take(c.cmd) && !self.work_due() {
				assert c.ack(self.ack(), now)
			}
			if c.write_due(self) {
				assert c.others_acked(0), 'written after every other core'
				self.finish()
				writes++
				assert c.ack(self.ack(), now)
			}
			seq := c.cmd.seq
			pr := c.step(d, now)
			assert pr != .failed
			if c.cmd.seq != seq {
				k.publish(c.cmd)
			}
			if pr == .idle {
				break
			}
			now++
		}
	}
	assert c.mode == .run && c.cmd.ident.wake == 1
	assert writes == 1, 'one prepare-sleep, one write'
	C.atomic_store_u32(voidptr(&stop), 1)
	for t in ts {
		// startup, run, prepare_sleep, sleep, run (the wake)
		seen := t.wait()
		assert seen.len == 5
	}
}
