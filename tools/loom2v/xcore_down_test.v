module main

import os

// @verifies REQ-INV-006, REQ-PLACE-001, REQ-PLACE-002
// Owner -> satellite channels (gen_xdown.v) on hand-built models: which signals get a down channel
// (derived from the FBs that READ them), every refusal, the lane encode for each field type, the
// layout id, and the shapes the owner and satellite images emit. The C mechanism under them is
// tested in tools/xioc (xcore_down_test.v).

fn sf(name string, typ string) SigField {
	return SigField{
		name: name
		typ:  typ
	}
}

// a node with an owner partition `ctl` (core 0, thread `fast`) and a generated satellite `sat`
// (core 1, threads `model` and `slow`), plus a hand-written satellite `hand` (core 2, thread `hw`)
fn two_core_parts() PartMap {
	return PartMap{
		core_of:     {
			'ctl':  0
			'sat':  1
			'hand': 2
		}
		thread_part: {
			'fast':  'ctl'
			'model': 'sat'
			'slow':  'sat'
			'hw':    'hand'
		}
		external:    {
			'ctl':  false
			'sat':  true
			'hand': true
		}
		image:       {
			'sat': 'nodes/sat'
		}
	}
}

fn rw(name string, part string, thr string, reads []string, writes []string) FbRW {
	return FbRW{
		name:   name
		part:   part
		thread: thr
		reads:  reads
		writes: writes
	}
}

fn down_sigs() map[string]SigInfo {
	return {
		'PtState': SigInfo{
			name:   'PtState'
			from:   'ctl'
			to:     'sat'
			fields: [sf('seq', 'u32'), sf('inv', 'u32')]
		}
		'Cmd':     SigInfo{
			name:      'Cmd'
			from:      'can0'
			to:        'sat'
			external:  true
			rx:        true
			bus:       'can0'
			dbc_msg:   'CmdFrame'
			dbc_id:    0x124
			val_field: 'cmd'
			val_type:  'u32'
			fields:    [sf('cmd', 'u32')]
		}
		'Speed':   SigInfo{
			name:       'Speed'
			from:       'can0'
			to:         'ctl'
			external:   true
			rx:         true
			bus:        'can0'
			dbc_msg:    'SpeedFrame'
			dbc_id:     0x125
			val_field:  'kph'
			val_type:   'u16'
			has_status: true
			fields:     [sf('kph', 'u16'), sf('status', 'RxStatus')]
		}
		'Torque':  SigInfo{
			name:   'Torque'
			from:   'sat'
			to:     'ctl'
			fields: [sf('nm', 'u32')]
		}
		'Wide':    SigInfo{
			name:   'Wide'
			from:   'ctl'
			to:     'sat'
			fields: [sf('t', 'f64'), sf('n', 'i16'), sf('ok', 'bool'), sf('g', 'f32'), sf('c', 'u64')]
		}
	}
}

const all_sigs = ['PtState', 'Cmd', 'Speed', 'Torque', 'Wide']

fn test_lane_counts_and_channel_footprint() {
	s := down_sigs()
	assert sig_lanes(s['Wide']) == 6 // f64 2 + u64 2 + f32 + (i16 and bool in one)
	assert sig_lanes(s['Speed']) == 1 // a checked 16-bit value and its status: a word
	// xioc.h XIOC_N_BYTES: 32 + 16 * (1 + lanes), up to the 32 B line
	assert xioc_n_bytes(1) == 64
	assert xioc_n_bytes(2) == 96
	assert xioc_n_bytes(16) == 320
}

fn test_an_owner_fb_output_read_on_the_satellite_gets_a_channel() {
	fbs := [rw('Pt', 'ctl', 'fast', [], ['PtState']), rw('Dyn', 'sat', 'model', ['PtState'], [])]
	d := xdown_derive(['PtState'], down_sigs(), [], [], two_core_parts(), fbs, '') or { panic(err) }
	assert d.names == ['PtState']
	assert d.off['PtState'] == 0
	assert d.lanes['PtState'] == 2
	assert d.total == 96
}

