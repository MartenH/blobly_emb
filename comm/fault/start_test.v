module fault

// The result a start brings (StartTest) reaches the memory once, when the memory counts it.

fn memory(dtcs []u32) Memory {
	mut m := Memory{}
	for i, d in dtcs {
		m.slots[i].dtc = d
		m.slots[i].confirm = 1
	}
	m.n = dtcs.len
	m.init()
	return m
}

// A crash is a failed test: confirmed at once, one occurrence, and no pass after it changes that.
// @verifies REQ-DIAG-129
fn test_a_failed_start_is_reported_once() {
	mut m := memory([u32(0x523000), 0x060600])
	m.cycle_start()
	mut t := StartTest{
		failed: true
	}
	assert !t.take_done(m)
	t.step(mut m, 1)
	assert t.take_done(m)
	for _ in 0 .. 5 {
		t.step(mut m, 1)
	}
	assert !t.take_done(m), 'one report, one take'
	assert m.slots[1].status == test_failed | test_failed_this_cycle | pending | confirmed | failed_since_clear
	assert m.slots[1].occurrence == 1
	assert m.slots[0].status == status_cleared, 'another DTC is not touched'
}

// A start that followed no crash is a passed test: the DTC's cycle counts toward aging.
// @verifies REQ-DIAG-129
fn test_a_clean_start_passes() {
	mut m := memory([u32(0x060600)])
	m.slots[0].status = pending | confirmed | failed_since_clear | not_completed_this_cycle
	m.slots[0].aging = 1
	m.cycle_start()
	mut t := StartTest{}
	t.step(mut m, 0)
	assert t.take_done(m)
	assert m.slots[0].status == pending | confirmed | failed_since_clear
	m.cycle_end()
	assert m.slots[0].status == failed_since_clear, 'aged out after one clean cycle'
}

// Asleep, or with DTC setting off, the memory counts nothing: the result waits.
// @verifies REQ-DIAG-129
fn test_the_result_waits_until_it_counts() {
	mut m := memory([u32(0x060600)])
	mut t := StartTest{
		failed: true
	}
	t.step(mut m, 0)
	assert !t.take_done(m), 'no operation cycle yet'
	ops := m.uds_ops()
	ops.set_setting(ops.ctx, false)
	m.cycle_start()
	t.step(mut m, 0)
	assert !t.take_done(m), 'DTC setting is off'
	assert m.slots[0].status == status_cleared
	ops.set_setting(ops.ctx, true)
	t.step(mut m, 0)
	assert t.take_done(m)
	assert m.slots[0].status & confirmed != 0
	assert m.slots[0].occurrence == 1
}

// A tester clears the DTC after the report: it stays cleared until the next crash.
// @verifies REQ-DIAG-129
fn test_a_clear_is_not_reported_again() {
	mut m := memory([u32(0x060600)])
	m.cycle_start()
	mut t := StartTest{
		failed: true
	}
	t.step(mut m, 0)
	assert m.clear(0xFFFFFF) == 0
	t.step(mut m, 0)
	t.step(mut m, 0)
	assert m.slots[0].status == status_cleared
	assert m.slots[0].occurrence == 0
}

// 0x85 off and on restarts every debounce: a crash reported before it stays reported, once, and
// one that waited through it, over a DTC an earlier crash left failed, is a new occurrence.
// @verifies REQ-DIAG-129
fn test_setting_off_and_on_changes_nothing() {
	mut m := memory([u32(0x060600)])
	ops := m.uds_ops()
	m.cycle_start()
	mut t := StartTest{
		failed: true
	}
	t.step(mut m, 0)
	before := m.slots[0].status
	ops.set_setting(ops.ctx, false)
	t.step(mut m, 0)
	ops.set_setting(ops.ctx, true)
	t.step(mut m, 0)
	t.step(mut m, 0)
	assert m.slots[0].status == before
	assert m.slots[0].occurrence == 1
	// the same memory, and another start's result that has to wait out the off window
	mut u := StartTest{
		failed: true
	}
	ops.set_setting(ops.ctx, false)
	u.step(mut m, 0)
	ops.set_setting(ops.ctx, true)
	u.step(mut m, 0)
	assert u.take_done(m)
	assert m.slots[0].occurrence == 2
}
