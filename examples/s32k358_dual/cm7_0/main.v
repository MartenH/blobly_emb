module main

// The FRDM-A-S32K358 two-core image, CM7_0's half (S32K358 port, PR 3; temporary: the generated
// owner and satellite of PR 5 replace it). CM7_0, the lockstep pair, boots alone through its IVT,
// raises the clock, starts the STM_0 time base and then starts CM7_2 (boards/s32k358frdm
// board_core2_start), whose image is ../cm7_2/main.v. From then on, through the board's shared
// window (boards/s32k358frdm/xcore.h; the cells are named in ../dual.h):
//
//   it reads CM7_2's pattern as fast as it can and tallies what it sees: g_reads values taken,
//   g_tears of them not one pattern, g_regress of them not newer than the one before;
//   it commands CM7_2's blink rate, 125 ms and 500 ms half-periods by turns, 4 s each;
//   it rings CM7_2's doorbell every 20 ms once CM7_2 has taken the last ring, and counts a ring not
//   taken within 100 ms (g_bell_timeouts); CM7_2 rings back the same way.
//
// At boot, before CM7_2 runs, it records what XRDC and SEMA42 hold unconfigured (g_domains).
//
// D16 blinks every 500 ms: green when the clock came up and CM7_2 started, red otherwise
// (g_clock_fault and g_core2_fault say which). Globals let a probe that attaches without halting
// (scripts/jlink.sh read) see all of it; bench_test.sh is the check.
//
// Entered as blob_entry() by boards/common/startup.c's Reset_Handler (BOARD_ENTRY); V's _vinit()
// never runs, so no global here has a default (scripts/lint_vinit.sh holds the image to that).

#include "@VMODROOT/examples/s32k358_dual/dual.h"

import osal.vrt as _ // V's builtin hooks on target

fn C.board_clock_init()
fn C.board_timebase_init()
fn C.board_now_us() u64
fn C.board_led_set(led i32, rgb i32)
fn C.board_doorbell_init()
fn C.board_doorbell_ring()
fn C.dual_owner_init(seed u32)
fn C.dual_sat_start(id u32)
fn C.dual_cmd_pub(half_us u32, taken u32)
fn C.dual_sat_up() i32
fn C.dual_hb_count() u32
fn C.dual_pat_read(st &u32) i32
fn C.dual_pat_whole(w &u32) i32
fn C.dual_bell_read(st &u32)
fn C.dual_bells_taken() u32
fn C.dual_bells_rung() u32
fn C.dual_core2_fault() u32
fn C.dual_clock_ok() i32
fn C.dual_cpxnum() u32
fn C.dual_domains_read(out &u32)
fn C.dual_erm_open() u32

// the value g_canary holds from the first instruction of blob_entry on
const canary = u32(0xB10B1E55)
const half_period_us = u64(500_000)
// board_led_set's arguments (boards/s32k358frdm/s32k358frdm.h): LED 0 is D16; rgb bit 0 red, bit 1 green
const led_d16 = i32(0)
const rgb_off = i32(0)
const rgb_red = i32(1)
const rgb_green = i32(2)

// CM7_2's blink half-periods, and how long each is commanded
const sat_fast_us = u32(125_000)
const sat_slow_us = u32(500_000)
const rate_hold_us = u64(4_000_000)

const bell_period_us = u64(20_000)
const bell_timeout_us = u64(100_000)

// What a probe reads while the image runs. Exported under their own names, so jlink.sh read finds
// them as written; zeroed by Reset_Handler with .bss.
@[export: 'g_canary']
__global g_canary u32 // canary, written once at entry
@[export: 'g_cpxnum']
__global g_cpxnum u32 // MSCM CPXNUM as this core reads it: 0
@[export: 'g_blink']
__global g_blink u32 // D16 toggles since entry
@[export: 'g_uptime_us']
__global g_uptime_us u64 // board_now_us(), every pass of the loop
@[export: 'g_sat_up']
__global g_sat_up u32 // 1 once CM7_2's heartbeat magic was read
@[export: 'g_hb']
__global g_hb u32 // CM7_2's heartbeat counter, as last read
@[export: 'g_reads']
__global g_reads u32 // patterns taken
@[export: 'g_tears']
__global g_tears u32 // of them, not one pattern
@[export: 'g_regress']
__global g_regress u32 // of them, not newer than the one before
@[export: 'g_pat_n']
__global g_pat_n u32 // the last pattern's n
@[export: 'g_half_us']
__global g_half_us u32 // the half-period commanded
@[export: 'g_peer_taken']
__global g_peer_taken u32 // doorbells CM7_2 says it took
@[export: 'g_peer_rung']
__global g_peer_rung u32 // doorbells CM7_2 says it rang
@[export: 'g_bell_timeouts']
__global g_bell_timeouts u32 // rings CM7_2 did not take within bell_timeout_us
@[export: 'g_domains']
__global g_domains [19]u32 // XRDC and SEMA42 as found at boot (dual.h dual_domains_read, plan D17)
@[export: 'g_erm_open']
__global g_erm_open u32 // bit 0: ERM_0's clock gate opened at boot, bit 1: ERM_1's (dual.h dual_erm_open)