fn test_a_received_signal_of_one_field_rides_one_lane() {
	fbs := [rw('Dyn', 'sat', 'model', ['Cmd'], [])]
	d := xdown_derive(['Cmd'], down_sigs(), [], [], two_core_parts(), fbs, '') or { panic(err) }
	assert d.names == ['Cmd']
	assert d.lanes['Cmd'] == 1
}

fn test_a_received_signal_carries_every_field_and_its_status() {
	fbs := [rw('Dyn', 'sat', 'model', ['Speed'], [])]
	d := xdown_derive(['Speed'], down_sigs(), [], [], two_core_parts(), fbs, '') or {
		panic(err)
	}
	assert d.lanes['Speed'] == 1 // kph and its status, in one word
}

fn test_readers_decide_not_the_signal_to() {
	// `to` names the owner partition, but a satellite fb reads it too: fan-out, one channel
	fbs := [rw('Pt', 'ctl', 'fast', ['Speed'], []), rw('Dyn', 'sat', 'model', ['Speed'], [])]
	d := xdown_derive(['Speed'], down_sigs(), [], [], two_core_parts(), fbs, '') or {
		panic(err)
	}
	assert d.names == ['Speed']
	owner := fb_reads_owner(fbs, two_core_parts())
	assert owner['Speed'] == 1 // the owner's cell is for the owner reader alone
	// `to` names the satellite but nobody there reads it: no channel
	nobody := xdown_derive(['PtState'], down_sigs(), [], [], two_core_parts(), [
		rw('Pt', 'ctl', 'fast', [], ['PtState']),
	], '') or { panic(err) }
	assert nobody.names.len == 0
}

fn test_a_satellite_produced_signal_is_the_up_direction() {
	fbs := [rw('Dyn', 'sat', 'model', [], ['Torque']), rw('Pt', 'ctl', 'fast', ['Torque'], [])]
	d := xdown_derive(['Torque'], down_sigs(), [], [], two_core_parts(), fbs, '') or { panic(err) }
	assert d.names.len == 0
	// a satellite THREAD named as the endpoint is the same partition
	mut s := down_sigs()
	s['Torque'] = SigInfo{
		...s['Torque']
		from: 'model'
	}
	d2 := xdown_derive(['Torque'], s, [], [], two_core_parts(), [
		rw('Dyn2', 'sat', 'slow', ['Torque'], []),
	], '') or { panic(err) }
	assert d2.names.len == 0
}

fn test_channels_are_laid_out_in_declaration_order_on_the_line() {
	fbs := [rw('Pt', 'ctl', 'fast', [], ['PtState', 'Wide']),
		rw('Dyn', 'sat', 'model', ['PtState', 'Cmd', 'Wide'], [])]
	d := xdown_derive(all_sigs, down_sigs(), [], [], two_core_parts(), fbs, '') or { panic(err) }
	assert d.names == ['PtState', 'Cmd', 'Wide']
	// the one-word channel first: a word and a published byte, rounded up to the line
	assert d.cells == 1
	assert d.off['Cmd'] == 0
	assert d.off['PtState'] == 32
	assert d.off['Wide'] == 32 + 96
	assert d.lanes['Wide'] == 6
	assert d.total == 32 + 96 + xioc_n_bytes(6)
	for _, o in d.off {
		assert o % 32 == 0
	}
}

// what a thousand small signals cost: 5 bytes each, not a 64-byte ring
fn test_one_lane_channels_are_words_laid_first() {
	mut names := []string{}
	mut lanes := map[string]int{}
	for i in 0 .. 7 {
		names << 'S${i}'
		lanes['S${i}'] = 1
	}
	names.insert(3, 'Ring')
	lanes['Ring'] = 2
	w := xwin_layout(names, lanes)
	assert w.cells == 7
	for i in 0 .. 7 {
		assert w.off['S${i}'] == 4 * i
	}
	assert w.off['Ring'] == 64 // 7 words + 7 bytes = 35, up to the line
	assert w.total == 64 + 96
	assert xwin_layout([], {}).total == 0
}

fn refused(names []string, s map[string]SigInfo, fbs []FbRW, eth string) string {
	xdown_derive(names, s, [], [], two_core_parts(), fbs, eth) or { return err.msg() }
	return ''
}

