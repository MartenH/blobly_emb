module main

import os
import ecu
import tools.sysmodel

// @verifies REQ-ECU-006, REQ-ECU-007, REQ-ECU-009, REQ-ECU-016, REQ-ECU-017
// The lifecycle across cores as generated (gen_life.v): loom2v run on a scratch copy of
// testdata/two_core (an owner with a generated CM4 image). The owner publishes the startup
// command under its boot nonce before it releases the satellite, starts its time once its kernel
// runs, and steps the ECU manager on its comm thread; the satellite binds its participant to the
// identity of its release and serves the command from its first thread's loop. The
// configured transition time, and the core numbering the acknowledgement cells need, are checked.
// A one-core ThreadX node with NM (testdata/life_nm.toml) runs the same manager on its one core,
// with no cell; an image with neither NM nor a generated satellite runs none.

const life_owner_ex = os.join_path(@DIR, 'testdata', 'two_core')

struct LifeRun {
	code   int
	output string
	owner  string // the owner's gen/loom_gen.v
	sat    string // the satellite image's gen/loom_gen.v
	build  string // the satellite image's gen/loom_build.mk
}

fn life_gen(name string, edit fn (string) string) LifeRun {
	src := os.read_file(os.join_path(life_owner_ex, 'ecu.toml')) or { panic(err) }
	return life_gen_cfg(name, edit(src), 'two_core_m4')
}

