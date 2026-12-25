module main

import os
import toml
import tools.sysmodel

// A ThreadX node of a thousand signals (docs/multicore-perf.md "What a signal costs in RAM"): every one
// has a cell of its own, and the pool in gen/ioc_cells.h is as large as the node and no larger. Runs
// the real generator on testdata/threadx_node with a thousand received signals appended, one FB
// reading them all. Half cross in the scalar pool (ioc_pool.c), half carry a reception
// status too and cross as a struct in the byte pool (iocb.c).

const many = 1000
const many_dir = os.join_path(@DIR, 'testdata', 'threadx_node')

fn test_a_thousand_signals_have_a_cell_each() {
	tmp := os.join_path(os.temp_dir(), 'many_signals_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(tmp) or { panic(err) }
	mut ecu := os.read_file(os.join_path(many_dir, 'ecu.toml')) or { panic(err) }
	mut dbc := os.read_file(os.join_path(many_dir, 'bus.dbc')) or { panic(err) }
	mut names := []string{}
	for i in 0 .. many {
		n := 'Sig${i:04}'
		names << '"${n}"'
		fields, len, bits, max := if i % 2 == 0 {
			'v = "u32"', 4, 32, u32(4294967295)
		} else {
			'v = "u16", status = "RxStatus"', 2, 16, u32(65535)
		}
		ecu += '\n[[signal]]\nname = "${n}"\nfields = { ${fields} }\nfrom = "can0"\nto = "app"\n'
		// 29-bit ids, clear of the fixture's
		dbc += '\nBO_ ${u32(0x90000000) + u32(i)} Frame${i:04}: ${len} Tester\n SG_ ${n} : 0|${bits}@1+ (1,0) [0|${max}] "" SUT\n'
	}
	ecu += '\n[[fb]]\nname = "Reader"\nthread = "load_mid"\n  [[fb.handler]]\n  name = "on_50ms"\n  period_ms = 50\n  reads = [${names.join(', ')}]\n'
	cfg := os.join_path(tmp, 'ecu.toml')
	bus := os.join_path(tmp, 'bus.dbc')
	os.write_file(cfg, ecu) or { panic(err) }
	os.write_file(bus, dbc) or { panic(err) }
	r := os.exec([sysmodel.tool_binary('loom2v') or { panic(err) }, cfg, bus,
		os.join_path(tmp, 'sig.v'), os.join_path(tmp, 'ports.v'), os.join_path(tmp, 'gen.v'),
		os.join_path(tmp, 'manifest.csv')])
	assert r.exit_code == 0, r.output
	h := os.read_file(os.join_path(tmp, 'ioc_cells.h')) or { panic(err) }
	glue := os.read_file(os.join_path(tmp, 'gen.v')) or { panic(err) }
	// the scalar cells: the fixture's own two (Command, Workload) beside the half
	scalars := many / 2 + 2
	assert h.contains('#define IOC_ONE_N ${scalars} ') && h.contains('#define IOC_TWO_N 0 '), h
	one_cell_each(glue, 'C.ioc_pub(', 'C.ioc_get', scalars)
	assert h.contains('#define IOCB_N ${many / 2} ') && h.contains('#define IOCB_MEM_BYTES ${4 * many / 2} '), h
	one_cell_each(glue, 'C.iocb_pub(', 'C.iocb_get', many / 2)
	// the reading thread's stack holds what it reads, measured on the target: 4 bytes a signal for the
	// copy its FB is handed, and the 8 a scalar cell is read into
	assert stack_of(glue, 'load_mid') >= 4096 - fb_stack_ports + many * 4 + many / 2 * 8
	// and a thread that reads none keeps its own
	assert stack_of(glue, 'load_fast') == 4096
}

fn stack_of(glue string, thr string) int {
	return glue.all_after('g_${thr}_stack [').all_before(']').int() - stack_guard_room
}

// a second core's wrapper holds the words of what it exchanges with the owner's image beside the copy its
// FB is handed: three for a one-word signal read, a signal's own for one written
fn test_a_satellite_stack_holds_the_words_of_its_channels() {
	mut m := Model{}
	mut lists := map[string][]string{}
	for list, n in {
		'reads':  780
		'writes': 800
	} {
		for i in 0 .. n {
			name := '${list}${i}'
			lists[list] << '"${name}"'
			m.sig_of[name] = u32_sig(name, '')
			if list == 'writes' {
				m.xcore_xw_off[name] = 4 * i
			}
		}
	}
	doc := toml.parse_text('[[fb]]\nname = "Far"\nthread = "m4"\n[[fb.handler]]\nname = "on_10ms"\nreads = [${lists['reads'].join(', ')}]\nwrites = [${lists['writes'].join(', ')}]\n') or {
		panic(err)
	}
	m.part.by_part['sat'] = doc.value('fb').array()
	m.part.threads_of['sat'] = ['m4']
	m.part.fb_thread['Far'] = 'm4'
	owner := fb_stack_bytes(m, 'sat', 'm4')
	assert owner >= 4096 - fb_stack_ports + 780 * (4 + 8)
	m.part.external['sat'] = true
	assert fb_stack_bytes(m, 'sat', 'm4') >= 4096 - fb_stack_ports + 780 * (4 + 12) + 800 * 4
}

fn u32_sig(name string, bus string) SigInfo {
	return SigInfo{
		name:     name
		bus:      bus
		external: true
		fields:   [SigField{
			name: 'v'
			typ:  'u32'
		}]
	}
}

// a sent frame's function holds the structs of the signals in that frame, so the comm thread's stack
// follows the fullest frame and not how many are sent
fn test_the_comm_stack_grows_with_the_fullest_frame() {
	mut m := Model{}
	for i in 0 .. 1000 {
		m.sig_names << 'S${i}'
		m.sig_of['S${i}'] = SigInfo{
			...u32_sig('S${i}', 'can0')
			dbc_msg: 'm${i / 8}'
		}
	}
	assert comm_stack_bytes(m, 8192) == 8192, 'eight signals a frame need no more'
	for i in 0 .. 1000 {
		m.sig_of['S${i}'] = SigInfo{
			...u32_sig('S${i}', 'can0')
			dbc_msg: 'm${i / 200}'
		}
	}
	sent := comm_stack_bytes(m, 8192)
	assert sent >= 8192 + 200 * 24 - 512
	// a received frame is decoded in the thread's own body, beneath the sending
	for i in 0 .. 100 {
		m.sig_names << 'R${i}'
		m.fb_reads['R${i}'] = 1
		m.sig_of['R${i}'] = SigInfo{
			...u32_sig('R${i}', 'can0')
			rx:      true
			dbc_msg: 'received'
		}
	}
	assert comm_stack_bytes(m, 8192) >= sent + 100 * 24 - 8
}

// one_cell_each: indexes 0..n are each published in the glue and read in it, once, and no other is
fn one_cell_each(glue string, put string, get string, n int) {
	mut published := map[int]int{}
	mut read := map[int]int{}
	for l in glue.split_into_lines() {
		if l.starts_with('fn ') {
			continue
		}
		if l.contains(put) {
			published[l.all_after(put).all_before(',').int()]++
		} else if l.contains(get) {
			read[l.all_after(get).all_after('(').all_before(',').int()]++
		}
	}
	for i in 0 .. n {
		assert published[i] == 1 && read[i] == 1, '${put} cell ${i}: published ${published[i]}, read ${read[i]}'
	}
	assert published.len == n && read.len == n
}
