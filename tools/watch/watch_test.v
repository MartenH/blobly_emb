module main

// The judge of the watchdog (boards/common/watch.c, docs/watchdog.md) on the host, a tick at a time:
// watch_host.c stands in for the board's hardware watchdog and counts how often it is fed. The same file
// judges the threads of every board's image; examples/system_full/nodes/h723_node/sim_crash_test.py hangs
// one on purpose.

#flag -I @VMODROOT/boards/common
#flag @VMODROOT/boards/common/watch.c
#flag @VMODROOT/tools/watch/watch_host.c
#include "crash.h"
#include "watch.h"

fn C.watch_start(voidptr, u32, u32, u32)
fn C.watch_limit(u32, u32)
fn C.watch_shown(u32, voidptr)
fn C.watch_pass(u32)
fn C.watch_park(u32)
fn C.watch_hold(u32)
fn C.watch_core(&u32, u32)
fn C.watch_tick() u32
fn C.watch_silence(voidptr, &u32) i32
fn C.watch_core_silence(&u32) i32
fn C.watch_core_silent() i32
fn C.watch_record(&u32)

fn C.host_reset(i32)
fn C.host_name(u32, voidptr)
fn C.host_warn()
fn C.host_started_ms() u32
fn C.host_fed() u32
fn C.host_reported() u32

const start_ms = 1000
const hw_ms = 5000
const control = u32(1) // a thread above the application's, 1000 ms
const app = u32(2) // 100 ms
const service = u32(3) // 3000 ms
const network = u32(4) // shown, never judged

// Node is an image's threads as the kernel would run them: which of them make a pass at each tick
struct Node {
mut:
	slots  [32]u64   // struct watch_thread is wider here than on a board: 24 bytes
	tcb    [4][2]u32 // what the kernel keeps of each thread: its second word counts the runs
	alive  [4]bool = [true, true, true, true]!
	second bool // the second core runs, and moves its word at every tick
	word   u32 = 0xFFFF_FFF0
}

fn started() &Node {
	mut n := &Node{}
	C.host_reset(0)
	C.watch_start(&n.slots[0], 4, start_ms, hw_ms)
	C.watch_limit(control, 1000)
	C.watch_limit(app, 100)
	C.watch_limit(service, 3000)
	for i in 0 .. 3 {
		C.host_name(u32(i + 1), &n.tcb[i][0])
	}
	C.watch_shown(network, &n.tcb[3][0]) // not named: a record cannot name it either
	return n
}

// run lets `ms` ticks pass, or as many as it takes until a thread is late: which, and after how many
fn (mut n Node) run(ms int) (u32, int) {
	for i in 0 .. ms {
		for t in u32(1) .. network {
			if n.alive[t - 1] {
				C.watch_pass(t)
			}
		}
		if n.alive[network - 1] {
			n.tcb[network - 1][1]++
		}
		if n.second {
			n.word++
		}
		late := C.watch_tick()
		if late != 0 {
			return late, i + 1
		}
	}
	return 0, ms
}

fn (n &Node) silence(id u32) (int, u32) {
	mut limit := u32(0)
	longest := C.watch_silence(&n.tcb[id - 1][0], &limit)
	return int(longest), limit
}

fn bit(id u32) u32 {
	return u32(1) << (id - 1)
}

// @verifies REQ-WDG-001
fn test_the_hardware_is_fed_at_every_tick_while_every_thread_is_well() {
	mut n := started()
	assert C.host_started_ms() == hw_ms
	assert C.host_fed() == 0
	late, _ := n.run(10_000)
	assert late == 0
	assert C.host_fed() == 10_000
}

// @verifies REQ-WDG-002
// @verifies REQ-WDG-003
// A thread is late one tick past its own limit, no other thread's.
fn test_a_silent_thread_is_late_at_its_own_limit() {
	for id, limit in {
		control: 1000
		app:     100
		service: 3000
	} {
		mut n := started()
		n.run(5000)
		n.alive[id - 1] = false
		late, after := n.run(10_000)
		assert late == bit(id)
		assert after == limit + 1, 'thread ${id}'
	}
}

// @verifies REQ-WDG-002
fn test_threads_late_together_are_all_named() {
	mut n := started()
	C.watch_limit(control, 100)
	n.run(50)
	n.alive[control - 1] = false
	n.alive[app - 1] = false
	late, _ := n.run(1000)
	assert late == bit(control) | bit(app)
}

// A pass within the limit starts the time again, however close it came.
fn test_a_slow_thread_that_passes_in_time_is_well() {
	mut n := started()
	n.run(10)
	for _ in 0 .. 20 {
		n.alive[app - 1] = false
		late, _ := n.run(99)
		assert late == 0
		n.alive[app - 1] = true
		n.run(1)
	}
	longest, limit := n.silence(app)
	assert longest == 99 && limit == 100
}