// life_gen_cfg runs loom2v on a whole ecu.toml (beside testdata/two_core's DBC); its satellite
// image is emitted into the sibling directory `sat_dir`
fn life_gen_cfg(name string, cfg string, sat_dir string) LifeRun {
	tmp := os.join_path(os.vtmp_dir(), 'life_gen_${name}_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	ex := os.join_path(tmp, 'two_core')
	os.mkdir_all(ex) or { panic(err) }
	ecu_path := os.join_path(ex, 'ecu.toml')
	os.write_file(ecu_path, cfg) or { panic(err) }
	os.cp(os.join_path(life_owner_ex, 'bus.dbc'), os.join_path(ex, 'bus.dbc')) or { panic(err) }
	glue := os.join_path(tmp, 'gen.v')
	bin := sysmodel.tool_binary('loom2v') or { panic(err) }
	r := os.exec([bin, ecu_path, os.join_path(ex, 'bus.dbc'), os.join_path(tmp, 'sig.v'),
		os.join_path(tmp, 'ports.v'), glue, os.join_path(tmp, 'manifest.csv')])
	sat := os.join_path(tmp, sat_dir, 'gen')
	out := LifeRun{
		code:   r.exit_code
		output: r.output
		owner:  os.read_file(glue) or { '' }
		sat:    os.read_file(os.join_path(sat, 'loom_gen.v')) or { '' }
		build:  os.read_file(os.join_path(sat, 'loom_build.mk')) or { '' }
	}
	os.rmdir_all(tmp) or {}
	return out
}

fn life_at(s string, needle string) int {
	return s.index(needle) or { panic('not generated: ${needle}') }
}

// the body of `fn <name>(` up to the next top-level closing brace
fn fn_body(s string, name string) string {
	start := life_at(s, 'fn ${name}(')
	end := s.index_after('\n}\n', start) or { s.len }
	return s[start..end]
}

fn test_the_owner_commands_and_the_satellite_acknowledges() {
	r := life_gen('shape', fn (s string) string {
		return s
	})
	assert r.code == 0, r.output
	o := r.owner
	assert o.contains('\nimport ecu\n')
	assert o.contains("@[export: 'g_life']\n__global g_life ecu.Coordinator"), 'the manager is read by name on the bench'
	// boot: the window committed, the manager under this boot's nonce, startup published, then the release
	commit := life_at(o, '\tC.xcore_owner_commit()')
	mk := life_at(o, '\tg_life = ecu.new_coordinator(2, u64(1000000), C.xcore_owner_nonce(), 0)')
	publish := life_at(o, '\tlife_publish() // startup, before the release')
	release := life_at(o, '\tC.xcore_clocks_ready()')
	assert commit < mk && mk < publish && publish < release
	// the comm thread starts the time once its init is done and steps at once, then every pass,
	// waking every tick while a transition waits
	comm := fn_body(o, 'comm_thread_entry')
	start := life_at(comm, '\tg_life.start(C.board_now_us())')
	first := life_at(comm, '\tlife_step(C.board_now_us())\n\tfor {')
	assert life_at(comm, 'g_nm.init(') < start && start < first, 'started after the init, stepped at once'
	loop := comm[life_at(comm, '\tfor {')..]
	assert loop.contains('\t\tlife_step(C.board_now_us())')
	assert loop.contains('g_life.waiting() { u32(1) } else { u32(10) }'), 'a live transition polls every tick'
	step := fn_body(o, 'life_step')
	assert step.contains('if life_core_up() && g_life_self.take(g_life.cmd) {\n\t\tg_life.ack(g_life_self.ack(), now)'), "this core's own acknowledgement, once its threads are up"
	assert step.contains('if C.xcore_life_ack_read(1, &g_life_ack[1][0]) == 1 {\n\t\tif a := ecu.ack_of(1, [g_life_ack[1][1], g_life_ack[1][2], g_life_ack[1][3]]!) {\n\t\t\tg_life.ack(a, now)'), "core 1's acknowledgement, into the manager"
	assert step.contains('g_life.step(ecu.Demand{ init_done: true, app_busy: true }, now)\n\tif g_life.cmd.seq != seq {\n\t\tlife_publish()'), 'a new command is published'
	assert fn_body(o, 'life_publish').contains('C.xcore_life_pub(&l[0])')
	// this core's startup waits for every FB thread's init: one flag each, set before its loop
	up := fn_body(o, 'life_core_up')
	for thr in ['load_fast', 'load_mid', 'ctrl_slow'] {
		assert up.contains('g_life_up_${thr}'), thr
		body := fn_body(o, 'run_${thr}')
		assert life_at(body, 'g_life_up_${thr} = true') < life_at(body, '\tfor {'), thr
	}
	// the satellite: bound to its release right after it, serving from its first thread only
	s := r.sat
	assert o.count('ecu.new_coordinator(') == 1 && !s.contains('new_coordinator(') && !s.contains('ecu.Coordinator'), 'one manager for the ECU'
	assert s.contains('\nimport ecu\n')
	boot := fn_body(s, 'boot')
	assert life_at(boot, 'C.xcore_wait_clocks()') < life_at(boot, 'boot: C.xcore_sat_boot()')
	assert life_at(boot, 'C.xcore_life_ack_init(1)') < life_at(boot, 'C._tx_initialize_kernel_enter()')
	assert boot.contains('core: 1\n')
	assert fn_body(s, 'run_m4_app').contains('\t\tlife_serve()')
	assert !fn_body(s, 'run_m4_stress').contains('life_serve()'), 'one participant per core'
	serve := fn_body(s, 'life_serve')
	assert serve.contains('if !life_core_up() || C.xcore_life_cmd_read(&g_life_cmd[0]) == 0 {'), 'served once its threads are up'
	assert fn_body(s, 'life_core_up').contains('g_life_up_m4_app && g_life_up_m4_stress')
	for thr in ['m4_app', 'm4_stress'] {
		body := fn_body(s, 'run_${thr}')
		assert life_at(body, 'g_life_up_${thr} = true') < life_at(body, '\tfor {'), thr
	}
	assert serve.contains('if g_life_part.take(c) {')
	assert serve.contains('C.xcore_life_ack_pub(g_life_part.core, &l[0])')
	assert r.build.contains(r' $(BOARD_XCORE_SAT) ')
}

fn test_the_transition_time_is_configured() {
	r := life_gen('limit', fn (s string) string {
		return s + '\n[lifecycle]\ntransition_ms = 250\n'
	})
	assert r.code == 0, r.output
	assert r.owner.contains('ecu.new_coordinator(2, u64(250000), C.xcore_owner_nonce(), 0)')
}

fn test_a_satellite_off_its_core_number_is_refused() {
	r := life_gen('gap', fn (s string) string {
		return must(s.replace('name  = "m4"\ncore  = 1\n', 'name  = "m4"\ncore  = 2\n'), s)
	})
	assert r.code != 0
	assert r.output.contains('generated satellites must sit on cores 1..1 (they are on [2])'), r.output
}

fn must(edited string, orig string) string {
	assert edited != orig, 'edit anchor missing'
	return edited
}

fn test_the_core_bound_is_the_coordinators() {
	assert life_max_cores == ecu.max_cores
}

// the value of `#define <name> <v>u` or `#define <name> (<other name> + <v>u)` in a board's xcore.h or the
// map it includes
fn xcore_define(h string, name string) u32 {
	for line in h.split_into_lines() {
		f := line.fields()
		if f.len < 3 || f[0] != '#define' || f[1] != name {
			continue
		}
		if f[2].starts_with('(') && f.len >= 5 && f[3] == '+' {
			off := f[4].all_before(')').trim_right('u')
			return xcore_define(h, f[2][1..]) + u32(off.parse_uint(0, 32) or { panic('${name}: ${f[4]}') })
		}
		return u32(f[2].trim_right('u').parse_uint(0, 32) or { panic('${name}: ${f[2]}') })
	}
	panic('xcore.h defines no ${name}')
}

// the pair pool and the room for pools the generator lays signals and pools out against are the map's,
// which is every two-core board's (test_the_layout_map_is_the_boards)
fn test_the_pair_pool_and_the_bulk_window_match_the_boards() {
	h := os.read_file(os.join_path(@VMODROOT, 'boards', 'common', 'xcore_map.h')) or { panic(err) }
	assert xcore_define(h, 'XCORE_IOC_N') == u32(xcore_pair_slots)
	assert xcore_define(h, 'XCORE_BULK_MAX') == u32(xcore_bulk_max)
	// from where the pools start to the end of each half
	map_h := '#define XCORE_BASE 0u\n' + h
	for name, half in {
		'XCORE_BULK_OWN_ADDR': u32(0)
		'XCORE_BULK_SAT_ADDR': xcore_define(map_h, 'XCORE_SAT_BASE')
	} {
		assert xcore_define(map_h, name) + u32(xcore_bulk_max) == half + xcore_define(h, 'XCORE_HALF'), name
	}
}

// every two-core board's xcore.h with the shared map it includes, by board name
fn xcore_headers() map[string]string {
	mut out := map[string]string{}
	boards := os.join_path(@VMODROOT, 'boards')
	shared := os.read_file(os.join_path(boards, 'common', 'xcore_map.h')) or { panic(err) }
	for b in os.ls(boards) or { panic(err) } {
		own := os.read_file(os.join_path(boards, b, 'xcore.h')) or { continue }
		assert own.contains('#include "xcore_map.h"'), '${b}: another map than the shared one'
		out[b] = own + shared
	}
	assert out.len >= 2, 'found ${out.keys()}: the H755 and the S32K358 each have an xcore.h'
	return out
}

// the generator's copy of the fixed cells, which the layout id carries, is every board's: the
// lifecycle acknowledgements at their offset from the start of the window (the heartbeat's cell)
fn test_the_layout_map_is_the_boards() {
	for b, h in xcore_headers() {
		ack_off := xcore_define(h, 'XCORE_LIFE_ACK_ADDR') - xcore_define(h, 'XCORE_HB_ADDR')
		want := 'cmd${xcore_define(h, 'XCORE_LIFE_CMD_WORDS')}@ow+0x${xcore_define(h, 'XCORE_OW_LIFE_OFF').hex()}' +
			',ack${xcore_define(h, 'XCORE_LIFE_ACK_WORDS')}@+0x${ack_off.hex().to_upper()}/0x${xcore_define(h,
			'XCORE_LIFE_ACK_STRIDE').hex()}' + ',ch@ow+0x${xcore_define(h, 'XCORE_OW_CH_OFF').hex().to_upper()}'
		assert life_map == want, b
		assert xcore_define(h, 'XCORE_OW_BASE') - xcore_define(h, 'XCORE_HB_ADDR') == 0x1000, '${b}: the owner-written window'
		assert xcore_define(h, 'XCORE_LIFE_CMD_WORDS') == u32(ecu.command_lanes), b
		assert xcore_define(h, 'XCORE_LIFE_ACK_WORDS') == u32(ecu.ack_lanes), b
	}
}

