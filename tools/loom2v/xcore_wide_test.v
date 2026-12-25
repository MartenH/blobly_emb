module main

import tools.candb

// @verifies REQ-INV-006, REQ-PLACE-005
// The wide-remote-signal emitters on a hand-built model (the bench demo deliberately
// carries no wide signal until the H755 tear re-run signs the mechanism off, so this
// is what executes the wide paths in CI). The MECHANISM (xioc_n) is tear-tested in
// tools/xioc; here we pin the generator contract: the xcore_gen.h defines + budget guard,
// the satellite lane order, and the owner drain's poll/encode shape.

// a lane's DBC signal: `bits` wide at bit 32 * lane, unsigned, no declared range
fn lane_sg(name string, lane int, bits int) candb.Signal {
	return candb.Signal{
		name:      name
		start_bit: 32 * lane
		length:    bits
	}
}

fn wide_model() Model {
	mut sig_of := map[string]SigInfo{}
	sig_of['M4Wide'] = SigInfo{
		name:      'M4Wide'
		from:      'm4'
		to:        'can0'
		external:  true
		remote:    true
		wide:      true
		fields:    [
			SigField{
				name: 'n'
				typ:  'u32'
			},
			SigField{
				name: 'lo'
				typ:  'u16'
			},
			SigField{
				name: 'ok'
				typ:  'bool'
			},
		]
		dbc_msg:   'm4_wide_frame'
		dbc_id:    0x300
		dbc_dlc:   12
		dbc_lanes: [lane_sg('WideN', 0, 32), lane_sg('WideLo', 1, 16), lane_sg('WideOk', 2, 1)]
	}
	sig_of['M4Pair'] = SigInfo{
		name:      'M4Pair'
		from:      'm4'
		to:        'can0'
		external:  true
		remote:    true
		fields:    [
			SigField{
				name: 'a'
				typ:  'u32'
			},
			SigField{
				name: 'b'
				typ:  'u32'
			},
		]
		dbc_msg:   'm4_pair_frame'
		dbc_id:    0x301
		dbc_dlc:   8
		dbc_lanes: [lane_sg('PairA', 0, 32), lane_sg('PairB', 1, 32)]
	}
	return Model{
		target:         TargetCfg{
			threadx: true
		}
		sig_names:      ['M4Wide', 'M4Pair']
		sig_of:         sig_of
		xcore_names:    ['M4Wide', 'M4Pair']
		xcore_idx:      {
			'M4Pair': 0
		}
		xcore_xw_off:   {
			'M4Wide': 0
		}
		// 32 B header + 4 slots x (1 seq + 2 lanes) u32s = 80 -> line-rounded
		xcore_xw_total: 96
	}
}

fn test_xcore_gen_h_wide_defines_and_budget_guard() {
	h := xcore_gen_h(wide_model()).join('\n')
	// the pair contract is untouched: slot define + count exclude wide signals
	assert h.contains('#define XCORE_SLOT_M4_PAIR 0')
	assert h.contains('#define XCORE_GEN_SLOTS 1')
	assert !h.contains('XCORE_SLOT_M4_WIDE')
	// the wide contract: per-signal offset + lane count, total, and the budget #error
	assert h.contains('#define XCORE_XW_M4_WIDE_OFF 0u')
	assert h.contains('#define XCORE_XW_M4_WIDE_WORDS 2u')
	assert h.contains('#define XCORE_XW_TOTAL 96u')
	assert h.contains('#if defined(XCORE_XW_MAX) && (XCORE_XW_TOTAL > XCORE_XW_MAX)')
	assert h.contains('#error')
}

fn test_a_satellites_frame_polls_and_encodes_every_field_through_its_signal() {
	m := wide_model()
	g := tx_target_fns(m).join('\n')
	// sent like an owner FB's signal (REQ-PLACE-005): due on its period from boot, the poll inside
	// it behind the layout gate, the fields encoded only once a value has come
	in_order := ['fn comm_tx_m4_wide_frame(',
		'if !st.tx_m4_wide_frame_st.due(now, 100000) || !ch.tx_ready() {',
		'if C.xcore_layout_ok() != 0 && C.xcore_poll_n(u32(0), 2, &st.xs_m4_wide_seq, &st.xs_m4_wide_lanes[0]) != 0 {',
		'st.xs_m4_wide_have = true', 'if st.xs_m4_wide_have {', '= st.xs_m4_wide_lanes[0]',
		'_set(mut fr.data, f64(v_m4_wide.', 'if ch.send(fr) {', 'st.tx_sat.add(sat)']
	mut at := 0
	for s in in_order {
		at += g[at..].index(s) or { panic('missing or out of order: ${s}\n${g}') }
	}
	assert g.count('sat++') == 3 + (m.sig_of['M4Pair'] or { SigInfo{} }).fields.len, g
	assert g.contains('C.xcore_poll(0, &st.xs_m4_pair_lanes[0], &st.xs_m4_pair_lanes[1]) != 0 {')
}

fn test_the_comm_threads_state_holds_what_was_last_polled() {
	l := tx_target_fields(wide_model())
	assert '\txs_m4_wide_seq u32' in l
	assert '\txs_m4_wide_lanes [2]u32' in l
	assert '\txs_m4_pair_lanes [2]u32' in l
}

fn test_layout_id_covers_the_whole_map() {
	m := wide_model()
	h := xcore_gen_h(m).join('\n')
	assert h.contains('#define XCORE_LAYOUT_ID 0x')
	// the id must change when ANY slot moves — the stale-image cross-talk guard
	mut m2 := wide_model()
	m2.xcore_xw_off = {
		'M4Wide': 32
	}
	assert xcore_layout_id(m) != xcore_layout_id(m2)
	// and be deterministic for the same map
	assert xcore_layout_id(m) == xcore_layout_id(wide_model())
}

// Two images can agree on every name, type, offset and lane count and still lay the fields differently:
// the id carries each field's place, for a node with no word cells too.
fn test_the_layout_id_carries_each_fields_place() {
	small_first := [SigField{ name: 'small', typ: 'u16' }, SigField{ name: 'large', typ: 'u32' }]
	assert field_schema(small_first) == 'small=u16@1.0,large=u32@0.0,'
	assert field_schema([SigField{ name: 'a', typ: 'u8' }, SigField{ name: 'b', typ: 'u8' }]) == 'a=u8@0.0,b=u8@0.8,'
}

fn test_wide_c_decl_and_manifest_row() {
	assert xcore_c_decls(wide_model()).join('\n').contains('fn C.xcore_poll_n(u32, u32, &u32, &u32) int')
	man := xcore_manifest(wide_model()).join('\n')
	assert man.contains('M4Wide,xw+0,0x300')
	assert man.contains('M4Pair,0,0x301')
}
