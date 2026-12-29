module main

import comm.nm
import os
import tools.sysmodel

// [display] (gen_display.v): the display thread the generator creates, where it sits among the
// image's threads, what gen/loom_build.mk links for it, and what it refuses. Runs the real
// generator on testdata/threadx_node, whose [trace] is cut ([display] refuses it); a refusal is a
// panic, which cannot be caught in-process.

const display_fixture = os.join_path(@DIR, 'testdata', 'threadx_node')

fn display_loom2v() string {
	return sysmodel.tool_binary('loom2v') or { panic(err) }
}

// without_trace: the fixture's config with its [trace] table cut (it runs to the next table)
fn without_trace(src string) string {
	return without_table(src, 'trace')
}

// without_table: `src` with its [name] table cut (it runs to the next table)
fn without_table(src string, name string) string {
	start := src.index('\n[${name}]\n') or { panic('fixture has no [${name}]') }
	end := src.index_after('\n[', start + 1) or { src.len }
	return src[..start] + src[end..]
}

// gen_display runs loom2v on the fixture (its [trace] cut unless keep_trace) with `extra`
// appended; returns the exit code, the output, the glue and gen/loom_build.mk.
fn gen_display(name string, keep_trace bool, extra string) (int, string, string, string) {
	src := os.read_file(os.join_path(display_fixture, 'ecu.toml')) or { panic(err) }
	code, out, glue, mk, _ := gen_display_from(name, (if keep_trace { src } else { without_trace(src) }) + extra)
	return code, out, glue, mk
}

