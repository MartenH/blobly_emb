module main

import os
import tools.sysmodel

// A signal between FBs on two threads of one core (gen_xthread.v): one byte-IOC cell where it is a word,
// one per reader thread where it is wider, on the owner image and on a satellite. Runs the real
// generator on testdata/threadx_node (threads load_fast, load_mid, ctrl_slow); a refusal is a
// panic, which cannot be caught in-process. scripts/glue_link_check.sh links such a node.
// @verifies REQ-PLACE-014

const xthread_fixture = os.join_path(@DIR, 'testdata', 'threadx_node')

struct XthreadGen {
	code  int
	out   string
	glue  string
	cells string
	mk    string
	sat   string // the satellite's glue, its cells and its build fragment
	scell string
	smk   string
}

fn xthread_gen(name string, cfg string) XthreadGen {
	tmp := os.join_path(os.temp_dir(), 'xthread_${name}_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(os.join_path(tmp, 'n')) or { panic(err) }
	ecu := os.join_path(tmp, 'n', 'ecu.toml')
	os.write_file(ecu, cfg) or { panic(err) }
	dbc := os.join_path(tmp, 'bus.dbc')
	os.cp(os.join_path(xthread_fixture, 'bus.dbc'), dbc) or { panic(err) }
	r := os.exec([sysmodel.tool_binary('loom2v') or { panic(err) }, ecu, dbc,
		os.join_path(tmp, 'sig.v'), os.join_path(tmp, 'ports.v'), os.join_path(tmp, 'gen.v'),
		os.join_path(tmp, 'manifest.csv')])
	rd := fn [tmp] (f string) string {
		return os.read_file(os.join_path(tmp, f)) or { '' }
	}
	return XthreadGen{r.exit_code, r.output, rd('gen.v'), rd('ioc_cells.h'), rd('loom_build.mk'), rd('sat/gen/loom_gen.v'), rd('sat/gen/ioc_cells.h'), rd('sat/gen/loom_build.mk')}
}

fn xthread_node(extra string) string {
	return (os.read_file(os.join_path(xthread_fixture, 'ecu.toml')) or { panic(err) }) + extra
}

fn xsig(name string, fields string, more string) string {
	return '\n[[signal]]\nname   = "${name}"\nfields = ${fields}\n${more}'
}

fn xfb(name string, thr string, reads []string, writes []string) string {
	q := fn (l []string) string {
		return l.map('"${it}"').join(', ')
	}
	return '\n[[fb]]\nname   = "${name}"\nthread = "${thr}"\n\n[[fb.handler]]\nname      = "on_10ms"\nperiod_ms = 10\nreads     = [${q(reads)}]\nwrites    = [${q(writes)}]\n'
}

fn body_of(glue string, name string) string {
	start := glue.index('fn ${name}(') or { return '' }
	end := glue.index_after('\n}', start) or { glue.len }
	return glue[start..end]
}

const word_fields = '{ v = "u16", ok = "bool" }'
const wide_fields = '{ a = "f64", b = "u8" }'

fn test_a_one_word_signal_has_one_cell_for_every_reader_thread() {
	g := xthread_gen('word', xthread_node(xsig('Speed', word_fields, '') +
		xfb('W', 'load_fast', [], ['Speed']) + xfb('R1', 'load_mid', ['Speed'], []) +
		xfb('R2', 'ctrl_slow', ['Speed'], [])))
	assert g.code == 0, g.out
	assert body_of(g.glue, 'handler_app_w_on_10ms').contains('\tC.iocb_pub(0, &outp.speed)'), g.glue
	assert body_of(g.glue, 'handler_app_r1_on_10ms').contains('\tC.iocb_get(0, &inp.speed)')
	assert body_of(g.glue, 'handler_app_r2_on_10ms').contains('\tC.iocb_get(0, &inp.speed)')
	assert g.glue.contains('\tC.iocb_cfg(0, u16(sizeof(sig.Speed)))')
	// nobody on its writer's thread reads it, so it has no second copy there
	assert !g.glue.contains('cell_speed'), g.glue
	assert g.cells.contains('#define IOCB_N 1 ') && g.cells.contains('#define IOCB_MEM_BYTES 4 '), g.cells
	assert g.mk.contains(r'LOOM_FAULT_SRCS = $(REPO)/boards/common/iocb.c'), g.mk
}

fn test_a_wide_signal_has_a_cell_per_reader_thread_and_the_writers_own() {
	g := xthread_gen('wide', xthread_node(xsig('Pose', wide_fields, '') +
		xfb('W', 'load_fast', [], ['Pose']) + xfb('Same', 'load_fast', ['Pose'], []) +
		xfb('R1', 'load_mid', ['Pose'], []) + xfb('R1b', 'load_mid', ['Pose'], []) +
		xfb('R2', 'ctrl_slow', ['Pose'], [])))
	assert g.code == 0, g.out
	w := body_of(g.glue, 'handler_app_w_on_10ms')
	assert w.contains('\tst.cell_pose = outp.pose') && w.contains('\tC.iocb_pub(0, &outp.pose)')
		&& w.contains('\tC.iocb_pub(1, &outp.pose)'), w
	assert body_of(g.glue, 'handler_app_same_on_10ms').contains('\tinp.pose = st.cell_pose')
	a := body_of(g.glue, 'handler_app_r1_on_10ms').all_after('C.iocb_get(').all_before(',')
	b := body_of(g.glue, 'handler_app_r2_on_10ms').all_after('C.iocb_get(').all_before(',')
	// a triple buffer has one reader: two threads never share one, two FBs of a thread do
	assert a != b && [a, b].all(it in ['0', '1']), '${a} ${b}'
	assert body_of(g.glue, 'handler_app_r1b_on_10ms').contains('\tC.iocb_get(${a}, &inp.pose)')
	assert g.cells.contains('#define IOCB_N 2 ') && g.cells.contains('#define IOCB_MEM_BYTES ${2 * (4 +
		3 * 16)} '), g.cells
}

