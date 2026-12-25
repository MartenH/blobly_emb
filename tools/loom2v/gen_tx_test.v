module main

// @verifies REQ-COM-006 REQ-COM-011 REQ-PLACE-005
import tools.candb

// The CAN send template (gen_tx.v): one function per sent frame, the same on the PC and on the boards.

fn tx_sig(name string, val_type string, transport string) SigInfo {
	return SigInfo{
		name:      name
		from:      'app'
		to:        'can0'
		bus:       'can0'
		external:  true
		transport: transport
		fields:    [SigField{
			name: 'v'
			typ:  val_type
		}]
		val_field: 'v'
		val_type:  val_type
		dbc_msg:   'status_frame'
		dbc_lanes: [candb.Signal{
			name:   name
			length: 8
		}]
		dbc_init:  [u8(0), 0, 0, 0, 0, 0, 0, 0]
	}
}

fn tx_model(mode string) Model {
	mut m := Model{
		sig_names: ['Speed', 'Temp', 'On']
		target:    TargetCfg{
			threadx: true
		}
		telem:     TelemetryCfg{
			bus: 'can0'
		}
	}
	m.sig_of['Speed'] = tx_sig('Speed', 'u16', 'triple')
	m.sig_of['Temp'] = tx_sig('Temp', 'f32', 'triple')
	m.sig_of['On'] = tx_sig('On', 'bool', 'triple')
	m.frames.tx_mode['status_frame'] = mode
	m.frames.tx_cycle_us['status_frame'] = 20_000
	return m
}

fn protect(mut m Model) {
	m.frames.frame_bus['status_frame'] = 'can0'
	m.frames.e2e_on['status_frame'] = true
	m.frames.e2e_id['status_frame'] = 0x44
	m.frames.e2e_crc['status_frame'] = 7
	m.frames.e2e_ctr['status_frame'] = 6
}

// stub_owner: an owner whose sources read alike, so what is left of a frame's function is the template
fn stub_owner(state string, prefix string, ch string) TxOwner {
	return TxOwner{
		state:  state
		prefix: prefix
		ch:     ch
		source: fn (si SigInfo, v string) TxSource {
			return TxSource{
				have: 'LATEST(${v})'
			}
		}
	}
}

// Every mode, protected or not: the comm thread's function for a frame is the host bridge's.
fn test_the_board_sends_a_frame_with_the_pc_s_code() {
	for mode in ['cyclic', 'event', 'mixed'] {
		for protected in [false, true] {
			mut m := tx_model(mode)
			if protected {
				protect(mut m)
			}
			h := tx_frame_fn(m, 'status_frame', m.sig_names, 'can0', stub_owner('Bridge_can0_state',
				'tx_can0_', 'st.chan')).join('\n')
			t := tx_frame_fn(m, 'status_frame', m.sig_names, 'can0', stub_owner('Comm_state', 'comm_tx_',
				'ch')).join('\n')
			assert h.contains('e2e_tx_status_frame') == protected
			assert h.replace('Bridge_can0_state', 'Comm_state').replace('tx_can0_status_frame', 'comm_tx_status_frame').replace('st.chan.',
				'ch.') == t.replace(', mut ch can.Channel', ''), 'host:\n${h}\ntarget:\n${t}'
		}
	}
}

// A board's frame carries as many signals as its DBC message has, each through its own encoder: a
// word where its value fits one, its struct where it does not.
fn test_a_board_packs_several_signals_into_one_frame() {
	mut m := tx_model('cyclic')
	m.word_cells = {
		'Speed': 3
		'On':    4
	}
	g := tx_target_fns(m).join('\n')
	assert g.count('fn comm_tx_status_frame(') == 1, g
	mut at := 0
	for s in ['if !st.tx_status_frame_st.due(now, 20000) || !ch.tx_ready() {', 'mut fr := can.Frame{',
		'C.ioc_get_ever(3, &v_speed_a, &v_speed_b) != 0', 'v_speed.v = u16(v_speed_a)',
		'status_frame_speed_set(mut fr.data, f64(v_speed.v))', 'C.iocb_get_ever(0, &v_temp) != 0',
		'status_frame_temp_set(mut fr.data, f64(v_temp.v))', 'v_on.v = v_on_a != 0',
		'status_frame_on_set(mut fr.data, if v_on.v { f64(1) } else { f64(0) })', 'if ch.send(fr) {',
		'st.tx_status_frame_st.mark_sent(now)', 'st.tx_sat.add(sat)'] {
		at += g[at..].index(s) or { panic('missing or out of order: ${s}\n${g}') }
	}
}