// gen_display_from runs loom2v on `cfg`; returns the same and gen/display_gen.h.
fn gen_display_from(name string, cfg string) (int, string, string, string, string) {
	tmp := os.join_path(os.temp_dir(), 'display_target_${name}_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(tmp) or { panic(err) }
	ecu := os.join_path(tmp, 'ecu.toml')
	os.write_file(ecu, cfg) or { panic(err) }
	dbc := os.join_path(tmp, 'bus.dbc')
	os.cp(os.join_path(display_fixture, 'bus.dbc'), dbc) or { panic(err) }
	glue := os.join_path(tmp, 'gen.v')
	r := os.exec([display_loom2v(), ecu, dbc, os.join_path(tmp, 'sig.v'), os.join_path(tmp, 'ports.v'),
		glue, os.join_path(tmp, 'manifest.csv')])
	return r.exit_code, r.output, os.read_file(glue) or { '' }, os.read_file(os.join_path(tmp,
		'loom_build.mk')) or { '' }, os.read_file(os.join_path(tmp, 'display_gen.h')) or { '' }
}

// display_cfg: the fixture without its [trace], a display, and `reads`
fn display_cfg(reads string) string {
	src := os.read_file(os.join_path(display_fixture, 'ecu.toml')) or { panic(err) }
	return without_trace(src) + display_section + 'reads = ${reads}\n'
}

// created_prios: the priority of every thread tx_application_define creates through
// _tx_thread_create (the second line of each call carries `u32(prio), u32(prio)`)
fn created_prios(glue string) []int {
	mut out := []int{}
	lines := glue.split_into_lines()
	for i, l in lines {
		if !l.trim_space().starts_with('C._tx_thread_create(') || i + 1 >= lines.len {
			continue
		}
		parts := lines[i + 1].split('u32(')
		// &stack, u32(len), u32(prio), u32(prio), u32(0), u32(1)
		assert parts.len >= 4, lines[i + 1]
		out << parts[2].all_before(')').int()
	}
	return out
}

const display_section = '
[display]
ui = "screen.c"
'

fn test_the_display_thread_runs_below_every_other_thread() {
	code, out, glue, _ := gen_display('below', false, display_section)
	assert code == 0, out
	assert glue.contains('fn C.display_thread_create(u32)')
	call := glue.split_into_lines().filter(it.contains('C.display_thread_create(u32('))
	assert call.len == 1, call.str()
	prio := call[0].all_after('C.display_thread_create(u32(').all_before(')').int()
	others := created_prios(glue)
	assert others.len > 0
	for p in others {
		assert prio > p, 'display at ${prio} is not below a thread at ${p}'
	}
	assert prio <= 31
}

// a DoIP node (h735_node's shape): its NetX and doip threads are created in C (doip_net_create's two
// priorities), below the application threads — the display thread must still be below them
// [nvm]: a ThreadX node that performs 0x27 keeps its failed-key state in the journal, so a gated
// config declares it (REQ-DIAG-066); with no journal writer it generates nothing
const tt_nvm = '
[nvm]
min_write_ms   = 1000
sector_records = 4096
'

const display_doip = tt_nvm + '
[uds.services]
"0x10" = {}
"0x11" = { sessions = ["extended"], security = 1 }
"0x22" = {}
"0x27" = {}
"0x3E" = {}

[isotp]
bus           = "can0"
rx_id         = 0x7B0
tx_id         = 0x7B8
functional_id = 0x7DF

[[did]]
id    = 0xF190
ascii = "BLOBLYH735THREADX"

[doip]
address         = "192.168.0.50"
logical_address = 0x07B0
'

fn test_the_display_thread_runs_below_the_doip_threads() {
	code, out, glue, _ := gen_display('doip', false, display_doip + display_section)
	assert code == 0, out
	net := glue.split_into_lines().filter(it.trim_space().starts_with('C.doip_net_create('))
	assert net.len == 1, net.str()
	// C.doip_net_create(c'192.168.0.50', u32(np), u32(np + 1))
	parts := net[0].split('u32(')
	assert parts.len == 3, net[0]
	call := glue.split_into_lines().filter(it.contains('C.display_thread_create(u32('))
	assert call.len == 1, call.str()
	prio := call[0].all_after('C.display_thread_create(u32(').all_before(')').int()
	for p in [parts[1].all_before(')').int(), parts[2].all_before(')').int()] {
		assert prio > p, 'display at ${prio} is not below a DoIP thread at ${p}'
	}
	for p in created_prios(glue) {
		assert prio > p, 'display at ${prio} is not below a thread at ${p}'
	}
}

fn test_the_build_links_the_boards_display_and_the_nodes_screen() {
	code, out, _, mk := gen_display('mk', false, display_section)
	assert code == 0, out
	assert mk.contains('include \$(REPO)/boards/\$(BOARD)/display.mk'), mk
	// a board without a display stops the build by name, before the include fails obscurely
	assert mk.contains('\$(error [display]: board \$(BOARD) has no display'), mk
	assert mk.contains('LOOM_DISPLAY_SRCS = \$(DISPLAY_SRCS) screen.c \$(LVGL_A)'), mk
	assert mk.contains('LOOM_DISPLAY_DEFS = \$(DISPLAY_CFLAGS)'), mk
}

fn test_a_node_without_a_display_links_none() {
	code, out, glue, mk := gen_display('none', false, '')
	assert code == 0, out
	assert !glue.contains('display_thread_create')
	// generated exactly as before: nothing of the display reaches an image without one
	assert !mk.contains('DISPLAY'), mk
	assert !mk.contains('display.mk'), mk
}

fn test_a_display_with_trace_is_refused() {
	code, out, _, _ := gen_display('trace', true, display_section)
	assert code != 0 && out.contains('[display] with [trace]'), out
}

fn test_a_display_without_its_screen_is_refused() {
	code, out, _, _ := gen_display('noui', false, '\n[display]\n')
	assert code != 0 && out.contains('[display] needs `ui`'), out
	code2, out2, _, _ := gen_display('badui', false, '\n[display]\nui = "screen.v"\n')
	assert code2 != 0 && out2.contains('a C file name'), out2
}

fn test_an_unknown_display_key_is_refused() {
	code, out, _, _ := gen_display('key', false, '\n[display]\nui = "screen.c"\nfps = 30\n')
	assert code != 0 && out.contains('[display] unknown key "fps"'), out
}

// [display] reads: the screen's own cell of a signal — the FB that writes the signal publishes
// there too, and gen/display_gen.h tells the screen the cell's index
fn test_a_signal_the_screen_reads_gets_a_cell_of_its_own() {
	code, out, glue, mk, h := gen_display_from('reads', display_cfg('["Workload"]'))
	assert code == 0, out
	pubs := glue.split_into_lines().filter(it.contains('// [display] reads'))
	assert pubs.len == 1, pubs.str()
	cell := pubs[0].all_after('C.ioc_pub(').all_before(',')
	assert pubs[0].contains('outp.workload.'), pubs[0]
	assert h.contains('\n#define DISPLAY_SIG_WORKLOAD ${cell}\n'), h
	// the index is the screen's alone: a cell that moves does not change the image's CFLAGS
	assert mk.contains('LOOM_DISPLAY_DEFS = \$(DISPLAY_CFLAGS)\n'), mk
	// a cell of its own: no other publish or read in the image uses it
	others := glue.split_into_lines().filter(!it.contains('// [display] reads')
		&& (it.contains('C.ioc_pub(${cell},') || it.contains('C.ioc_get(${cell},')
		|| it.contains('C.ioc_get_ever(${cell},')))
	assert others.len == 0, others.str()
}

fn test_a_signal_the_screen_cannot_read_is_refused() {
	code, out, _, _, _ := gen_display_from('nosig', display_cfg('["Nothing"]'))
	assert code != 0 && out.contains('[display] reads "Nothing": no such signal'), out
	// a received signal: no FB of this image writes it
	code2, out2, _, _, _ := gen_display_from('rx', display_cfg('["Command"]'))
	assert code2 != 0 && out2.contains('[display] reads "Command": the screen reads a signal that FBs'), out2
	// two fields: a cell of the screen's carries one
	two := display_cfg('["LoadCmd"]').replace('fields = { iters = "u32" }', 'fields = { iters = "u32", extra = "u16" }')
	code3, out3, _, _, _ := gen_display_from('two', two)
	assert code3 != 0 && out3.contains('[display] reads "LoadCmd": the screen reads a signal of one field'), out3
}

// [display] nm: the node's NM instance through two cells of the screen's own, which the comm thread
// writes and nothing else reads or writes, named in gen/display_gen.h with comm/nm's states
fn test_the_screen_gets_the_nm_instance_through_cells_of_its_own() {
	code, out, glue, _, h := gen_display_from('nm', display_cfg('[]') + 'nm = true\n')
	assert code == 0, out
	pubs := glue.split_into_lines().filter(it.contains('// [display] nm:') && it.contains('C.ioc_pub('))
	assert pubs.len == 2, pubs.str()
	req := pubs[0].all_after('C.ioc_pub(').all_before(',')
	st := pubs[1].all_after('C.ioc_pub(').all_before(',')
	assert pubs[1].contains('u32(g_nm.state()) | (if dn0_asleep { (dn0_n - dn0_base) << 8 } else { u32(0) }), dn0_id)'), pubs[1]
	assert glue.contains('mut dn0_base := u32(0)') && glue.contains('mut dn0_slept := false')
	assert h.contains('\n#define DISPLAY_NM_N 1\n'), h
	assert h.contains('\n#define DISPLAY_NM_REQ_CELLS { ${req} }\n'), h
	assert h.contains('\n#define DISPLAY_NM_STATE_CELLS { ${st} }\n'), h
	for cell in [req, st] {
		others := glue.split_into_lines().filter(!it.contains('// [display] nm:')
			&& (it.contains('C.ioc_pub(${cell},') || it.contains('C.ioc_get(${cell},')
			|| it.contains('C.ioc_get_ever(${cell},')))
		assert others.len == 0, others.str()
	}
	states := [nm.State.bus_sleep, .repeat_message, .normal_operation, .ready_sleep, .prepare_bus_sleep]
	assert display_nm_states.len == states.len
	for s in states {
		assert display_nm_states[int(s)] == s.str()
		assert h.contains('\n#define DISPLAY_NM_${s.str().to_upper()} ${int(s)}\n'), h
	}
	// without the key, nothing of it
	code2, out2, glue2, _, h2 := gen_display_from('nonm', display_cfg('[]'))
	assert code2 == 0, out2
	assert !glue2.contains('[display] nm') && !h2.contains('DISPLAY_NM'), h2
}

fn test_display_nm_without_nm_is_refused() {
	code, out, _, _, _ := gen_display_from('nonmtable', without_table(display_cfg('[]'), 'nm') + 'nm = true\n')
	assert code != 0 && out.contains('[display] nm = true needs [nm]'), out
}

// display_writes_cfg: the fixture with a display that writes `writes`, a node-internal signal Btn
// of one u32 field, and LoadMid reading `reads`
fn display_writes_cfg(writes string, reads string) string {
	cfg := display_cfg('[]').replace('  name      = "on_20ms"\n  period_ms = 20\n', '  name      = "on_20ms"\n  period_ms = 20\n  reads     = ${reads}\n')
	return cfg + 'writes = ${writes}\n\n[[signal]]\nname   = "Btn"\nfields = { press = "u32" }\nfrom   = "app"\nto     = "app"\n'
}

// [display] writes: a cell the screen publishes and the FB that reads the signal reads, named in
// gen/display_gen.h, which nothing else in the image publishes or reads
fn test_a_signal_the_screen_writes_reaches_its_fb_through_a_cell_of_its_own() {
	code, out, glue, _, h := gen_display_from('writes', display_writes_cfg('["Btn"]', '["Btn"]'))
	assert code == 0, out
	reads := glue.split_into_lines().filter(it.contains('// [display] writes'))
	assert reads.len == 1, reads.str()
	cell := reads[0].all_after('C.ioc_get(').all_before(',')
	assert glue.contains('inp.btn.press = btn_a'), glue
	assert h.contains('\n#define DISPLAY_OUT_BTN ${cell} '), h
	others := glue.split_into_lines().filter(!it.contains('// [display] writes')
		&& (it.contains('C.ioc_pub(${cell},') || it.contains('C.ioc_get(${cell},')
		|| it.contains('C.ioc_get_ever(${cell},')))
	assert others.len == 0, others.str()
}

fn test_a_signal_the_screen_cannot_write_is_refused() {
	code, out, _, _, _ := gen_display_from('unread', display_writes_cfg('["Btn"]', '[]'))
	assert code != 0 && out.contains('[display] writes "Btn" is read by no FB'), out
	code2, out2, _, _, _ := gen_display_from('fbwrites', display_writes_cfg('["LoadCmd"]', '[]'))
	assert code2 != 0 && out2.contains('[display] writes "LoadCmd" is written by FB "Governor" — the screen writes it'), out2
	code3, out3, _, _, _ := gen_display_from('twice', display_writes_cfg('["Btn", "Btn"]', '["Btn"]'))
	assert code3 != 0 && out3.contains('[display] writes "Btn" twice'), out3
	two := display_writes_cfg('["Btn"]', '["Btn"]').replace('fields = { press = "u32" }', 'fields = { press = "u16" }')
	code4, out4, _, _, _ := gen_display_from('u16', two)
	assert code4 != 0 && out4.contains('[display] writes "Btn" must be a node-internal signal of one u32 field'), out4
}