fn test_the_transition_time_is_bounded() {
	r := life_gen('limit0', fn (s string) string {
		return s + '\n[lifecycle]\ntransition_ms = 5\n'
	})
	assert r.code != 0
	assert r.output.contains('[lifecycle] transition_ms'), r.output
}

// an owner with no comm thread (no bus bridge: its telemetry served inline by its FB thread) steps
// the manager on that FB thread, as main generated it before the lifecycle
fn test_an_owner_without_a_comm_thread_steps_on_its_fb_thread() {
	cfg := os.read_file(os.join_path(@VMODROOT, 'tools', 'loom2v', 'testdata', 'life_nocomm.toml')) or {
		panic(err)
	}
	r := life_gen_cfg('nocomm', cfg, 'm4_app')
	assert r.code == 0, r.output
	assert !r.owner.contains('fn comm_thread_entry')
	run := fn_body(r.owner, 'run')
	up := life_at(run, '\tg_life_up_app = true')
	start := life_at(run, '\tg_life.start(C.board_now_us())')
	loop := life_at(run, '\tfor {')
	assert up < start && start < loop
	assert run[loop..].contains('\t\tlife_step(C.board_now_us())')
	assert r.sat.contains('fn life_serve()')
}

fn life_nm_cfg() string {
	return os.read_file(os.join_path(@VMODROOT, 'tools', 'loom2v', 'testdata', 'life_nm.toml')) or {
		panic(err)
	}
}