// the two threads named as the signal's endpoints, rather than their partition
fn test_endpoints_that_name_the_two_threads() {
	g := xthread_gen('ends', xthread_node(xsig('Speed', word_fields, 'from = "load_fast"\nto = "load_mid"\n') +
		xfb('W', 'load_fast', [], ['Speed']) + xfb('R1', 'load_mid', ['Speed'], [])))
	assert g.code == 0, g.out
	assert body_of(g.glue, 'handler_app_r1_on_10ms').contains('\tC.iocb_get(0, &inp.speed)'), g.glue
	assert !g.glue.contains('speed_ch'), g.glue
}

// a value kept across a reset is in the readers' cell before any thread runs: a reader above its
// writer's priority would otherwise see the default first
fn test_a_restored_value_is_in_the_cell_before_any_thread_runs() {
	g := xthread_gen('kept', xthread_node(xsig('Kept', '{ v = "u32", n = "u32" }', 'retain = true\n') +
		xfb('W', 'ctrl_slow', [], ['Kept']) + xfb('R1', 'load_fast', ['Kept'], [])))
	assert g.code == 0, g.out
	boot := body_of(g.glue, 'boot')
	cfg := boot.index('C.iocb_cfg(0, ') or { -1 }
	st := boot.index('mut st := &g_st_ctrl_slow') or { -1 }
	load := boot.index('C.keep_load(0, ') or { -1 }
	pubd := boot.index('C.iocb_pub(0, &st.cell_kept)') or { -1 }
	run := boot.index('C._tx_initialize_kernel_enter()') or { -1 }
	assert cfg >= 0 && cfg < st && st < load && load < pubd && pubd < run, boot
	// the writer's thread restores its own cell, which holds what is saved
	assert body_of(g.glue, 'run_ctrl_slow').contains('C.keep_load(0, ')
	assert body_of(g.glue, 'handler_app_w_on_10ms').contains('st.cell_kept = outp.kept')
}