fn test_a_hand_written_satellite_reader_is_refused() {
	msg := refused(['PtState'], down_sigs(), [
		rw('Pt', 'ctl', 'fast', [], ['PtState']),
		rw('H', 'hand', 'hw', ['PtState'], []),
	], '')
	assert msg.contains('hand-written satellite')
	assert msg.contains('"H"')
}

fn test_io_and_eth_sources_are_refused_on_the_satellite() {
	mut s := down_sigs()
	s['Btn'] = SigInfo{
		name:   'Btn'
		from:   'io'
		to:     'sat'
		io_in:  true
		fields: [sf('on', 'bool')]
	}
	s['Eth'] = SigInfo{
		name:     'Eth'
		from:     'eth0'
		to:       'sat'
		external: true
		rx:       true
		bus:      'eth0'
		fields:   [sf('v', 'u32')]
	}
	assert refused(['Btn'], s, [rw('Dyn', 'sat', 'model', ['Btn'], [])], '').contains('io point')
	assert refused(['Eth'], s, [rw('Dyn', 'sat', 'model', ['Eth'], [])], 'eth0').contains('eth bus')
}

fn test_two_owner_writer_threads_are_refused() {
	mut p := two_core_parts()
	p.thread_part['other'] = 'ctl'
	fbs := [rw('A', 'ctl', 'fast', [], ['PtState']), rw('B', 'ctl', 'other', [], ['PtState']),
		rw('Dyn', 'sat', 'model', ['PtState'], [])]
	xdown_derive(['PtState'], down_sigs(), [], [], p, fbs, '') or {
		assert err.msg().contains('ONE producer context')
		return
	}
	assert false
}

fn test_a_field_no_lane_carries_is_refused() {
	mut s := down_sigs()
	s['Big'] = SigInfo{
		name:   'Big'
		from:   'ctl'
		to:     'sat'
		fields: [sf('blob', 'string')]
	}
	msg := refused(['Big'], s, [rw('Dyn', 'sat', 'model', ['Big'], [])], '')
	assert msg.contains('field "blob" is string')
	// RxStatus rides a lane only on a received signal
	s['St'] = SigInfo{
		name:   'St'
		from:   'ctl'
		to:     'sat'
		fields: [sf('status', 'RxStatus')]
	}
	assert refused(['St'], s, [rw('Dyn', 'sat', 'model', ['St'], [])], '').contains('RxStatus')
}

fn test_more_than_sixteen_lanes_is_refused() {
	mut s := down_sigs()
	mut fields := []SigField{}
	for i in 0 .. 9 {
		fields << sf('v${i}', 'u64') // 18 lanes
	}
	s['Huge'] = SigInfo{
		name:   'Huge'
		from:   'ctl'
		to:     'sat'
		fields: fields
	}
	assert refused(['Huge'], s, [rw('Dyn', 'sat', 'model', ['Huge'], [])], '').contains('18 lanes')
}

fn test_lane_pack_and_unpack_are_inverse_for_every_type() {
	si := down_sigs()['Wide']
	pack := lane_pack_lines(si, 'v', 'l', '')
	assert pack == [
		'l[0] = u32(xlane_f64_bits(v.t))',
		'l[1] = u32(xlane_f64_bits(v.t) >> 32)',
		'l[2] = u32(u64(v.c))',
		'l[3] = u32(u64(v.c) >> 32)',
		'l[4] = xlane_f32_bits(v.g)',
		'l[5] = u32(u16(v.n)) | ((if v.ok { u32(1) } else { u32(0) }) << 16)',
	]
	unpack := lane_unpack_lines(si, 'st.xr', 2, 'inp.w', '')
	assert unpack == [
		'inp.w.t = xlane_f64_from((u64(st.xr[3]) << 32) | u64(st.xr[2]))',
		'inp.w.n = i16(st.xr[7])',
		'inp.w.ok = u8(st.xr[7] >> 16) != 0',
		'inp.w.g = xlane_f32_from(st.xr[6])',
		'inp.w.c = (u64(st.xr[5]) << 32) | u64(st.xr[4])',
	]
	assert lane_value('i64', 'a', LanePos{0, 0}) == 'i64((u64(a[1]) << 32) | u64(a[0]))'
	assert lane_value('RxStatus', 'a', LanePos{3, 8}) == 'xlane_rx_status(u8(a[3] >> 8))'
}

