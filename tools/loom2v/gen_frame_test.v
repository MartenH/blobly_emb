module main

import os
import tools.ecumodel
import tools.sysmodel
import toml

// The signals of one received frame cross as one value (gen_frame.v): which signals form one, what a
// checked frame costs between the cores, and a generated node run on the PC — its own bridge, its own
// cells, a scripted CAN driver (testdata/frame_node/driver) in place of the bus.
// @verifies REQ-PLACE-015

const frame_node = os.join_path(@DIR, 'testdata', 'frame_node')

fn frame_tool(name string) string {
	return sysmodel.tool_binary(name) or { panic(err) }
}

fn frame_run(cmd []string) string {
	r := os.exec(cmd)
	assert r.exit_code == 0, '${cmd.join(' ')}\n${r.output}'
	return r.output
}

fn frame_sig(name string, typ string, status bool, lost string) SigInfo {
	mut fields := [SigField{ name: 'v', typ: typ }]
	if status {
		fields << SigField{
			name: 'status'
			typ:  'RxStatus'
		}
	}
	if lost != '' {
		fields << SigField{
			name: 'lost'
			typ:  lost
		}
	}
	return SigInfo{
		name:       name
		fields:     fields
		external:   true
		rx:         true
		bus:        'can0'
		dbc_msg:    'speeds'
		val_field:  'v'
		val_type:   typ
		has_status: status
		lost_type:  lost
	}
}

fn frame_rw(name string, part string, thr string, reads []string) FbRW {
	return FbRW{
		name:   name
		part:   part
		thread: thr
		reads:  reads
	}
}

fn test_a_reader_gets_the_signals_it_reads_and_one_alone_is_no_group() {
	names := ['A', 'B', 'C', 'Q']
	mut sigs := map[string]SigInfo{}
	for n in names {
		sigs[n] = frame_sig(n, 'u16', true, 'u16')
	}
	sigs['Q'] = SigInfo{
		...frame_sig('Q', 'u16', true, 'u16')
		queue: 4
	}
	g := rx_groups_of(names, sigs, PartMap{}, [
		frame_rw('X', 'p', 'x', ['A', 'B', 'Q']),
		frame_rw('X2', 'p', 'x', ['C']),
		frame_rw('Y', 'q', 'y', ['B']),
	], '', TargetCfg{})
	assert g.len == 1
	assert g[0].name == 'Rx_can0_speeds_to_p' && g[0].sigs == ['A', 'B', 'C'] // a queued one has its own
	assert g[0].si.fields.map('${it.name} ${it.typ}') == ['v_a u16', 'v_b u16', 'v_c u16', 'rx_lost u16',
		'rx_status RxStatus']
}

fn test_a_frame_wider_than_a_cell_is_read_in_parts() {
	mut names := []string{}
	mut sigs := map[string]SigInfo{}
	for i in 0 .. 9 {
		names << 'W${i}'
		sigs[names[i]] = frame_sig(names[i], 'u64', false, '')
	}
	g := rx_groups_of(names, sigs, PartMap{}, [frame_rw('X', 'p', 'x', names)], '', TargetCfg{})
	assert g.map(it.sigs.len) == [8] // 64 bytes; the ninth is alone
}

// A SecOC check that fails moves the status, and the signals without one keep their last value.
fn test_a_signal_without_a_status_keeps_its_value_through_a_failed_check() {
	names := ['A', 'B', 'Plain']
	mut m := Model{
		sig_names: names
	}
	m.sig_of['A'] = frame_sig('A', 'u16', true, '')
	m.sig_of['B'] = frame_sig('B', 'u16', true, '')
	m.sig_of['Plain'] = frame_sig('Plain', 'u16', false, '')
	m.frames.secoc_on['speeds'] = true
	m.frames.frame_bus['speeds'] = 'can0'
	m.rx_groups = rx_groups_of(names, m.sig_of, PartMap{}, [frame_rw('X', 'p', 'x', names)], '', TargetCfg{})
	assert rx_group_held(m, m.rx_groups[0])
	out := rx_group_lines(m, 'speeds', 'can0', 'p', '', true, '').join('\n')
	assert out.contains('if p != .integrity {\n\tst.rxf_rx_can0_speeds_to_p.v_plain = v_plain.v\n}'), out
	assert out.contains('\nst.rxf_rx_can0_speeds_to_p.rx_status = rx_status_of(p)\nC.iocb_pub('), out
	silent := rx_group_lines(m, 'speeds', 'can0', '', 'timeout', false, '').join('\n')
	assert silent.contains('.v_plain = v_plain.v') && silent.contains('.rx_status = .timeout'), silent
}