// A cyclic or mixed frame goes out from boot; one that says something happened waits for a value.
fn test_an_event_frame_waits_for_a_value_and_a_cyclic_one_does_not() {
	for mode, waits in {
		'cyclic':    false
		'mixed':     false
		'event':     true
	} {
		g := tx_target_fns(with_cells(tx_model(mode))).join('\n')
		assert g.contains('if !any || !st.tx_status_frame_st.should_send(') == waits, '${mode}\n${g}'
		assert g.contains('st.tx_status_frame_st.should_send(') == (mode != 'cyclic'), '${mode}\n${g}'
	}
	assert '\tst.tx_status_frame_st = com.TxState{' in tx_target_init(tx_model('event'))
	assert tx_target_init(tx_model('cyclic')) == []string{}
}

fn with_cells(m Model) Model {
	return Model{
		...m
		word_cells: {
			'Speed': 0
			'On':    1
		}
	}
}

// A refused send gives the alive counter back, so the retry repeats it; nothing else is kept.
fn test_a_refused_send_rewinds_the_counter_on_the_board() {
	mut m := with_cells(tx_model('cyclic'))
	protect(mut m)
	g := tx_target_fns(m).join('\n')
	sent := g.all_after('if ch.send(fr) {')
	assert g.contains('e2e_save := st.e2e_tx_status_frame'), g
	assert sent.all_after('} else {').contains('st.e2e_tx_status_frame = e2e_save'), g
	assert g.all_after('_on_set(').contains('.protect('), 'protected before it was packed'
}

// A multiplexed signal of another page than the initial one goes out beside its multiplexor (the refusal: xcore_down_gen_test.v).
fn test_a_multiplexed_signal_is_sent_with_its_multiplexor() {
	mut m := with_cells(tx_model('cyclic'))
	m.sig_of['Speed'] = SigInfo{
		...tx_sig('Speed', 'u16', 'triple')
		dbc_lanes: [candb.Signal{
			name:           'Speed'
			is_multiplexor: true
		}]
	}
	m.sig_of['Temp'] = SigInfo{
		...tx_sig('Temp', 'f32', 'triple')
		dbc_lanes:    [candb.Signal{
			name:              'Temp'
			is_multiplexed:    true
			multiplexor_value: 1
		}]
		dbc_off_page: true
	}
	g := tx_target_fns(m).join('\n')
	assert g.contains('if status_frame_speed_raw(fr.data) == 1 && status_frame_temp_set(mut fr.data'), g
	assert g.all_before('status_frame_temp_set').contains('status_frame_speed_set'), 'packed before its page'
}

// A received signal that needs the byte IOC but is one word (an f32) may be read on any number of
// threads: its cell is one plain load.
fn test_a_received_one_word_struct_has_any_number_of_reader_threads() {
	mut m := tx_model('cyclic')
	m.sig_of['Temp'] = SigInfo{
		...tx_sig('Temp', 'f32', 'triple')
		rx: true
	}
	m.part.fb_thread = {
		'A': 'fast'
		'B': 'slow'
	}
	m.fb_reads_by['A'] = ['Temp']
	m.fb_reads_by['B'] = ['Temp']
	m.fb_reads_owner['Temp'] = 2
	m.fb_reads['Temp'] = 2
	assert 'Temp' in rx_iocb_idx(m)
	validate_rx_target(m) // refuses by panic
}