// a one-core ThreadX node with NM can sleep: it runs the ECU manager on its one core, through the
// same Coordinator and Participant as across cores (REQ-ECU-007), with none of the board's cells
fn test_a_one_core_nm_node_runs_the_manager_on_its_core() {
	r := life_gen_cfg('nm', life_nm_cfg(), 'none')
	assert r.code == 0, r.output
	o := r.owner
	assert o.contains('\nimport ecu\n')
	assert o.contains("@[export: 'g_life']\n__global g_life ecu.Coordinator"), 'the manager is read by name on the bench'
	assert o.count('ecu.new_coordinator(') == 1
	assert !o.contains('xcore_'), 'one core: no cross-core seam'
	assert !o.contains('g_life_ack') && !o.contains('life_publish'), 'nothing to publish to another core'
	boot := fn_body(o, 'boot')
	mk := life_at(boot, '\tg_life = ecu.new_coordinator(1, u64(1000000), u32(1), 0)')
	assert mk < life_at(boot, '\tg_life_self = ecu.Participant{\n\t\tcore: 0\n\t\tboot: g_life.cmd.ident.boot\n\t}')
	assert mk < life_at(boot, '\tC._tx_initialize_kernel_enter()')
	comm := fn_body(o, 'comm_thread_entry')
	start := life_at(comm, '\tg_life.start(C.board_now_us())')
	assert life_at(comm, 'g_nm.init(') < start && start < life_at(comm, '\tlife_step(C.board_now_us())\n\tfor {')
	loop := comm[life_at(comm, '\tfor {')..]
	assert loop.contains('\t\tlife_step(C.board_now_us()) // the ECU manager (gen_life.v)')
	assert loop.contains('g_life.waiting() { u32(1) } else { u32(10) }'), 'a live transition polls every tick'
	step := fn_body(o, 'life_step')
	assert step == 'fn life_step(now u64) {\n\tif life_core_up() && g_life_self.take(g_life.cmd) {\n\t\tg_life.ack(g_life_self.ack(), now)\n\t}\n\tg_life.step(ecu.Demand{ init_done: true, app_busy: true }, now)', step
	assert fn_body(o, 'life_core_up').contains('return g_life_up_ctrl && g_life_up_slow')
	for thr in ['ctrl', 'slow'] {
		body := fn_body(o, 'run_${thr}')
		assert life_at(body, 'g_life_up_${thr} = true') < life_at(body, '\tfor {'), thr
	}
}

// an image that cannot sleep — no NM, no generated satellite — runs no manager
fn test_an_image_that_cannot_sleep_runs_no_manager() {
	cfg := life_nm_cfg()
	nm := cfg.index('\n[nm]\n') or { panic('no [nm]') }
	part := cfg.index('\n[[partition]]\n') or { panic('no partition') }
	r := life_gen_cfg('nonm', cfg[..nm] + cfg[part..], 'none')
	assert r.code == 0, r.output
	assert !r.owner.contains('import ecu')
	assert !r.owner.contains('g_life')
}