// entry is the image's entry point: startup.c calls it by its exported C name (BOARD_ENTRY). Not
// V's `fn main`, which V3 wraps in a hosted C main that runs _vinit.
@[export: 'blob_entry']
fn entry() {
	g_canary = canary
	g_cpxnum = C.dual_cpxnum()
	C.board_clock_init() // the boot snapshot, then CM7_0 to 240 MHz, or FIRC on a fault
	C.board_timebase_init() // STM_0 from 0 -> board_now_us(), and g_core_khz measured
	C.board_doorbell_init()
	C.dual_domains_read(&g_domains[0])
	g_erm_open = C.dual_erm_open()
	// both before CM7_2 runs: its command channel, and nothing of an earlier boot's left to read.
	// A reset restarts both cores, so no reader outlives a writer and the seed need not differ
	// from boot to boot.
	boot_us := u32(C.board_now_us())
	C.dual_owner_init(boot_us | 1)
	g_half_us = sat_slow_us
	C.dual_cmd_pub(g_half_us, 0)
	C.dual_sat_start(boot_us | 1)

	// lit from the start: with no time base to blink by, D16 stays lit
	mut lit := true
	C.board_led_set(led_d16, on_colour())
	mut next_blink := C.board_now_us() + half_period_us
	mut next_rate := C.board_now_us() + rate_hold_us
	mut next_bell := C.board_now_us() + bell_period_us
	mut bell_deadline := u64(0) // when the ring in flight is given up on, 0 while none is
	mut taken_sent := u32(0) // the taken count the command last carried
	mut pat := [5]u32{}
	mut bell := [3]u32{}
	for {
		now := C.board_now_us()
		g_uptime_us = now
		if now >= next_blink {
			lit = !lit
			C.board_led_set(led_d16, if lit { on_colour() } else { rgb_off })
			g_blink++
			next_blink = next_edge(next_blink, now, half_period_us)
		}
		if g_sat_up == 0 {
			if C.dual_sat_up() == 0 {
				continue
			}
			g_sat_up = 1
		}
		g_hb = C.dual_hb_count()

		// the pattern: one value per pass at most, whatever CM7_2 published in between
		if C.dual_pat_read(&pat[0]) != 0 {
			if C.dual_pat_whole(&pat[1]) == 0 {
				g_tears++
			} else if g_reads != 0 && i32(pat[1] - g_pat_n) <= 0 {
				g_regress++
			}
			g_pat_n = pat[1]
			g_reads++
		}

		// the command: the rate by turns, and the doorbells taken whenever that moved
		mut publish := false
		if now >= next_rate {
			g_half_us = if g_half_us == sat_slow_us { sat_fast_us } else { sat_slow_us }
			next_rate = next_edge(next_rate, now, rate_hold_us)
			publish = true
		}
		taken := C.dual_bells_taken()
		if taken != taken_sent || publish {
			C.dual_cmd_pub(g_half_us, taken)
			taken_sent = taken
		}

		// the doorbell: the next ring only once CM7_2 has taken the last
		C.dual_bell_read(&bell[0])
		g_peer_taken = bell[1]
		g_peer_rung = bell[2]
		if g_peer_taken == C.dual_bells_rung() {
			bell_deadline = 0
			if now >= next_bell {
				C.board_doorbell_ring()
				next_bell = now + bell_period_us
				bell_deadline = now + bell_timeout_us
			}
		} else if bell_deadline != 0 && now >= bell_deadline {
			g_bell_timeouts++
			bell_deadline = 0
		}
	}
}

// next_edge: the next edge on a period's grid; past a stall (a halted core) the grid starts again
// from now, so no burst of edges follows
fn next_edge(prev u64, now u64, period u64) u64 {
	mut next := prev + period
	if next <= now {
		next = now + period
	}
	return next
}

fn on_colour() i32 {
	return if C.dual_clock_ok() != 0 && C.dual_core2_fault() == 0 { rgb_green } else { rgb_red }
}

// main is never called on target (startup.c enters at `entry`); V requires one in module main
fn main() {
	entry()
}