// A handler that reads one signal of a frame holds the whole frame while it reads it, where another
// handler of its thread reads the rest.
fn test_a_handlers_stack_holds_the_frames_it_reads() {
	doc := toml.parse_text('[[fb]]\nname = "X"\n[[fb.handler]]\nreads = ["A0", "A1", "A2", "A3", "A4", "A5", "A6", "A7", "A8", "A9"]\n') or {
		panic(err)
	}
	mut m := Model{
		target: TargetCfg{
			on:      true
			threadx: true
		}
	}
	m.part.by_part['p'] = doc.value('fb').array()
	m.part.threads_of['p'] = ['x']
	m.part.fb_thread['X'] = 'x'
	mut names := []string{}
	for f in 0 .. 10 {
		for s in ['A${f}', 'B${f}', 'C${f}', 'D${f}', 'E${f}', 'F${f}', 'G${f}', 'H${f}'] {
			names << s
			m.sig_of[s] = SigInfo{
				...frame_sig(s, 'u64', false, '')
				dbc_msg: 'f${f}'
			}
		}
	}
	alone := fb_stack_bytes(m, 'p', 'x')
	m.rx_groups = rx_groups_of(names, m.sig_of, m.part, [frame_rw('X', 'p', 'x', names)], '', m.target)
	assert m.rx_groups.len == 10
	assert fb_stack_bytes(m, 'p', 'x') >= alone + 10 * 64 - fb_stack_ports
}

// The numbers of cells no thread reads any more still count against the pool, whose end the frames'
// cells are numbered from.
fn test_a_cell_a_frame_replaced_keeps_its_number() {
	m := Model{
		host_numbered: 3000
		host_cells:    []ecumodel.HostCell{len: 10}
	}
	assert host_cell_numbers(m, 10 + 1500) == 4500 // 3000 from below, 1500 from above
}

