module main

// @verifies REQ-ECU-009, REQ-ECU-010, REQ-ECU-011, REQ-ECU-016, REQ-ECU-017
// The lifecycle link (boards/common/xcore_owner.c, xcore_sat.c) on a two-core board's cells (the
// H755's; the S32K358's with -d xcore_s32k358, which xcore_boards_test.v runs), on the host:
// the owner-written window and the acknowledgement cells are ordinary arrays (testdata/xcore_gen.h).
// The real ecu.Coordinator drives the owner's side and an ecu.Participant the satellite's, every
// value crossing as the lanes ecu/link.v encodes. Covered: a satellite takes part under the owner
// nonce its release carried (and none for a release it has not taken, or one an owner boot since
// has cleared), startup completes only once it has acknowledged, a command read again
// is taken once, a new owner boot leaves no earlier command or acknowledgement standing, a
// different build reads no command, and each core writes only its own cell.
import ecu

#flag -I @VMODROOT/tools/xioc/testdata
$if xcore_s32k358 ? {
	#flag -I @VMODROOT/boards/s32k358frdm
} $else $if xcore_linux ? {
	#flag -I @VMODROOT/boards/linux
} $else {
	#flag -I @VMODROOT/boards/h755zi
}
#flag -I @VMODROOT/boards/common
#include "xcore_gen.h"
#include "xcore_owner.c"
#include "xcore_sat.c"

fn C.xcore_owner_begin()
fn C.xcore_owner_commit()
fn C.xcore_owner_nonce() u32
fn C.xcore_life_pub(lanes &u32)
fn C.xcore_life_ack_read(core int, st &u32) int
fn C.xcore_sat_boot() u32
fn C.xcore_life_cmd_read(st &u32) int
fn C.xcore_life_ack_init(core int)
fn C.xcore_life_ack_pub(core int, lanes &u32)
fn C.xcore_test_sram() &u32
fn C.xcore_test_life_acks() &u32
fn C.xcore_clk_release(id u32)
fn C.xcore_clk_take()
fn C.xcore_clk_waiting() u32
fn C.xcore_clk_retract()
fn C.xcore_wait_clocks()
fn C.xcore_load_pub(core int, pm u16)
fn C.xcore_load_get(core int) u16
fn C.xcore_test_clk_cells() &u32
fn C.xioc_n_init(c voidptr, words u32, seed u32)
fn C.xioc_n_write(c voidptr, words u32, src &u32)

const limit = u64(1_000_000)

fn owner_boot() u32 {
	C.xcore_owner_begin()
	C.xcore_owner_commit()
	return C.xcore_owner_nonce()
}

// the owner: the coordinator, its reader state per satellite core, and its own core's participant
struct Owner {
mut:
	c    ecu.Coordinator
	st   [ecu.max_cores][4]u32
	self ecu.Participant
}

fn new_owner(n int, now u64) Owner {
	boot := owner_boot()
	mut o := Owner{
		c:    ecu.new_coordinator(n, limit, boot, now)
		self: ecu.Participant{
			core: 0
			boot: boot
		}
	}
	o.publish()
	C.xcore_clk_release(boot) // the satellite's release carries this boot's identity
	return o
}

fn (mut o Owner) publish() {
	l := o.c.cmd.lanes()
	C.xcore_life_pub(&l[0])
	if o.self.take(o.c.cmd) {
		assert o.c.ack(o.self.ack(), o.c.since_us)
	}
}

fn (mut o Owner) step(d ecu.Demand, now u64) ecu.Progress {
	for core in 1 .. o.c.n {
		if C.xcore_life_ack_read(core, &o.st[core][0]) == 1 {
			if a := ecu.ack_of(core, [o.st[core][1], o.st[core][2], o.st[core][3]]!) {
				o.c.ack(a, now)
			}
		}
	}
	seq := o.c.cmd.seq
	pr := o.c.step(d, now)
	if o.c.cmd.seq != seq {
		o.publish()
	}
	return pr
}

// a satellite: released under the nonce, its participant, its command reader state
struct Sat {
mut:
	p     ecu.Participant
	st    [6]u32
	taken int
}

// the satellite takes the release, then binds the identity it carried
// (the window has one satellite, so one cell for what is taken: a further core of this test's boot
// finds the release taken already)
fn release(core int) Sat {
	if C.xcore_clk_waiting() != 0 {
		C.xcore_clk_take()
	}
	boot := C.xcore_sat_boot()
	C.xcore_life_ack_init(core)
	return Sat{
		p: ecu.Participant{
			core: core
			boot: boot
		}
	}
}