fn test_bit_cast_helpers_are_emitted_only_when_used() {
	s := down_sigs()
	assert xlane_helpers([s['PtState']]) == []string{}
	h := xlane_helpers([s['Wide']]).join('\n')
	assert h.contains('fn xlane_f32_bits(x f32) u32')
	assert h.contains('fn xlane_f64_from(l u64) f64')
}

fn down_model() Model {
	fbs := [rw('Pt', 'ctl', 'fast', [], ['PtState']),
		rw('Dyn', 'sat', 'model', ['PtState', 'Cmd'], [])]
	d := xdown_derive(all_sigs, down_sigs(), [], [], two_core_parts(), fbs, '') or { panic(err) }
	return Model{
		sig_of:      down_sigs()
		sig_names:   all_sigs.clone()
		part:        two_core_parts()
		target:      TargetCfg{
			threadx: true
		}
		xdown_names: d.names
		xdown_off:   d.off
		xdown_lanes: d.lanes
		xdown_total: d.total
		xdown_cells: d.cells
	}
}

fn test_layout_id_is_unchanged_without_down_channels_and_moves_with_them() {
	mut m := down_model()
	with := xcore_layout_id(m)
	m.xdown_names = []
	m.xdown_off = map[string]int{}
	m.xdown_cells = 0
	without := xcore_layout_id(m)
	assert with != without
	// an empty map hashes as it always did: a model with no down channel keeps its id
	assert without == xcore_layout_id(Model{})
	// the direction is part of the hash: the same name in the up map is a different layout
	up := Model{
		sig_of:      down_sigs()
		xcore_names: ['PtState']
		xcore_idx:   {
			'PtState': 0
		}
	}
	assert xcore_layout_id(up) != with
	// a word cell and a ring at one offset with one lane are two layouts
	m = down_model()
	m.xdown_cells = 0
	assert xcore_layout_id(m) != with
}

fn test_contract_header_carries_offsets_lanes_and_the_budget_guard() {
	h := xdown_gen_h(down_model()).join('\n')
	assert h.contains('#define XCORE_OW_PT_STATE_OFF 32u')
	assert h.contains('#define XCORE_OW_PT_STATE_WORDS 2u')
	assert h.contains('#define XCORE_OW_CMD_OFF 0u')
	assert h.contains('#define XCORE_OW_CELLS 1u')
	assert h.contains('#define XCORE_OW_CMD_WORDS 1u')
	assert h.contains('#define XCORE_OW_TOTAL 128u')
	assert h.contains('#if defined(XCORE_OW_MAX) && (XCORE_OW_TOTAL > XCORE_OW_MAX)')
	assert xdown_gen_h(Model{}) == []string{}
}

fn test_owner_boot_retracts_inits_every_channel_then_commits() {
	assert xdown_boot_lines(down_model()) == [
		'\tC.xcore_owner_begin() // owner->satellite window: retract, then init, then publish',
		'\tC.xcore_ow_init(u32(32), u32(2)) // PtState',
		'\tC.xcore_ow_init(u32(0), u32(1)) // Cmd',
		'\tC.xcore_owner_commit()',
	]
	assert xdown_boot_lines(Model{}) == []string{}
}

fn test_owner_writers_pack_and_publish_every_field() {
	m := down_model()
	g := xdown_pub_fns(m).join('\n')
	assert g.contains('fn xdown_pub_pt_state(v sig.PtState) {')
	assert g.contains('\tl[1] = v.inv')
	assert g.contains('\tC.xcore_opub_n(u32(32), 2, &l[0])')
	assert g.contains('fn xdown_pub_cmd(v sig.Cmd) {'), "a received signal is packed as an FB's is"
	assert g.contains('\tl[0] = v.cmd')
}

