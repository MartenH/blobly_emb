module loom

struct AppCallSeen {
mut:
	runs int
}

__global g_app_call_seen AppCallSeen

fn app_call_target() {
	g_app_call_seen.runs++
}

// the gate every handler of an FB is called through: it runs the function it is given, once, before it
// returns
// @verifies REQ-MPU-008
fn test_app_call_runs_the_function_once() {
	for i in 1 .. 4 {
		app_call(app_call_target)
		assert g_app_call_seen.runs == i
	}
}
