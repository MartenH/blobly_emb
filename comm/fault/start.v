module fault

// A test whose result is known when the node starts: whether the run before ended in a crash
// (docs/lifecycle.md "A crash"). It runs once a power-up, on the thread that owns the memory. Its
// result waits for a moment when the memory counts one, an operation cycle open and DTC setting on
// (0x85), so a node that starts with its network asleep, or under a tester that has setting off,
// loses nothing.
pub struct StartTest {
pub mut:
	failed bool // the result: what it tests for happened
	done   bool // the memory has it
	fresh  bool // ... since take_done last asked
	deb    Debounce
}

// step is slot i's share of a pass: its generation applied, as every producer does, and the result
// given in the first pass the memory counts it. One result is the verdict.
pub fn (mut t StartTest) step(mut m Memory, i int) {
	t.deb.apply(m.control_gen(i), m.control_held(i))
	if !t.done && m.cycle_active && !m.setting_off {
		// held: 0x85 on restarted the debounce as failed, from a status an earlier run left
		t.deb.rep.failed = false
		t.deb.step(if t.failed { TestResult.failed } else { TestResult.passed }, 0, true)
		t.done = true
		t.fresh = true
	}
	m.consume(i, t.deb.rep)
}

// take_done: the memory took the result since this was last asked, and its store refused nothing of
// what changed. Asked after `persist`, in the same pass: the owner then drops what the result was
// read from. A refused write leaves it, for the retry or for the next start.
pub fn (mut t StartTest) take_done(m &Memory) bool {
	if !t.fresh || m.refused {
		return false
	}
	t.fresh = false
	return true
}