fn test_satellite_read_is_gated_and_keeps_the_port_default() {
	g := xdown_read_lines(down_model(), 'PtState')
	assert g[1] == '\tif C.xcore_down_read(u32(32), u32(2), &st.xr_pt_state[0]) != 0 {'
	assert g[2] == '\t\tinp.pt_state.seq = st.xr_pt_state[2]'
	assert g[3] == '\t\tinp.pt_state.inv = st.xr_pt_state[3]'
	assert g[4] == '\t}'
	// a one-word channel: nothing kept between dispatches
	c := xdown_read_lines(down_model(), 'Cmd')
	assert c[1..] == ['\tmut xr_cmd := [3]u32{}',
		'\tif C.xcore_down_read(u32(0), u32(1), &xr_cmd[0]) != 0 {', '\t\tinp.cmd.cmd = xr_cmd[2]',
		'\t}']
}

fn test_reader_state_lives_in_the_reading_thread() {
	mut m := down_model()
	assert xreader_state_fields(m, ['PtState', 'Cmd', 'Torque'], 'sat') == [
		'\txr_pt_state [4]u32 // PtState: owner nonce, seq, lanes (xcore_down_read)',
	]
	// the owner pass holds state for a WIDE up channel it reads, none for a down one
	m.xcore_xw_off = {
		'Wide': 0
	}
	assert xreader_state_fields(m, ['Wide', 'PtState'], '') == [
		'\txr_wide [7]u32 // Wide: seq, lanes (xcore_poll_n)',
	]
}

fn test_owner_wide_up_read_is_gated_on_the_layout_ack() {
	mut m := down_model()
	m.xcore_xw_off = {
		'Wide': 64
	}
	g := xup_wide_read_lines(m, 'Wide')
	assert g[0].starts_with('\tif C.xcore_layout_ok() != 0 {')
	assert g[1] == '\t\tC.xcore_poll_n(u32(64), 6, &st.xr_wide[0], &st.xr_wide[1])'
	assert g[2] == '\t\tif st.xr_wide[0] != 0 {'
	assert g[3] == '\t\t\tinp.wide.t = xlane_f64_from((u64(st.xr_wide[2]) << 32) | u64(st.xr_wide[1]))'
}

fn test_seams_are_linked_by_the_symbols_declared() {
	owner := glue_build_lines(xdown_owner_decls(down_model()), false)
	assert owner.contains(r'$(BOARD_XCORE_OWNER)')
	assert !owner.contains(r'$(BOARD_XCORE_SAT)')
	sat := glue_build_lines(['fn C.xcore_down_read(u32, u32, &u32) int'], false)
	assert sat.contains(r'$(BOARD_XCORE_SAT)')
	assert glue_build_lines([], false) == 'LOOM_GLUE_SRCS :=\n'
}

fn test_a_signal_the_comm_thread_sends_is_not_a_satellite_input() {
	mut s := down_sigs()
	s['Speed2'] = SigInfo{
		name:     'Speed2'
		from:     'ctl'
		to:       'can0'
		external: true
		bus:      'can0'
		fields:   [sf('kph', 'u32')]
	}
	msg := refused(['Speed2'], s, [rw('Pt', 'ctl', 'fast', [], ['Speed2']),
		rw('Dyn', 'sat', 'model', ['Speed2'], [])], '')
	assert msg.contains('is sent on bus "can0" and read by satellite fb "Dyn"')
}

// the pair pool and the bulk window the generator lays signals and pools out against are every
// two-core board's
fn test_the_pair_pool_and_the_bulk_window_match_the_boards() {
	boards := os.join_path(@VMODROOT, 'boards')
	mut seen := 0
	for b in os.ls(boards) or { panic(err) } {
		h := os.read_file(os.join_path(boards, b, 'xcore.h')) or { continue }
		seen++
		pool := h.split_into_lines().filter(it.starts_with('#define XCORE_IOC_N '))
		assert pool.len == 1, b
		assert pool[0].all_after('XCORE_IOC_N').trim_space().int() == xcore_pair_slots, b
		bulk := h.split_into_lines().filter(it.starts_with('#define XCORE_BULK_MAX '))
		assert bulk.len == 1, b
		assert bulk[0].all_after('XCORE_BULK_MAX').trim_space().trim_right('u').int() == xcore_bulk_max, b
	}
	assert seen >= 2, 'found ${seen} boards with an xcore.h: the H755 and the S32K358 each have one'
}