// Eight checked 16-bit signals read on both cores of an h755 node: 5 words, one 128-byte channel,
// where a channel each was 768.
fn test_a_checked_frame_crosses_the_cores_in_one_channel() {
	tmp := os.join_path(os.vtmp_dir(), 'gen_frame_xcore_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	defer {
		os.rmdir_all(tmp) or {}
	}
	ex := os.join_path(tmp, 'two_core')
	os.mkdir_all(ex) or { panic(err) }
	src := os.join_path(@DIR, 'testdata', 'two_core')
	mut ecu := os.read_file(os.join_path(src, 'ecu.toml')) or { panic(err) }
	mut dbc := os.read_file(os.join_path(src, 'bus.dbc')) or { panic(err) }
	mut names := []string{}
	mut bits := ''
	mut decl := '\n[[frame]]\nname = "ChkF"\nbus  = "can0"\ne2e  = { data_id = 5, crc_pos = 62, counter_pos = 63, timeout_ms = 300 }\n'
	for i in 0 .. 8 {
		names << '"Chk${i}"'
		bits += ' SG_ Chk${i} : ${16 * i}|16@1- (1,0) [-32768|32767] "" SUT\n'
		decl += '\n[[signal]]\nname   = "Chk${i}"\nfields = { v = "i16", status = "RxStatus", lost = "u16" }\nfrom   = "can0"\nto     = "app"\n'
	}
	list := names.join(', ')
	for a, b in {
		'fd        = false':                  'fd        = true'
		'reads     = ["Command", "LoadCmd"]': 'reads     = ["Command", "LoadCmd", ${list}]'
		'writes    = ["M4Count"]':            'reads     = [${list}]\nwrites    = ["M4Count"]'
	} {
		assert ecu.count(a) == 1, a
		ecu = ecu.replace(a, b)
	}
	assert dbc.count('BO_ 512 ') == 1
	dbc = dbc.replace('BO_ 512 ', 'BO_ 300 ChkF: 64 Tester\n${bits}\nBO_ 512 ')
	os.write_file(os.join_path(ex, 'ecu.toml'), ecu + decl) or { panic(err) }
	os.write_file(os.join_path(ex, 'bus.dbc'), dbc) or { panic(err) }
	frame_run([frame_tool('loom2v'), os.join_path(ex, 'ecu.toml'), os.join_path(ex, 'bus.dbc'),
		os.join_path(tmp, 'sig.v'), os.join_path(tmp, 'ports.v'), os.join_path(tmp, 'gen.v'),
		os.join_path(tmp, 'manifest.csv')])
	head := os.read_file(os.join_path(tmp, 'xcore_gen.h')) or { panic(err) }
	assert head.contains('#define XCORE_OW_RX_CAN0_CHK_F_DOWN_WORDS 5u'), head
	assert head.contains('#define XCORE_OW_TOTAL 128u'), head
	assert !head.contains('XCORE_OW_CHK0'), head
	owner := os.read_file(os.join_path(tmp, 'gen.v')) or { panic(err) }
	assert owner.count('&f_rx_can0_chk_f_to_ctrl_slow) // to ctrl_slow') == 2 // the frame, and its timeout
	assert !owner.contains('&v_chk0)'), owner
	assert owner.count('xdown_pub_rx_can0_chk_f_down(f_rx_can0_chk_f_down)') == 2
	sat := os.read_file(os.join_path(tmp, 'two_core_m4', 'gen', 'loom_gen.v')) or { panic(err) }
	assert sat.count('if C.xcore_down_read(') == 1
	assert sat.contains('inp.chk7.v = i16(st.xr_rx_can0_chk_f_down[5] >> 16)'), sat
	assert sat.contains('inp.chk7.status = xlane_rx_status(u8(st.xr_rx_can0_chk_f_down[6] >> 16))'), sat
}

fn test_a_generated_node_hands_its_fbs_whole_frames() {
	tmp := os.join_path(os.vtmp_dir(), 'gen_frame_run_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.cp_all(frame_node, tmp, true) or { panic(err) }
	for d in ['gen', 'sig', 'ports'] {
		os.mkdir_all(os.join_path(tmp, d)) or { panic(err) }
	}
	ecu, dbc := os.join_path(tmp, 'ecu.toml'), os.join_path(tmp, 'bus.dbc')
	frame_run([frame_tool('dbc2cfg'), dbc, os.join_path(tmp, 'gen', 'dbc_gen.v')])
	frame_run([frame_tool('cfg2v'), ecu, os.join_path(tmp, 'gen', 'ecu_gen.v')])
	frame_run([frame_tool('loom2v'), ecu, dbc, os.join_path(tmp, 'sig', 'signals_gen.v'),
		os.join_path(tmp, 'ports', 'ports_gen.v'), os.join_path(tmp, 'gen', 'loom_gen.v'),
		os.join_path(tmp, 'gen', 'manifest.csv')])
	glue := os.read_file(os.join_path(tmp, 'gen', 'loom_gen.v')) or { panic(err) }
	// two cells: the frame for `app`, one signal for `other`
	assert glue.count('\tC.iocb_cfg(') == 2, glue
	bin := os.join_path(tmp, 'app_bin')
	frame_run([@VEXE, '-cc', 'cc', '-gc', 'none', '-path', '@vlib|@vmodules|${tmp}|${@VMODROOT}',
		'-o', bin, tmp])
	out := frame_run(['timeout', '20', bin]).split_into_lines()
	assert out.filter(it.starts_with('watch')) == ['watch never_received', 'watch ok', 'watch integrity',
		'watch timeout'], out.str()
	alone := out.filter(it.starts_with('alone'))
	assert alone.len >= 2 && alone[..2] == ['alone ok', 'alone integrity'], out.str()
	// not the last line always: the thread of `alone` may print its timeout before the program ends
	assert out.filter(it.starts_with('torn')) == ['torn 0 oks true'], out.str()
}