// one pass: read the command, take it if new, acknowledge it
fn (mut s Sat) serve() {
	if C.xcore_life_cmd_read(&s.st[0]) == 0 {
		return
	}
	c := ecu.command_of([s.st[2], s.st[3], s.st[4], s.st[5]]!) or { return }
	if s.p.take(c) {
		s.taken++
		l := s.p.ack().lanes()
		C.xcore_life_ack_pub(s.p.core, &l[0])
	}
}

const awake = ecu.Demand{
	init_done:    true
	network_busy: true
}

fn test_startup_completes_once_the_satellite_acknowledges() {
	mut o := new_owner(2, 0)
	mut s := release(1)
	assert s.p.boot == o.c.cmd.ident.boot && s.p.boot != 0, 'released under the owner nonce'
	assert o.step(awake, 1) == .waiting, 'the satellite has not acknowledged startup'
	assert o.c.cmd.mode == .startup
	s.serve()
	s.serve() // read again: taken once
	assert s.taken == 1
	assert o.step(awake, 2) == .waiting
	assert o.c.mode == .startup && o.c.cmd.mode == .run, 'startup acknowledged by both: Run commanded'
	s.serve()
	assert o.step(awake, 3) == .idle
	assert o.c.mode == .run
	assert s.taken == 2
}

fn test_a_whole_cycle_over_the_cells() {
	mut o := new_owner(3, 0)
	mut s1 := release(1)
	mut s2 := release(2)
	mut now := u64(1)
	for d in [awake, ecu.Demand{
		init_done: true
	}, ecu.Demand{
		init_done: true
		wakeup:    true
	}] {
		for _ in 0 .. 20 {
			s1.serve()
			s2.serve()
			pr := o.step(d, now)
			now++
			if pr == .idle {
				break
			}
		}
	}
	assert o.c.mode == .run
	assert o.c.cmd.ident.wake == 1, 'the wake is a new identity'
	// startup, run, prepare_sleep, sleep, run
	assert s1.taken == 5 && s2.taken == 5
}

fn test_a_new_owner_boot_leaves_nothing_standing() {
	mut o := new_owner(2, 0)
	mut s := release(1)
	s.serve()
	o.step(awake, 1)
	old := o.c.cmd
	// both cores reset: a new owner boot, the satellite released again
	mut o2 := new_owner(2, 10)
	assert o2.c.cmd.ident.boot != old.ident.boot, 'a new nonce per boot'
	// the old satellite's acknowledgement is still in its cell: it names the old boot
	assert o2.step(awake, 11) == .waiting
	assert o2.c.missing() == u32(0b10)
	mut s2 := release(1)
	assert s2.p.boot == o2.c.cmd.ident.boot
	s2.serve()
	assert o2.step(awake, 12) == .waiting && o2.c.cmd.mode == .run
	// a satellite still bound to the old boot takes nothing of the new one
	mut stale := s
	stale.serve()
	assert stale.taken == s.taken
}

fn test_a_command_never_reads_before_the_owner_commits() {
	C.xcore_owner_begin() // retracted, not yet committed
	mut s := Sat{}
	assert C.xcore_sat_boot() == 0, 'a closed gate releases under no identity'
	assert C.xcore_life_cmd_read(&s.st[0]) == 0
	C.xcore_owner_commit()
	assert C.xcore_life_cmd_read(&s.st[0]) == 0, 'committed, nothing published yet'
}

// the identity is the one the consumed release carried: a satellite that took an earlier release
// binds none in a new owner boot, before that boot's release or after it (its magic not yet taken)
fn test_the_identity_is_the_release_taken() {
	o := new_owner(2, 0)
	C.xcore_clk_take()
	assert C.xcore_sat_boot() == o.c.cmd.ident.boot
	// the owner boots again (alone) after the satellite took its release
	C.xcore_owner_begin()
	C.xcore_owner_commit()
	assert C.xcore_sat_boot() == 0, 'the earlier release no longer stands'
	C.xcore_clk_release(C.xcore_owner_nonce())
	assert C.xcore_sat_boot() == 0, 'a release this satellite has not taken'
	C.xcore_clk_take()
	assert C.xcore_sat_boot() == C.xcore_owner_nonce(), 'taken: its identity'
	// a release whose identity is not the gate's boot (written by another build or boot) binds none
	unsafe {
		mut clk := C.xcore_test_clk_cells()
		clk[1] = clk[1] + 2
		clk[2] = clk[1]
	}
	assert C.xcore_sat_boot() == 0
}

