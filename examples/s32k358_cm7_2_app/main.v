module main

// s32k358_cm7_2_app: the generated ThreadX image on the FRDM-A-S32K358's CM7_2, the satellite of
// examples/s32k358_threadx, whose ecu.toml declares this image (partition "sat") and whose loom2v
// run writes gen/, ports/ and sig/ here. Its FBs are the node's one app module, in the owner's
// folder. What is kept here is the Makefile and this shim.
import gen
import osal.vrt as _ // V's builtin hooks on target

// entry is the image's entry point: crt0.S jumps to it by its exported C name (BOARD_ENTRY).
@[export: 'blob_entry']
fn entry() {
	gen.boot() // the release taken, the time base, the channels, the recorder, then ThreadX
}

// main is never called on target; V requires one in module main
fn main() {
	entry()
}