// @verifies REQ-WDG-004
fn test_nothing_that_comes_after_a_trip_takes_it_back() {
	mut n := started()
	n.run(10)
	n.alive[app - 1] = false
	late, _ := n.run(1000)
	assert late == bit(app)
	fed := C.host_fed()
	n.alive[app - 1] = true
	for _ in 0 .. 1000 {
		C.watch_pass(app)
		assert C.watch_tick() == bit(app)
	}
	C.watch_hold(1000)
	assert C.watch_tick() == bit(app)
	assert C.host_fed() == fed
}

// @verifies REQ-WDG-006
// Until its first pass a thread has the time a start may take, or its own limit where that is longer.
fn test_the_first_pass_has_the_time_of_a_start() {
	for id, ms in {
		app:     start_ms
		service: 3000
	} {
		mut n := started()
		n.alive[id - 1] = false
		late, after := n.run(10_000)
		assert late == bit(id)
		assert after == ms + 1
	}
	mut n := started()
	n.alive[app - 1] = false
	n.run(start_ms)
	n.alive[app - 1] = true
	late, _ := n.run(10)
	assert late == 0
	longest, _ := n.silence(app)
	assert longest == 0, 'its start is no silence'
}

// A thread that is only shown is counted by the kernel's count of its runs, and never judged.
fn test_a_shown_thread_is_never_late() {
	mut n := started()
	n.run(10)
	n.alive[network - 1] = false
	late, _ := n.run(70_000)
	assert late == 0
	longest, limit := n.silence(network)
	assert longest == 0xFFFF && limit == 0, 'held at what the counter carries'
}

// @verifies REQ-WDG-008
fn test_a_parked_thread_is_not_counted_until_its_next_pass() {
	mut n := started()
	C.watch_park(control)
	n.alive[control - 1] = false
	mut late, _ := n.run(50_000)
	assert late == 0
	n.alive[control - 1] = true
	n.run(1)
	n.alive[control - 1] = false
	mut after := 0
	late, after = n.run(50_000)
	assert late == bit(control) && after == 1001
}

// @verifies REQ-WDG-007
// While a flash driver holds the judge nobody is counted, the hardware watchdog is fed, and each thread goes
// on from where it was.
fn test_a_hold_counts_nobody_and_ends_by_itself() {
	mut n := started()
	n.run(10)
	n.alive[app - 1] = false
	n.run(60)
	fed := C.host_fed()
	C.watch_hold(2000)
	mut late, _ := n.run(2000)
	assert late == 0
	assert C.host_fed() == fed + 2000
	mut after := 0
	late, after = n.run(1000)
	assert late == bit(app) && after == 41

	n = started()
	n.run(10)
	n.alive[app - 1] = false
	C.watch_hold(0xFFFF_FFFF)
	late, after = n.run(100_000)
	assert late == bit(app) && after == int(C.WATCH_HOLD_MAX) + 101, 'no hold is longer than that'

	n = started()
	n.run(10)
	n.alive[app - 1] = false
	C.watch_hold(2000)
	n.run(5)
	C.watch_hold(0)
	late, after = n.run(1000)
	assert late == bit(app) && after == 101, 'the driver ends it when it is done'
}

// The passes are counted in 16 bits, and 0 stays what it says: none yet.
fn test_a_count_that_wraps_is_still_a_pass() {
	for passes in [65_535, 65_536, 65_537] {
		mut n := started()
		late, _ := n.run(passes)
		assert late == 0
		n.alive[app - 1] = false
		_, after := n.run(2000)
		assert after == 101, 'after ${passes} passes'
	}
}

fn test_a_thread_the_node_does_not_have_changes_nothing() {
	mut n := started()
	for id in [u32(0), 5, 33, 0xFFFF_FFFF] {
		C.watch_limit(id, 1)
		C.watch_pass(id)
		C.watch_park(id)
	}
	late, _ := n.run(100)
	assert late == 0
	assert n.slots[12..] == []u64{len: 20}
	mut limit := u32(9)
	assert C.watch_silence(&limit, &limit) == -1 && limit == 0
}

fn record() [16]u32 {
	mut r := [16]u32{init: u32(index) + 100}
	r[C.CRASH_W_THREAD] = app
	r[C.CRASH_W_VECTOR] = 0
	return r
}

