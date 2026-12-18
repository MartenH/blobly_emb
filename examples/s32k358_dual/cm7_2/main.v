module main

// The FRDM-A-S32K358 two-core image, CM7_2's half (S32K358 port, PR 3; temporary: PR 5's generated
// satellite replaces it). CM7_2 does not boot by itself: CM7_0 (../cm7_0/main.v) starts it at this
// image's vector table once the clocks and the time base run. It takes both as it finds them
// (board_sat_init), consumes the release CM7_0 wrote, and then, through the board's shared window
// (boards/s32k358frdm/xcore.h; the cells are named in ../dual.h):
//
//   it publishes a 4-word pattern for a counting n on every pass of its loop, as fast as it can,
//   and the same n as its heartbeat;
//   it blinks D22 blue at the half-period CM7_0 commands (lit red, not blinking, when it found no time base);
//   it rings CM7_0's doorbell every 20 ms once CM7_0 has taken the last ring, counts a ring not
//   taken within 100 ms (g_bell_timeouts), and publishes the doorbells it took and rang.
//
// Globals let a probe read it while it runs: they live in SRAM_1, which a session on either core
// reads (scripts/jlink.sh read build/cm7_2.elf ...).
//
// Entered as blob_entry() by boards/common/startup.c's Reset_Handler, after reset.S's CM7_2 path;
// V's _vinit() never runs, so no global here has a default (scripts/lint_vinit.sh).

#include "@VMODROOT/examples/s32k358_dual/dual.h"

import osal.vrt as _ // V's builtin hooks on target

fn C.board_sat_init()
fn C.board_now_us() u64
fn C.board_led_set(led i32, rgb i32)
fn C.board_doorbell_init()
fn C.board_doorbell_ring()
fn C.dual_sat_take() u32
fn C.dual_sat_init(seed u32)
fn C.dual_pat_pub(n u32)
fn C.dual_hb_pub(n u32)
fn C.dual_bell_pub(taken u32, rung u32)
fn C.dual_cmd_read(st &u32) i32
fn C.dual_bells_taken() u32
fn C.dual_bells_rung() u32
fn C.dual_timebase_fault() u32
fn C.dual_cpxnum() u32
fn C.dual_itcmcr() u32
fn C.dual_dtcmcr() u32

// the value g_canary holds from the first instruction of blob_entry on
const canary = u32(0xB10B1E72)
// board_led_set's arguments (boards/s32k358frdm/s32k358frdm.h): LED 1 is D22; rgb bit 0 red, bit 2 blue
const led_d22 = i32(1)
const rgb_off = i32(0)
const rgb_red = i32(1)
const rgb_blue = i32(4)

// the half-period until CM7_0's first command is read
const half_default_us = u32(500_000)
const bell_period_us = u64(20_000)
const bell_timeout_us = u64(100_000)

@[export: 'g_canary']
__global g_canary u32 // canary, written once at entry
@[export: 'g_cpxnum']
__global g_cpxnum u32 // MSCM CPXNUM as this core reads it
@[export: 'g_itcmcr']
__global g_itcmcr u32 // this core's ITCMCR and DTCMCR after reset.S: EN set, SZ its TCM sizes
@[export: 'g_dtcmcr']
__global g_dtcmcr u32
@[export: 'g_release_id']
__global g_release_id u32 // the identity of the release CM7_0 started this core under
@[export: 'g_blink']
__global g_blink u32 // D22 toggles since entry
@[export: 'g_uptime_us']
__global g_uptime_us u64 // board_now_us(), every pass of the loop: CM7_0's epoch
@[export: 'g_n']
__global g_n u32 // patterns published
@[export: 'g_half_us']
__global g_half_us u32 // the half-period in use, CM7_0's command
@[export: 'g_peer_taken']
__global g_peer_taken u32 // doorbells CM7_0 says it took
@[export: 'g_bell_timeouts']
__global g_bell_timeouts u32 // rings CM7_0 did not take within bell_timeout_us

@[export: 'blob_entry']
fn entry() {
	g_canary = canary
	g_cpxnum = C.dual_cpxnum()
	g_itcmcr = C.dual_itcmcr()
	g_dtcmcr = C.dual_dtcmcr()
	C.board_sat_init() // the I-cache on, CM7_0's time base taken as it runs
	g_release_id = C.dual_sat_take()
	// the doorbell before the heartbeat: CM7_0 rings once it has seen that
	C.board_doorbell_init()
	// both cores start together, so the time since CM7_0's boot is seed enough
	C.dual_sat_init(u32(C.board_now_us()) | 1)
	g_half_us = half_default_us

	// lit from the start: with no time base to blink by, D22 stays lit, red
	mut lit := true
	C.board_led_set(led_d22, on_colour())
	mut next_blink := C.board_now_us() + u64(g_half_us)
	mut next_bell := C.board_now_us() + bell_period_us
	mut bell_deadline := u64(0) // when the ring in flight is given up on, 0 while none is
	mut taken_sent := u32(0)
	mut rung_sent := u32(0)
	mut cmd := [3]u32{}
	for {
		now := C.board_now_us()
		g_uptime_us = now
		g_n++
		C.dual_pat_pub(g_n)
		C.dual_hb_pub(g_n)

		if C.dual_cmd_read(&cmd[0]) != 0 {
			g_half_us = cmd[1]
			g_peer_taken = cmd[2]
		}
		if now >= next_blink {
			lit = !lit
			C.board_led_set(led_d22, if lit { on_colour() } else { rgb_off })
			g_blink++
			next_blink = now + u64(g_half_us)
		}

		// the doorbell: the next ring only once CM7_0 has taken the last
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
		taken := C.dual_bells_taken()
		rung := C.dual_bells_rung()
		if taken != taken_sent || rung != rung_sent {
			C.dual_bell_pub(taken, rung)
			taken_sent = taken
			rung_sent = rung
		}
	}
}

fn on_colour() i32 {
	return if C.dual_timebase_fault() == 0 { rgb_blue } else { rgb_red }
}

// main is never called on target (startup.c enters at `entry`); V requires one in module main
fn main() {
	entry()
}
