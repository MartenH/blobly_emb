module main

// The FRDM-A-S32K358 bring-up image (plan PR 1): CM7_0, the lockstep pair, raised to 240 MHz by
// boards/s32k358frdm, blinks D16 every 500 ms off the STM_0 time base. Three globals let a probe that
// attaches without halting (scripts/jlink.sh read) see that the image runs, has not restarted and
// that its time base keeps host time: bench_test.sh reads them.
//
// D16 blinks green when board_clock_init() reached PLL PHI0 and red when a step of it faulted
// (g_clock_fault says which; boards/s32k358frdm/board.c's header says where the core then runs),
// so a cold boot with no probe attached still shows which.
//
// Entered as blob_entry() by boards/common/startup.c's Reset_Handler (BOARD_ENTRY), after reset.S's
// ECC init and the .data/.bss setup; V's _vinit() never runs, so no global here has a default
// (scripts/lint_vinit.sh holds the image to that).

#include "@VMODROOT/examples/s32k358_bringup/bringup.h"

import osal.vrt as _ // V's builtin hooks on target

fn C.board_clock_init()
fn C.board_timebase_init()
fn C.board_now_us() u64
fn C.board_led_set(led i32, rgb i32)
fn C.bringup_clock_ok() i32

// the value g_canary holds from the first instruction of blob_entry on: a connect that wrote this
// RAM, or an image that never got here, reads anything else
const canary = u32(0xB10B1E55)
const half_period_us = u64(500_000)
// board_led_set's arguments (boards/s32k358frdm/s32k358frdm.h): LED 0 is D16; rgb bit 0 red, bit 1 green
const led_d16 = i32(0)
const rgb_off = i32(0)
const rgb_red = i32(1)
const rgb_green = i32(2)

// What a probe reads while the image runs. Exported under their own names, so jlink.sh read finds
// them as written; zeroed by Reset_Handler with .bss.
@[export: 'g_canary']
__global g_canary u32 // canary, written once at entry
@[export: 'g_blink']
__global g_blink u32 // D16 toggles since entry
@[export: 'g_uptime_us']
__global g_uptime_us u64 // board_now_us(), every pass of the loop

// entry is the image's entry point: startup.c calls it by its exported C name (BOARD_ENTRY). Not
// V's `fn main`, which V3 wraps in a hosted C main that runs _vinit.
@[export: 'blob_entry']
fn entry() {
	g_canary = canary
	C.board_clock_init() // the boot snapshot, then CM7_0 to 240 MHz, or FIRC on a fault
	C.board_timebase_init() // STM_0 from 0 -> board_now_us(), and g_core_khz measured
	on_colour := if C.bringup_clock_ok() != 0 { rgb_green } else { rgb_red }
	mut lit := false
	mut next := C.board_now_us() + half_period_us
	for {
		now := C.board_now_us()
		g_uptime_us = now
		if now >= next {
			lit = !lit
			C.board_led_set(led_d16, if lit { on_colour } else { rgb_off })
			g_blink++
			// the next edge on the 500 ms grid; past a stall (a halted core) start the grid again
			// rather than toggle once for every edge missed
			next += half_period_us
			if next <= now {
				next = now + half_period_us
			}
		}
	}
}

// main is never called on target (startup.c enters at `entry`); V requires one in module main
fn main() {
	entry()
}