// @verifies REQ-WDG-009
fn test_the_record_of_a_hang_names_the_late_threads_and_keeps_what_ran() {
	mut n := started()
	mut r := record()
	C.watch_record(&r[0])
	assert r[C.CRASH_W_EXCEPTION] == record()[C.CRASH_W_EXCEPTION], 'a fault stays a fault'

	n.run(10)
	n.alive[app - 1] = false
	n.run(1000)
	C.watch_record(&r[0])
	assert r[C.CRASH_W_EXCEPTION] == u32(C.CRASH_HUNG)
	assert r[C.CRASH_W_HFSR] == bit(app)
	assert r[C.CRASH_W_CFSR] == 0 && r[C.CRASH_W_ADDRESS] == 0
	assert r[C.CRASH_W_THREAD] == app && r[C.CRASH_W_PC] == record()[C.CRASH_W_PC]

	// nothing ran: the late thread waits, and the instruction is the kernel's own wait
	for vector in [u32(0), 14] {
		r = record()
		r[C.CRASH_W_THREAD] = u32(C.CRASH_NO_THREAD)
		r[C.CRASH_W_VECTOR] = vector
		C.watch_record(&r[0])
		assert r[C.CRASH_W_PC] == 0 && r[C.CRASH_W_LR] == 0 && r[C.CRASH_W_VECTOR] == 0
	}
	// an interrupt did
	r = record()
	r[C.CRASH_W_THREAD] = u32(C.CRASH_NO_THREAD)
	r[C.CRASH_W_VECTOR] = 35
	C.watch_record(&r[0])
	assert r[C.CRASH_W_PC] == record()[C.CRASH_W_PC] && r[C.CRASH_W_VECTOR] == 35
}

// @verifies REQ-WDG-009
fn test_the_hardware_watchdog_is_reported_by_its_warning_or_at_the_next_start() {
	mut n := started()
	n.run(10)
	assert C.host_reported() == 0
	C.host_warn()
	mut r := record()
	C.watch_record(&r[0])
	assert r[C.CRASH_W_EXCEPTION] == u32(C.CRASH_WATCHDOG) && r[C.CRASH_W_HFSR] == 0
	assert r[C.CRASH_W_THREAD] == app && r[C.CRASH_W_PC] == record()[C.CRASH_W_PC]

	C.host_reset(1)
	C.watch_start(&n.slots[0], 4, start_ms, hw_ms)
	assert C.host_reported() == 1
}

// with_second_core is a node whose other core has started
fn with_second_core() &Node {
	mut n := started()
	C.watch_core(&n.word, 100)
	n.second = true
	return n
}

fn (n &Node) core_silence() (int, u32) {
	mut limit := u32(0)
	longest := C.watch_core_silence(&limit)
	return int(longest), limit
}

// @verifies REQ-WDG-001 REQ-WDG-010 REQ-ECU-029
fn test_a_second_core_that_stops_is_found_within_its_limit() {
	mut n := with_second_core()
	mut late, mut after := n.run(5000)
	assert late == 0
	mut longest, limit := n.core_silence()
	assert longest == 0 && limit == 100
	n.second = false
	late, _ = n.run(100)
	assert late == 0 && C.watch_core_silent() == 0
	n.second = true
	n.run(1)
	longest, _ = n.core_silence()
	assert longest == 100
	n.second = false
	fed := C.host_fed()
	late, after = n.run(1000)
	assert late == u32(C.WATCH_SECOND_CORE) && after == 101
	assert C.watch_core_silent() != 0
	assert C.host_fed() == fed + 100, 'and the hardware is fed no more'
	n.second = true
	late, _ = n.run(1)
	assert late == u32(C.WATCH_SECOND_CORE), 'a sign of life after it takes nothing back'
}

// @verifies REQ-WDG-006 REQ-WDG-010
// What its word holds from before the reset says nothing; from its start on it has the time a start may take.
fn test_a_second_core_that_never_starts_is_silent() {
	mut n := with_second_core()
	n.second = false
	mut late, mut after := n.run(10_000)
	assert late == u32(C.WATCH_SECOND_CORE) && after == start_ms + 1

	n = with_second_core()
	n.second = false
	n.run(start_ms)
	n.second = true
	late, _ = n.run(10)
	assert late == 0
	longest, limit := n.core_silence()
	assert longest == 0 && limit == 100, 'its start is no silence'
	n.second = false
	late, after = n.run(1000)
	assert late == u32(C.WATCH_SECOND_CORE) && after == 101
}

// @verifies REQ-WDG-007
fn test_a_hold_covers_the_second_core() {
	mut n := with_second_core()
	n.run(10)
	n.second = false
	C.watch_hold(2000)
	late, after := n.run(10_000)
	assert late == u32(C.WATCH_SECOND_CORE) && after == 2000 + 101
}

// One record a reset: a thread of this core that is late too is the one it names.
fn test_a_late_thread_comes_before_a_silent_core() {
	mut n := with_second_core()
	n.run(10)
	n.second = false
	n.alive[app - 1] = false
	late, _ := n.run(1000)
	assert late == bit(app)
	assert C.watch_core_silent() == 0
}

fn test_a_node_with_one_core_watches_no_other() {
	with_second_core()
	mut n := started()
	late, _ := n.run(5000)
	assert late == 0
	longest, _ := n.core_silence()
	assert longest == -1
}
