module loom

// The one way from the platform into application code. `f` runs one handler of one FB on what its
// thread's application memory holds (tools/loom2v/gen_app.v); the generated wrapper fills the inputs
// before the call and publishes the outputs after it.

fn C.app_gate(f fn ()) // boards/common/app_call.c

// app_call: on a board `f` runs without privileges, on a stack of its own, and reaches its thread's
// application memory, constants and code (docs/memory-protection.md "The call"). The PC has no such
// processor and calls it.
pub fn app_call(f fn ()) {
	$if freestanding {
		C.app_gate(f)
	} $else {
		f()
	}
}

// app_call_trusted: `f` runs as the platform does, reaching everything: a handler of a partition that
// says `trusted = true`.
pub fn app_call_trusted(f fn ()) {
	f()
}
