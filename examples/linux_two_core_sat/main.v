module main

// Core 1's entry, the satellite of examples/linux_two_core: that example's ecu.toml declares this image
// (partition "sat"), and its loom2v run writes gen/, ports/ and sig/ here. The FBs are in its app/.
import gen
import osal.vrt as _ // V's builtin hooks in a freestanding image

@[export: 'blob_entry']
fn entry() {
	gen.boot()
}

// main is never called; V requires one in module main
fn main() {
	entry()
}