fn gain_param() ParamCfg {
	return ParamCfg{
		name:   'Gain'
		fields: [ParamField{
			name: 'k'
			typ:  'u16'
		}, ParamField{
			name: 'on'
			typ:  'bool'
		}]
	}
}

// @verifies REQ-PLACE-007
fn test_a_parameter_a_satellite_fb_reads_gets_a_channel() {
	d := xdown_derive([], down_sigs(), [], [gain_param()], two_core_parts(), [rw('S', 'sat', 'model',
		['Gain'], [])], '') or { panic(err) }
	assert d.names == ['Gain']
	assert d.lanes['Gain'] == 1 // u16 and bool
	assert d.param['Gain']
	// read on the owner only: its cell, no channel
	own := xdown_derive([], down_sigs(), [], [gain_param()], two_core_parts(), [rw('O', 'ctl', 'fast',
		['Gain'], [])], '') or { panic(err) }
	assert own.names == []
	// a hand-written satellite has no generated reader
	xdown_derive([], down_sigs(), [], [gain_param()], two_core_parts(), [rw('H', 'hand', 'hw', ['Gain'],
		[])], '') or {
		assert err.msg().contains('parameter "Gain" is read by fb "H"')
		assert err.msg().contains('hand-written satellite')
		return
	}
	assert false, 'a hand-written satellite reader was accepted'
}

// @verifies REQ-INV-006
fn test_a_signal_of_64_bytes_always_fits_whatever_its_fields() {
	many := fn (typ string, n int) []SigField {
		return []SigField{len: n, init: SigField{
			name: '${typ}_${index}'
			typ:  typ
		}}
	}
	assert sig_lanes(SigInfo{ fields: many('bool', 64) }) == xlane_max
	assert sig_lanes(SigInfo{ fields: many('i16', 32) }) == xlane_max
	// a narrow field before each wide one: what a struct would pad, the lanes do not
	mut mixed := []SigField{}
	for i in 0 .. 5 {
		mixed << many('u8', 1)
		mixed << many('u64', 1)
		mixed << many('i16', 1)
	}
	mixed << many('u8', 9)
	assert sig_lanes(SigInfo{ fields: mixed }) == xlane_max // 40 + 10 + 14 bytes
}

// xq_model: one queue each way, as build_model leaves them
fn xq_model(depth int) Model {
	mut m := down_model()
	m.sig_of['Up'] = SigInfo{
		name:   'Up'
		from:   'sat'
		to:     'ctl'
		queue:  3
		fields: [SigField{ name: 'v', typ: 'u32' }]
	}
	m.sig_of['Down'] = SigInfo{
		name:   'Down'
		from:   'ctl'
		to:     'sat'
		queue:  depth
		fields: [SigField{ name: 'v', typ: 'u32' }]
	}
	m.sig_names << ['Up', 'Down']
	xqueue_derive(mut m)
	return m
}

fn test_the_pieces_lie_behind_the_channels_and_apart() {
	base := down_model()
	m := xq_model(8)
	up := xqueue_of(m, 'Up') or { panic('no Up') }
	down := xqueue_of(m, 'Down') or { panic('no Down') }
	// owner window: the channels, Down's ring (4 + 8 * 2 words -> 128 bytes), Up's end
	assert down.ring == base.xdown_total && down.ring % 32 == 0
	assert up.end == down.ring + 128 && m.xdown_total == up.end + 16
	// satellite window: the channels, Up's ring (4 + 3 * 2 words -> 64 bytes), Down's end
	assert up.ring == base.xcore_xw_total && down.end == up.ring + 64
	assert m.xcore_xw_total == down.end + 16
}

fn test_the_layout_id_covers_the_queues() {
	id := xcore_layout_id(xq_model(8))
	assert id != xcore_layout_id(down_model())
	assert id != xcore_layout_id(xq_model(9))
	assert id == xcore_layout_id(xq_model(8))
}