// a release is taken once, whatever the memory keeps across a reset, and by the satellite's own cell
// alone: it writes neither the magic nor the identity
fn test_a_release_is_taken_once() {
	mut clk := C.xcore_test_clk_cells()
	unsafe {
		clk[2] = 0 // not what the test before this one made up
	}
	owner_boot()
	assert C.xcore_clk_waiting() == 0, 'none before the release'
	C.xcore_clk_release(C.xcore_owner_nonce())
	magic := unsafe { clk[0] }
	id := unsafe { clk[1] }
	assert id == C.xcore_owner_nonce() && C.xcore_clk_waiting() == id
	C.xcore_clk_take()
	assert unsafe { clk[0] == magic && clk[1] == id && clk[2] == id }
	assert C.xcore_clk_waiting() == 0, 'a satellite that starts again on the same release'
	// the next boot: retracted at its start, and a release of its own
	owner_boot()
	assert C.xcore_clk_waiting() == 0
	C.xcore_clk_release(C.xcore_owner_nonce())
	assert C.xcore_clk_waiting() == C.xcore_owner_nonce()
	// a load of the boot before: not this one's until the satellite has started in it
	C.xcore_load_pub(1, 321)
	assert C.xcore_load_get(1) == 0
	C.xcore_wait_clocks()
	assert C.xcore_load_get(1) == 0
	C.xcore_load_pub(1, 123)
	assert C.xcore_load_get(1) == 123 && C.xcore_load_get(2) == 0 && C.xcore_load_get(8) == 0
	// a boot manager that stays
	C.xcore_clk_retract()
	assert C.xcore_clk_waiting() == 0
	// what a power-on leaves is no release
	unsafe {
		clk[0] = 0xA5A5_1234
		clk[1] = 77
	}
	assert C.xcore_clk_waiting() == 0
}

fn test_a_different_build_reads_no_command() {
	mut o := new_owner(2, 0)
	o.publish()
	// the window's ack names another layout id
	unsafe {
		mut w := C.xcore_test_sram()
		w[0] = w[0] ^ 0x5A5A
	}
	assert C.xcore_sat_boot() == 0
	mut s := Sat{}
	assert C.xcore_life_cmd_read(&s.st[0]) == 0
}

fn test_each_core_writes_only_its_own_cell() {
	mut o := new_owner(3, 0)
	_ = o
	unsafe { C.memset(C.xcore_test_life_acks(), 0, 8 * 96) }
	C.xcore_sat_boot()
	C.xcore_life_ack_init(2)
	l := [u32(1), 2, 3]!
	C.xcore_life_ack_pub(2, &l[0])
	C.xcore_life_ack_pub(0, &l[0]) // the owner's core has no cell
	C.xcore_life_ack_pub(8, &l[0])
	mut st := [4]u32{}
	assert C.xcore_life_ack_read(1, &st[0]) == 0, 'core 1 wrote nothing'
	assert C.xcore_life_ack_read(2, &st[0]) == 1 && st[1] == 1 && st[2] == 2 && st[3] == 3
	assert C.xcore_life_ack_read(2, &st[0]) == 0, 'nothing newer'
	assert C.xcore_life_ack_read(0, &st[0]) == 0 && C.xcore_life_ack_read(8, &st[0]) == 0
	acks := C.xcore_test_life_acks()
	for i in 0 .. 24 {
		assert unsafe { acks[i] } == 0, 'core 1 cell untouched'
	}
	for i in 48 .. 8 * 24 {
		assert unsafe { acks[i] } == 0, 'cells past core 2 untouched, where a core 8 would be too'
	}
	// a valid acknowledgement where a core 8 would be is never read: core 7 is the last
	C.xioc_n_init(unsafe { voidptr(&acks[7 * 24]) }, 3, 41)
	C.xioc_n_write(unsafe { voidptr(&acks[7 * 24]) }, 3, &l[0])
	mut st8 := [4]u32{}
	assert C.xcore_life_ack_read(8, &st8[0]) == 0
}

fn test_the_c_geometry_matches_the_lanes() {
	assert C.XCORE_LIFE_CMD_WORDS == ecu.command_lanes
	assert C.XCORE_LIFE_ACK_WORDS == ecu.ack_lanes
	assert C.XCORE_LIFE_CORES == ecu.max_cores
}

// a satellite restarted alone, under the same owner boot, is still heard: its acknowledgement
// sequence continues from its retained cell, past what the owner's reader has already read
fn test_a_satellite_restarted_alone_is_heard() {
	mut o := new_owner(2, 0)
	mut s := release(1)
	s.serve()
	assert o.step(awake, 1) == .waiting && o.c.cmd.mode == .run
	mut again := release(1) // before it took Run
	again.serve()
	assert o.step(awake, 2) == .idle, 'its acknowledgement of Run is read'
	assert o.c.mode == .run
}
