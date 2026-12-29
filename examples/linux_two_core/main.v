module main

// Core 0's entry: the board's bring-up, then the generated threads. boards/linux/board.c calls
// blob_entry in the core's process.
import gen
import osal.vrt as _ // V's builtin hooks in a freestanding image

fn C.board_timebase_init()

@[export: 'blob_entry']
fn entry() {
	C.board_timebase_init()
	gen.boot() // hands over to ThreadX and never returns
}

// main is never called; V requires one in module main
fn main() {
	entry()
}