fn test_two_writer_threads_and_no_writer_are_refused() {
	g := xthread_gen('two', xthread_node(xsig('Speed', word_fields, 'from = "app"\nto = "app"\n') +
		xfb('W', 'load_fast', [], ['Speed']) + xfb('W2', 'load_mid', [], ['Speed']) +
		xfb('R1', 'ctrl_slow', ['Speed'], [])))
	assert g.code != 0 && g.out.contains('"Speed" is written on threads load_fast, load_mid'), g.out
	n := xthread_gen('none', xthread_node(xsig('Speed', word_fields, 'from = "app"\nto = "app"\n') +
		xfb('R1', 'ctrl_slow', ['Speed'], [])))
	assert n.code != 0 && n.out.contains('"Speed" is read in partition "app" but no FB there writes it'), n.out
}

// off the ThreadX target there is one loop a partition: the FBs of several threads were left out of it
// without a word
fn test_several_threads_need_threadx() {
	cfg := xthread_node('').all_before('[trace]')
	g := xthread_gen('host', cfg)
	assert g.code != 0 && g.out.contains('has 3 threads') && g.out.contains('kind = "threadx"'), g.out
}

const satellite = '
[[partition]]
name  = "m4"
core  = 1
image = "../sat"

[[partition.thread]]
name     = "m4_fast"
priority = 11

[[partition.thread]]
name     = "m4_slow"
priority = 12
'

fn test_a_satellites_threads_have_cells_of_their_own() {
	g := xthread_gen('sat', xthread_node(satellite + xsig('Pose', wide_fields, '') + xsig('Up', '{ v = "u32" }', '') +
		xsig('Speed', word_fields, '') + xfb('W', 'm4_fast', [], ['Pose', 'Up']) +
		xfb('R1', 'm4_slow', ['Pose', 'Up'], []) + xfb('OwnR', 'load_mid', ['Up', 'Speed'], []) +
		xfb('OwnW', 'load_fast', [], ['Speed'])))
	assert g.code == 0, g.out
	w := body_of(g.sat, 'handler_m4_w_on_10ms')
	r := body_of(g.sat, 'handler_m4_r1_on_10ms')
	assert w.contains('C.iocb_pub(0, &outp.pose)') && r.contains('C.iocb_get(0, &inp.pose)'), g.sat
	// read here and on the owner: a cell for the thread and the channel between the cores
	assert w.contains('C.iocb_pub(1, &outp.up)') && r.contains('C.iocb_get(1, &inp.up)'), w
	assert w.contains('C.xcore_pub'), w
	boot := body_of(g.sat, 'boot')
	assert boot.contains('C.iocb_cfg(0, u16(sizeof(sig.Pose)))') && boot.contains('C.iocb_cfg(1, ')
	assert g.scell.contains('#define IOCB_N 2 '), g.scell
	assert g.smk.contains(r'$(REPO)/boards/common/iocb.c'), g.smk
	// the owner's pool is its own
	assert g.cells.contains('#define IOCB_N 1 '), g.cells
	assert body_of(g.glue, 'handler_app_own_r_on_10ms').contains('C.iocb_get(0, &inp.speed)'), g.glue
}

// a satellite's Makefile finds its own gen/ioc_cells.h before its owner's
fn test_a_satellite_reads_its_own_pool_size() {
	for d in ['s32k358_cm7_2_app', 'linux_two_core_sat', 'system_full/nodes/h755_node_m4'] {
		mk := os.read_file(os.join_path(@DIR, '../../examples', d, 'Makefile')) or { panic(err) }
		own := mk.index('-Igen ') or { -1 }
		owner := mk.index('/gen \$(BOARD_INCS)') or { -1 }
		assert own >= 0 && own < owner, d
	}
}
