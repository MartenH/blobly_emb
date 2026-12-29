module ecu

fn record() [crash_words]u32 {
	mut w := [crash_words]u32{}
	w[crash_w_count] = 2
	w[crash_w_exception] = 3
	w[crash_w_vector] = 0
	w[crash_w_thread] = 7
	w[crash_w_pc] = 0x08021234
	w[crash_w_lr] = 0x08025679
	w[crash_w_address] = 0x90000004
	w[crash_w_cfsr] = 0x00008200
	w[crash_w_hfsr] = 0x40000000
	return w
}

fn did_of(c &Crash) string {
	mut b := []u8{}
	for i in 0 .. crash_did_len {
		b << c.did(i)
	}
	return b.hex()
}

// The data identifier holds the record of the core named, each number big-endian.
// @verifies REQ-DIAG-128
fn test_the_did_is_the_record() {
	mut c := Crash{
		w:       record()
		handler: 0x0104
	}
	c.left(1)
	assert c.happened()
	assert did_of(&c) == '01020702' + '01040300' + '08021234' + '08025679' + '90000004' + '00008200' + '40000000'
}

// The chip refused a DMA controller's write: whose it was and where to, and no program
// @verifies REQ-MPU-023
fn test_a_refused_access_is_told_as_one() {
	mut c := Crash{
		handler: crash_no_handler
	}
	c.w[crash_w_count] = 1
	c.w[crash_w_exception] = crash_refused
	c.w[crash_w_address] = 0x20400100
	c.w[crash_w_hfsr] = 0x802
	c.left(0)
	assert did_of(&c) == '00010001' + 'ffff0d00' + '00000000' + '00000000' + '20400100' + '00000000' + '00000802'
}

// The watchdog's: the late threads where HFSR is, and what ran. The same bytes are in blobly_net's
// crash_test.v, which reads them as this.
// @verifies REQ-DIAG-128 REQ-WDG-009
fn test_a_hang() {
	mut c := Crash{
		handler: crash_no_handler
	}
	c.w[crash_w_count] = 1
	c.w[crash_w_exception] = crash_hung
	c.w[crash_w_thread] = 1
	c.w[crash_w_pc] = 0x08021234
	c.w[crash_w_lr] = 0x08025679
	c.w[crash_w_hfsr] = 0x6 // threads 2 and 3
	c.left(0)
	assert did_of(&c) == '00010101' + 'ffff0800' + '08021234' + '08025679' + '00000000' + '00000000' + '00000006'
}

// The second core stopped: the main core wrote its record, with nothing of a program in it.
// @verifies REQ-DIAG-128 REQ-WDG-010
fn test_a_silent_core() {
	mut c := Crash{
		handler: crash_no_handler
	}
	c.w[crash_w_count] = 1
	c.w[crash_w_exception] = crash_silent
	c.left(1)
	assert did_of(&c) == '01020001' + 'ffff0a00' + '00'.repeat(20)
}

// Two cores crashed: the last one named is the one told, and both are in the mask.
// @verifies REQ-DIAG-128
fn test_both_cores_are_named() {
	mut c := Crash{
		w:       record()
		handler: crash_no_handler
	}
	c.left(1)
	c.left(0)
	assert did_of(&c)[..16] == '00030702' + 'ffff0300'
}

// A start that followed no crash reads zero, whatever the storage holds.
// @verifies REQ-DIAG-128
fn test_no_crash_reads_zero() {
	mut c := Crash{
		w:       record()
		handler: crash_no_handler
	}
	assert !c.happened()
	assert did_of(&c) == '00'.repeat(crash_did_len)
}
