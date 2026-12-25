module loom

// app_call: the one way from the platform into application code. `f` runs one handler of one FB on what
// its thread's application memory holds (tools/loom2v/gen_app.v); the generated wrapper fills the inputs
// before the call and publishes the outputs after it.
//
// Today it is a plain call, on the PC and on every board.
pub fn app_call(f fn ()) {
	f()
}
