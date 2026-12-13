module trace

// @verifies REQ-TRACE-012

import driver.can

fn ident_frame(op u8, mask u16) can.Frame {
	b := encode_cmd(Cmd{
		opcode:    op
		core_mask: mask
	})
	mut f := can.Frame{
		id:  0x7e2
		len: 8
	}
	for i in 0 .. 8 {
		f.data[i] = b[i]
	}
	return f
}

// The answer's bytes, pinned: blobly_net's telem decodes this exact frame (its cmd_test.v holds
// the same vector), so the two ends change together.
fn test_ident_rsp_golden_vector() {
	assert ident_rsp(result_ok, 0x1a2b3c4d, 33) == [u8(0x08), 0x00, 0x4d, 0x3c, 0x2b, 0x1a, 0x21, 0x00]!
	assert ident_rsp(result_unsupported, 0, 0) == [u8(0x08), 0x02, 0, 0, 0, 0, 0, 0]!
}

// One manifest describes every core of the node, so the identity is answered whatever the core
// mask selects — and asking it touches no ring.
fn test_the_module_answers_ident_under_any_core_mask() {
	for mask in [u16(0), 0x0001, 0x0002, 0x0003, 0x8000] {
		mut backing := [8]Record{}
		mut m := new_module(0x7e3, 0x7e5, 0, true, new_buffer(&backing[0], 8, .ring, 0))
		m.set_ident(0xdeadbeef, 7)
		m.arm()
		m.push(new_fb(3, 0, 10, 2))
		m.on_cmd(ident_frame(op_ident, mask))
		assert m.rsp_pending(), 'mask 0x${mask:04x}: op_ident answered with silence'
		assert m.rsp == ident_rsp(result_ok, 0xdeadbeef, 7)
		assert m.state() == .capturing, 'mask 0x${mask:04x}: op_ident changed the ring'
		assert m.buf.used() == 1
		assert !m.is_dumping()
	}
}

// A module the runner never told its manifest says so, rather than reporting a zero identity
// that a host would compare as a real one.
fn test_an_unset_identity_is_unsupported() {
	mut backing := [8]Record{}
	mut m := new_module(0x7e3, 0x7e5, 0, true, new_buffer(&backing[0], 8, .ring, 0))
	m.on_cmd(ident_frame(op_ident, 0))
	assert m.rsp == ident_rsp(result_unsupported, 0, 0)
	// and a bare ring asked directly has no identity either
	mut b2 := [4]Record{}
	mut tb := new_buffer(&b2[0], 4, .ring, 0)
	rsp, dumps, addressed := handle_cmd(mut tb, Cmd{ opcode: op_ident }, 0)
	assert addressed && !dumps
	assert decode_rsp(rsp).result == result_unsupported
}

// On a two-core runner the owner answers once for the node, even for a mask naming only the
// satellite — the satellite's status answer must not replace it, and neither ring moves.
fn test_a_multicore_owner_answers_ident_once_for_the_node() {
	for mask in [u16(0x0002), 0x0003] {
		mut own := [16]Record{}
		mut satb := [16]Record{}
		mut remote := [64]Record{}
		mut m := new_module(0x7e3, 0x7e5, 0, true, new_buffer(&own[0], 16, .ring, 50))
		m.set_ident(0x01020304, 33)
		mut sat := new_buffer(&satb[0], 16, .ring, 50)
		sat.start()
		sat.push(new_fb(22, 0, 0, 1))
		imported := m.on_cmd_multicore(ident_frame(op_ident, mask), mut sat, 1, &remote[0],
			64, fn () u64 {
			return 0
		})
		assert !imported
		assert m.rsp == ident_rsp(result_ok, 0x01020304, 33), 'mask 0x${mask:04x}: ${m.rsp}'
		assert sat.state() == .capturing && sat.used() == 1
		assert !m.is_dumping()
	}
}
