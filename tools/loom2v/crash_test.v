module main

// The crash record (gen_crash.v, docs/lifecycle.md "A crash"): the names every thread's record
// carries, against the manifest's; the crash fault and the crash data identifier; what is refused.
// Runs the real generator on testdata/threadx_node.
import os
import tools.sysmodel

const crash_fixture = os.join_path(@DIR, 'testdata', 'threadx_node')

const crash_conn = '
[isotp]
bus   = "can0"
rx_id = 0x7B0
tx_id = 0x7B8
'

const crash_a_fault = '
[[fault]]
name   = "Crashed"
dtc    = 0x060600
on     = "crash"
freeze = [0x0121]

[nvm]
min_write_ms = 1000
'

const crash_a_did = '
[[did]]
id    = 0x0121
crash = true
'

struct CrashGen {
	code     int
	out      string
	glue     string
	manifest string
}

fn crash_gen(name string, edit fn (string) string, extra string) CrashGen {
	tmp := os.join_path(os.temp_dir(), 'crash_${name}_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(tmp) or { panic(err) }
	ecu := os.join_path(tmp, 'ecu.toml')
	src := os.read_file(os.join_path(crash_fixture, 'ecu.toml')) or { panic(err) }
	os.write_file(ecu, edit(src) + extra) or { panic(err) }
	dbc := os.join_path(tmp, 'bus.dbc')
	os.cp(os.join_path(crash_fixture, 'bus.dbc'), dbc) or { panic(err) }
	glue := os.join_path(tmp, 'gen.v')
	manifest := os.join_path(tmp, 'manifest.csv')
	r := os.exec([sysmodel.tool_binary('loom2v') or { panic(err) }, ecu, dbc, os.join_path(tmp,
		'sig.v'), os.join_path(tmp, 'ports.v'), glue, manifest])
	return CrashGen{r.exit_code, r.output, os.read_file(glue) or { '' }, os.read_file(manifest) or {
		''
	}}
}

fn as_it_is(s string) string {
	return s
}

fn no_trace(s string) string {
	at := s.index('[trace]') or { panic('the fixture has no [trace]') }
	end := s.index_after('\n\n', at) or { panic('no end of [trace]') }
	return s[..at] + s[end + 2..]
}

fn crash_binds(glue string) []string {
	return glue.split_into_lines().filter(it.starts_with('\tC.crash_bind(')).map(it.trim_space())
}

// find is where `what` starts, looked for from `from`; none is a failure
fn find(glue string, what string, from int) int {
	return glue.index_after(what, from) or {
		assert false, 'no `${what}` after ${from}'
		return -1
	}
}

// @verifies REQ-ECU-033
// A thread's id in the record is its row in the manifest, whether the node traces or not.
fn test_threads_are_named_as_the_manifest_numbers_them() {
	want := [
		'C.crash_bind(&g_crash_names[0][0], &g_comm_tcb[0], u32(1), unsafe { nil })',
		'C.crash_bind(&g_crash_names[1][0], &g_load_fast_tcb[0], u32(2), g_sched_load_fast.running_ref())',
		'C.crash_bind(&g_crash_names[2][0], &g_load_mid_tcb[0], u32(3), g_sched_load_mid.running_ref())',
		'C.crash_bind(&g_crash_names[3][0], &g_ctrl_slow_tcb[0], u32(4), g_sched_ctrl_slow.running_ref())',
	]
	r := crash_gen('names', as_it_is, '')
	assert r.code == 0, r.out
	assert crash_binds(r.glue) == want
	rows := r.manifest.split_into_lines().filter(it.starts_with('thread,')).map(it.split(',')[1..3].join(' '))
	assert rows == ['1 comm', '2 load_fast', '3 load_mid', '4 ctrl_slow', '5 tx_system_timer'], rows.str()
	assert r.glue.contains('\tg_crash_names [4][4]u32')
	quiet := crash_gen('names_quiet', no_trace, '')
	assert quiet.code == 0, quiet.out
	assert crash_binds(quiet.glue) == want
	assert !quiet.glue.contains('trace_bind_thread')
}

// @verifies REQ-ECU-033 REQ-DIAG-128
// The record holds a handler's place on its thread; the DID holds the manifest's id of it.
fn test_a_handler_is_told_by_its_id_in_the_manifest() {
	r := crash_gen('handlers', as_it_is, crash_conn + crash_a_did)
	assert r.code == 0, r.out
	hands := r.manifest.split_into_lines().filter(it != '' && it[0].is_digit()).map(it.split(','))
	assert hands.map('${it[0]} ${it[3]} ${it[6]}') == ['0 LoadFast load_fast', '1 LoadMid load_mid',
		'2 Governor ctrl_slow', '3 LoadSlow ctrl_slow'], hands.str()
	from := find(r.glue, 'fn crash_handler_id(core u32, thr u32, place u32) u32 {', 0)
	f := r.glue[from..find(r.glue, '\n}', from)]
	assert f.contains('0x2 {\n\t\t\tif place < 1 {\n\t\t\t\treturn place\n'), f
	assert f.contains('0x3 {\n\t\t\tif place < 1 {\n\t\t\t\treturn place + 1\n'), f
	assert f.contains('0x4 {\n\t\t\tif place < 2 {\n\t\t\t\treturn place + 2\n'), f
	assert f.ends_with('return ecu.crash_no_handler'), f
}

fn test_ids_with_a_gap_are_told_in_runs() {
	assert crash_handler_arm(1, 2, [3, 4, 7]) == ['\t\t0x102 {', '\t\t\tif place < 2 {',
		'\t\t\t\treturn place + 3', '\t\t\t}', '\t\t\tif place < 3 {', '\t\t\t\treturn place + 5',
		'\t\t\t}', '\t\t}']
	assert crash_handler_arm(0, 1, []) == []string{}
}

// @verifies REQ-DIAG-128 REQ-DIAG-129
// The comm thread reads both cores' records before its first pass, core 0's last so that it is the
// one told; the DID is filled before a snapshot can take it; and the records go only once the fault
// memory has the crash and was persisted with it (fault.StartTest.take_done).
fn test_the_comm_thread_reports_the_crash_once_a_start() {
	r := crash_gen('told', as_it_is, crash_conn + crash_a_fault + crash_a_did)
	assert r.code == 0, r.out
	core1 := find(r.glue, 'if C.crash_read(1, &g_crash.w[0]) != 0 {\n\t\tg_crash.left(1)', 0)
	core0 := find(r.glue, 'if C.crash_read(0, &g_crash.w[0]) != 0 {\n\t\tg_crash.left(0)', core1)
	did := find(r.glue, 'g_diag.server.dids[0].data[i] = g_crash.did(i)', core0)
	result := find(r.glue, 'g_crash_test.failed = g_crash.happened()', did)
	step := find(r.glue, 'g_crash_test.step(mut g_fmem, 0)', result)
	persisted := find(r.glue, 'g_fmem.persist(t1, false)', step)
	taken := find(r.glue, 'if g_crash_test.take_done(&g_fmem) {', persisted)
	find(r.glue, 'C.crash_clear(0)\n\t\t\tC.crash_clear(1)', taken)
	assert r.glue.count('C.crash_clear(0)') == 1
}

// A node that has only the data identifier: nothing waits for the record, so it goes when read.
fn test_a_did_alone_drops_the_record_when_it_is_read() {
	r := crash_gen('did', as_it_is, crash_conn + crash_a_did)
	assert r.code == 0, r.out
	did := find(r.glue, 'g_diag.server.dids[0].data[i] = g_crash.did(i)', 0)
	find(r.glue, '\tC.crash_clear(0)\n\tC.crash_clear(1)', did)
	assert !r.glue.contains('g_crash_test')
}

// A node that reports nothing leaves the record where it is, for a debugger.
fn test_a_node_that_reports_nothing_reads_no_record() {
	r := crash_gen('none', as_it_is, crash_conn)
	assert r.code == 0, r.out
	assert crash_binds(r.glue).len == 4
	for what in ['C.crash_read', 'C.crash_clear', 'g_crash ecu', 'crash_handler_id'] {
		assert !r.glue.contains(what), what
	}
}

struct Refused {
	extra string
	says  string
}

fn test_what_a_crash_fault_or_did_cannot_be() {
	did_with := fn (line string) string {
		return crash_conn + crash_a_did + line + '\n'
	}
	fault_with := fn (line string) string {
		return crash_conn + crash_a_did + crash_a_fault.replace('on     = "crash"', 'on     = "crash"\n' + line)
	}
	for i, c in [
		Refused{crash_a_did, 'an [isotp] connection'},
		Refused{did_with('bytes = "00"'), '`bytes` has no place there'},
		Refused{did_with('writable = true'), '`writable` has no place there'},
		Refused{did_with('') + '\n[[did]]\nid = 0x0122\ncrash = true\n', 'one says it'},
		Refused{fault_with('from   = "LoadSlow.on_100ms"'), 'it takes no `from`'},
		Refused{fault_with('signal = "Command"'), 'it takes no `signal`'},
		Refused{fault_with('debounce = { kind = "counter", fail = 3 }'), 'it takes no `debounce`'},
		Refused{fault_with('') +
			'\n[[fault]]\nname = "CrashedAgain"\ndtc = 0x060601\non = "crash"\n', 'is one fault'},
	] {
		r := crash_gen('refused${i}', as_it_is, c.extra)
		assert r.code != 0, c.says
		assert r.out.contains(c.says), '${c.says}\n${r.out}'
	}
}

fn test_only_a_threadx_target_records_a_crash() {
	host := fn (s string) string {
		return s.replace('kind    = "threadx"', 'kind    = "host"')
	}
	r := crash_gen('host', host, crash_conn + crash_a_did)
	assert r.code != 0
	assert r.out.contains('recorded on a ThreadX [target]'), r.out
}
