module main

// s32k358_threadx entry. The generated gen/loom_gen.v provides the FB thread, the comm thread and
// @[export] tx_application_define. This hand-written main does only the board bring-up, then hands
// control to the ThreadX kernel. Entered as blob_entry (BOARD_ENTRY) by boards/common/crt0.S, which
// boards/s32k358frdm/reset.S branches to once the RAM's ECC is initialised.
import gen
import osal.vrt as _ // V's builtin hooks on target

fn C.board_clock_init()
fn C.board_timebase_init()
fn C.board_clock_require()
fn C.board_can_clock_pins_init()

// entry is the image's entry point: crt0.S jumps to it by its exported C name (BOARD_ENTRY)
// after bss/data init. Not V's `fn main`, which V3 wraps in a hosted C main (VEXE env setup,
// _vinit); the image enters by a name it owns, never by V's mangling of `main`.
@[export: 'blob_entry']
fn entry() {
	C.board_clock_init() // the boot snapshot, then CM7_0 to 240 MHz
	C.board_timebase_init() // STM_0 on FXOSC: board_now_us() and the trace clock
	C.board_clock_require() // SysTick and the trace clock are compiled in: stop on a clock fault
	C.board_can_clock_pins_init() // FlexCAN0's clock and gate, PTA6/PTA7, the TJA1043 to Normal
	gen.boot() // hands off to ThreadX (tx_kernel_enter -> tx_application_define); never returns
}

// main is never called on target (crt0 enters at `entry`); V requires one in module main
fn main() {
	entry()
}
