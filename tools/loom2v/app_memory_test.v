module main

import os
import tools.sysmodel

// Application memory (gen_app.v, docs/memory-protection.md "Application memory"): what the generated code
// hands an FB, and where a target's linker script puts it.

const am_root = os.dir(os.dir(@DIR))
const am_node = os.join_path(@DIR, 'testdata', 'threadx_node')

// app_side: what the application's side of a generated glue names beside its own application memory, one
// line each, and every handler that is not called through the gate exactly once
fn app_side(glue string) []string {
	mut wrong := []string{}
	mut own := '' // the application memory of the app_ function we are in
	mut gated := map[string]int{}
	for l in glue.split_into_lines() {
		if l.starts_with('fn app_') && l.ends_with('() {') {
			gated[l.all_after('fn ').all_before('(')] += 0
			own = '?'
			continue
		}
		if l.starts_with('}') {
			own = ''
			continue
		}
		if own == '' {
			if l.contains('(p.inp, ') || l.contains('(inp, ') {
				wrong << 'called past the gate: ${l.trim_space()}'
			}
			for gate in ['loom.app_call(', 'loom.app_call_trusted('] {
				if l.contains(gate) {
					gated[l.all_after(gate).all_before(')')]++
				}
			}
			continue
		}
		if own == '?' {
			if l.contains('&g_appmem_') {
				own = l.all_after('&').all_before('.')
			}
		}
		for w in l.split_any(' \t(),&.{}') {
			if w == 'C' || w == 'st' || (w.starts_with('g_') && w != own) {
				wrong << '${own}: ${l.trim_space()}'
			}
		}
	}
	for f, n in gated {
		if n != 1 {
			wrong << '${f} is called through the gate ${n} times'
		}
	}
	return wrong
}

// app_side itself: a call past the gate, a second thread's memory and a platform cell are each seen
fn test_the_check_sees_what_it_is_for() {
	good := 'fn app_t_a_h() {\n\tunsafe {\n\t\tmut p := &g_appmem_t.ports.a_h\n\t\tg_appmem_t.a.h(p.inp, mut p.outp)\n\t}\n}\nfn handler_t_a_h(ctx voidptr) {\n\tloom.app_call(app_t_a_h)\n}\n'
	assert app_side(good) == []
	assert app_side(good.replace('g_appmem_t.a.h', 'g_appmem_u.a.h')).len == 1
	assert app_side(good.replace('\t}\n}\nfn h', '\t\tst.cell_x = p.outp.x\n\t}\n}\nfn h')).len == 1
	assert app_side(good.replace('loom.app_call(app_t_a_h)', 'g_appmem_t.a.h(p.inp, mut p.outp)')).len == 2
}

// @verifies REQ-MPU-008
fn test_every_committed_node_reaches_its_fbs_through_the_gate() {
	mut seen := 0
	for f in os.walk_ext(os.join_path(am_root, 'examples'), '.v') {
		if !f.ends_with('/gen/loom_gen.v') {
			continue
		}
		glue := os.read_file(f) or { panic(err) }
		assert app_side(glue) == [], f
		if glue.contains('loom.app_call') { // a gateway has no FB
			seen++
		}
	}
	assert seen >= 10 // a system's nodes are generated in the tree, not committed: seen once they are
}

// inputs_moved: what a glue's functions do with a handler's inputs, or one of them, anywhere but in that handler
// before the application's call; handing them to the application by value is none of it
fn inputs_moved(glue string) []string {
	mut wrong := []string{}
	mut looking := false
	for l in glue.split_into_lines() {
		if l.ends_with('{') && (l.starts_with('fn ') || l.starts_with('pub fn ')) {
			looking = !l.starts_with('fn handler_')
		} else if l == '}' {
			looking = false
		} else if l.contains('loom.app_call') {
			looking = true
		}
		code := l.all_before('//').replace('(p.inp, mut p.outp)', '')
		if looking && 'inp' in code.split_any(' \t.,;:&*()[]{}=+-') {
			wrong << l.trim_space()
		}
	}
	return wrong
}

// An input is taken before the application is called, and is the same for as long as that runs: a host's and a
// target's glue write it nowhere else, and the application has it by value.
// @verifies REQ-IO-005
fn test_an_input_stands_still_while_the_application_runs() {
	handler := 'fn handler_t_a_h(_ voidptr) {\n\tinp.x = 1\n\tloom.app_call(app_t_a_h)\n}\n'
	assert inputs_moved(handler) == []
	assert inputs_moved(handler.replace('(app_t_a_h)\n', '(app_t_a_h)\n\tinp.x = 2\n')) == ['inp.x = 2']
	for write in ['.x = 3', ' = ports.AIn{}', '.x++', '[0] = 3'] {
		assert inputs_moved(handler + 'fn io_thread_entry(_ u32) {\n\tg_appmem_t.ports.a_h.inp${write}\n}\n').len == 1, write
	}
	assert inputs_moved(handler + 'fn io_thread_entry(_ u32) {\n\tmut p := &g_appmem_t.ports.a_h.inp\n}\n').len == 1
	for node, take in {
		'io':             'inp.pot_volt = '
		'h755_io_analog': 'inp.pot.count = '
	} {
		glue := os.read_file(os.join_path(am_root, 'examples', node, 'gen', 'loom_gen.v')) or { panic(err) }
		assert glue.contains(take) && glue.contains('(p.inp, mut p.outp)'), node
		assert inputs_moved(glue) == [], node
	}
}

struct AmGen {
	glue string
	ld   string
	sat  string // the satellite's glue and linker lines
	sld  string
}

fn am_generate(name string, extra string) AmGen {
	return am_generate_with(name, extra, '', '')
}

// am_generate_with: with `was` in its ecu.toml replaced
fn am_generate_with(name string, extra string, was string, now string) AmGen {
	r, g := am_run(name, extra, was, now)
	assert r.exit_code == 0, r.output
	return g
}

fn am_run(name string, extra string, was string, now string) (os.Result, AmGen) {
	tmp := os.join_path(os.temp_dir(), 'app_memory_${name}_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(os.join_path(tmp, 'n')) or { panic(err) }
	ecu := os.join_path(tmp, 'n', 'ecu.toml')
	mut src := os.read_file(os.join_path(am_node, 'ecu.toml')) or { panic(err) }
	if was != '' {
		assert src.contains(was), was
		src = src.replace(was, now)
	}
	os.write_file(ecu, src + extra) or { panic(err) }
	dbc := os.join_path(tmp, 'bus.dbc')
	os.cp(os.join_path(am_node, 'bus.dbc'), dbc) or { panic(err) }
	os.mkdir_all(os.join_path(tmp, 'gen')) or { panic(err) }
	r := os.exec([sysmodel.tool_binary('loom2v') or { panic(err) }, ecu, dbc,
		os.join_path(tmp, 'sig.v'), os.join_path(tmp, 'ports.v'), os.join_path(tmp, 'gen', 'loom_gen.v'),
		os.join_path(tmp, 'manifest.csv')])
	rd := fn [tmp] (f string) string {
		return os.read_file(os.join_path(tmp, f)) or { '' }
	}
	return r, AmGen{rd('gen/loom_gen.v'), rd('gen/app_mem.ld'), rd('sat/gen/loom_gen.v'), rd('sat/gen/app_mem.ld')}
}

// two FBs more, one with two handlers, and a signal between their threads
const am_more = '
[[signal]]
name   = "Pose"
fields = { a = "f64", b = "u8" }

[[fb]]
name   = "Maker"
thread = "load_fast"
  [[fb.handler]]
  name      = "on_10ms"
  period_ms = 10
  writes    = ["Pose"]
  [[fb.handler]]
  name      = "on_50ms"
  period_ms = 50

[[fb]]
name   = "User"
thread = "load_mid"
  [[fb.handler]]
  name      = "on_10ms"
  period_ms = 10
  reads     = ["Pose"]
'

const am_sat = '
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

[[fb]]
name   = "Far"
thread = "m4_slow"
  [[fb.handler]]
  name      = "on_10ms"
  period_ms = 10
'

// Each thread has one area, with the state of its FBs and the ports of its handlers and nothing else.
// @verifies REQ-MPU-007
fn test_a_thread_has_one_area() {
	g := am_generate('one', am_more)
	assert app_side(g.glue) == []
	fast := g.glue.all_after('struct App_load_fast {').all_before('\n}')
	assert fast.contains('\tload_fast app.LoadFast') && fast.contains('\tmaker app.Maker')
		&& fast.contains('\tports Ports_load_fast'), fast
	assert !fast.contains('app.User')
	ports := g.glue.all_after('union Ports_load_fast {').all_before('\n}')
	for h in ['load_fast_on_10ms', 'maker_on_10ms', 'maker_on_50ms'] {
		assert ports.contains('\t${h} Ports_${h}'), ports
	}
	assert g.glue.contains('struct Ports_maker_on_10ms {\nmut:\n\tinp  ports.MakerIn\n\toutp ports.MakerOut\n}'), g.glue
	// what the platform keeps for the thread is elsewhere, and an FB's state is nowhere else
	for part in g.glue.split('_state {')[1..] {
		assert !part.all_before('\n}').contains(' app.'), part.all_before('\n}')
	}
	for thr in ['load_fast', 'load_mid', 'ctrl_slow'] {
		assert g.glue.contains('\tg_appmem_${thr} App_${thr} // bss')
		assert g.ld.contains('\tKEEP(*(.bss.gen__g_appmem_${thr}))')
	}
	assert g.ld.count('ASSERT(') == 3, g.ld
	assert g.sat == '' && g.sld == ''
}

// A second core's image has its own FBs' areas in its own linker lines, and its owner's has none of them.
// @verifies REQ-MPU-007
fn test_a_satellite_has_its_own_areas() {
	g := am_generate('sat', am_sat)
	assert app_side(g.sat) == [] && app_side(g.glue) == []
	assert g.sat.contains('\tfar app.Far') && g.sat.contains('loom.app_call(app_m4_slow_far_on_10ms)'), g.sat
	assert g.sld.count('ASSERT(') == 1 && g.sld.contains('gen__g_appmem_m4_slow)'), g.sld
	assert !g.glue.contains('app.Far') && !g.ld.contains('_m4')
}

// A handler starts from its ports' declared defaults: the last run's values, or another handler's, whose
// ports are in the same place, are not in them.
fn test_a_run_starts_with_clean_ports() {
	g := am_generate('clean', am_more)
	run := g.glue.all_after('fn handler_app_user_on_10ms(').all_before('\n}\n')
	mut at := -1
	for l in ['\tp.inp = ports.', '\tC.iocb_get(', '\tp.outp = ports.', '\tloom.app_call(app_load_mid_user_on_10ms)'] {
		i := run.index(l) or { -1 }
		assert i > at, '${l}\n${run}'
		at = i
	}
}

// Handlers without privileges run on a stack at the low end of their thread's area, which the thread makes
// known before its first FB. A trusted partition's have neither, and are called as the PC's are.
// @verifies REQ-MPU-012
fn test_a_thread_runs_its_handlers_without_privileges() {
	g := am_generate('shut', am_more)
	for thr in ['load_fast', 'load_mid', 'ctrl_slow'] {
		body := g.glue.all_after('struct App_${thr} {\nmut:\n').all_before('\n}')
		assert body.starts_with('\tstack [128]u64 '), body
		entry := g.glue.all_after('fn run_${thr}(').all_before('\n}\n')
		bind := '\tC.app_bind(&g_apparea_${thr}, &g_appmem_${thr}, u32(sizeof(App_${thr})), 1024)'
		assert entry.contains(bind), entry
		assert !entry.all_before(bind).contains('g_appmem_') && entry.all_after(bind).contains('sched.'), entry
		assert g.ld.contains('.app_${thr} ALIGN(. + 192, MAX(')
	}
	assert g.glue.contains('loom.app_call(app_') && !g.glue.contains('app_call_trusted')
	t := am_generate_with('trusted', am_more, 'trusted = false', 'trusted = true')
	assert t.glue.contains('loom.app_call_trusted(app_') && !t.glue.contains('loom.app_call(')
	assert !t.glue.contains('app_bind') && !t.glue.contains('g_apparea_') && !t.glue.contains('\tstack [')
	assert !t.ld.contains('. + 192')
}

// A stack is as large as the thread states, or 1024 bytes and room for its largest inputs.
fn test_an_application_stack_is_sized() {
	thr := '  name     = "load_fast"\n'
	g := am_generate_with('sized', '', thr, thr + '  stack = 2048\n')
	assert g.glue.contains('\tstack [256]u64 ') && g.glue.contains('u32(sizeof(App_load_fast)), 2048)')
	mut large := ''
	names := []string{len: 8, init: 'L${index}'}
	for n in names {
		large += '[[signal]]\nname = "${n}"\nfields = { a = "f64", b = "f64", c = "f64", d = "f64", e = "f64", f = "f64", g = "f64", h = "f64" }\n'
	}
	for fb in ['From load_fast writes', 'To load_mid reads'] {
		w := fb.split(' ')
		large += '[[fb]]\nname = "${w[0]}"\nthread = "${w[1]}"\n[[fb.handler]]\nname = "on_10ms"\nperiod_ms = 10\n${w[2]} = ${names}\n'.replace("'", '"')
	}
	l := am_generate('large', '\n' + large)
	mid := l.glue.all_after('struct App_load_mid {').all_after('\tstack [').all_before(']').int() * 8
	assert mid >= 1024 + 8 * 64 - 256 && mid < 2048, mid.str()
	assert l.glue.contains('u32(sizeof(App_load_mid)), ${mid})')
	assert l.glue.all_after('struct App_load_fast {').all_after('\tstack [').starts_with('128]')
	for bad in ['stack = 504', 'stack = 65544', 'stack = 1028', 'stack = "1024"'] {
		r, _ := am_run('bad', '', thr, thr + '  ${bad}\n')
		assert r.exit_code != 0 && r.output.contains('stack must be an integer 512..65536, a multiple of 8'), '${bad}: ${r.output}'
	}
}

// Without a kernel there is no thread to give a stack of its own: the node says its handlers are trusted.
fn test_bare_metal_is_trusted_or_refused() {
	src := os.read_file(os.join_path(am_root, 'examples', 'h735_app', 'ecu.toml')) or { panic(err) }
	assert src.contains('"baremetal"')
	tmp := os.join_path(os.temp_dir(), 'app_memory_bare_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(os.join_path(tmp, 'gen')) or { panic(err) }
	ecu := os.join_path(tmp, 'ecu.toml')
	for trusted in [true, false] {
		os.write_file(ecu, if trusted { src } else { src.split_into_lines().filter(!it.trim_space().starts_with('trusted')).join('\n') }) or {
			panic(err)
		}
		r := os.exec([sysmodel.tool_binary('loom2v') or { panic(err) }, ecu,
			os.join_path(am_root, 'examples', 'h735_app', 'bus.dbc'), os.join_path(tmp, 'sig.v'),
			os.join_path(tmp, 'ports.v'), os.join_path(tmp, 'gen', 'loom_gen.v'), os.join_path(tmp, 'manifest.csv')])
		assert (r.exit_code == 0) == trusted, r.output
		assert trusted || r.output.contains('Say `trusted = true`'), r.output
	}
}

const am_link_ld = '
MEMORY { RAM (rwx) : ORIGIN = 0x24000000, LENGTH = 512K }
SECTIONS
{
.text : { *(.text*) } > RAM
.before (NOLOAD) : { *(.bss.before) } > RAM
INCLUDE app_mem.ld
.after (NOLOAD) : { *(.bss.after) } > RAM
}
'

// The areas as a linker lays them out, for application memory of many sizes: each starts at a multiple of
// the power of two that holds it, ends at a whole eighth of that, and no other global is inside what a
// region over it opens.
// @verifies REQ-MPU-007
fn test_an_area_is_what_one_mpu_region_covers() {
	tmp := os.join_path(os.temp_dir(), 'app_memory_link_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(tmp) or { panic(err) }
	// 0: FBs with no fields and no signals, which nothing refers to
	sizes := [0, 1, 32, 200, 256, 257, 480, 512, 513, 1000, 1500, 4097, 9000, 33000]
	mut c := '__attribute__((section(".bss.before"))) char before[77];\n__attribute__((section(".bss.after"))) char after[5];\n'
	mut used := ['before', 'after']
	for n in sizes {
		c += '__attribute__((section(".bss.gen__g_appmem_a${n}"))) char gen__g_appmem_a${n}[${n}];\n'
		if n > 0 {
			used << 'gen__g_appmem_a${n}'
		}
	}
	c += 'void start(void) {\n' + used.map('\t*(volatile char *)${it} = 1;').join('\n') + '\n}\n'
	os.write_file(os.join_path(tmp, 'a.c'), c) or { panic(err) }
	// every other one the memory of code without privileges
	shut := sizes.filter(sizes.index(it) % 2 == 1)
	os.write_file(os.join_path(tmp, 'app_mem.ld'), app_mem_ld(sizes.map('a${it}'), shut.map('a${it}')).join('\n') + '\n') or {
		panic(err)
	}
	os.write_file(os.join_path(tmp, 'link.ld'), am_link_ld) or { panic(err) }
	for cmd in [
		['cc', '-c', '-fno-pie', '-o', os.join_path(tmp, 'a.o'), os.join_path(tmp, 'a.c')],
		['ld', '--gc-sections', '-L', tmp, '-T', os.join_path(tmp, 'link.ld'), '-e', 'start', '-o', os.join_path(tmp, 'a.elf'), os.join_path(tmp, 'a.o')],
	] {
		r := os.exec(cmd)
		assert r.exit_code == 0, r.output
	}
	nm := os.exec(['nm', os.join_path(tmp, 'a.elf')])
	assert nm.exit_code == 0, nm.output
	mut at := map[string]u64{}
	for l in nm.output.split_into_lines() {
		w := l.split(' ')
		if w.len == 3 {
			at[w[2]] = ('0x' + w[0]).u64()
		}
	}
	mut free := at['before'] + 77 // everything below is in use
	for n in sizes {
		start, end := at['__app_a${n}_start__'], at['__app_a${n}_end__']
		assert start == at['gen__g_appmem_a${n}'] && start >= free, '${n}: ${start:x}'
		mut whole := u64(256)
		for whole < u64(n) {
			whole *= 2
		}
		assert start % whole == 0, '${n}: ${start:x} is no multiple of ${whole}'
		assert end >= start + u64(n) && end <= start + whole && (end - start) % (whole / 8) == 0, '${n}: ${start:x}..${end:x}'
		assert end - start < u64(n) + whole / 8, '${n}: more than an eighth of padding'
		if n in shut {
			assert start >= free + app_mem_gap, '${n}: a full stack is saved over what lies below'
		}
		free = end
	}
	assert at['after'] >= free
}

// scripts/lint_noalloc.sh refuses application code that keeps state outside its FBs, or calls C: the
// generator would know nothing of either
// @verifies REQ-MPU-009
fn test_the_lint_refuses_state_and_c_calls_in_application_code() {
	tmp := os.join_path(os.temp_dir(), 'app_memory_lint_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	app := os.join_path(tmp, 'examples', 'x', 'nodes', 'n', 'app')
	os.mkdir_all(app) or { panic(err) }
	lint := fn [tmp, app] (body string) os.Result {
		os.write_file(os.join_path(app, 'fb.v'), 'module app\n\n${body}\n') or { panic(err) }
		return os.exec(['bash', '-c', 'cd "$1" && bash "$2"', '-', tmp, os.join_path(am_root, 'scripts', 'lint_noalloc.sh')])
	}
	ok := lint('// needs no __global and no C.call()\npub struct Fb {\nmut:\n\tn u32\n}')
	assert ok.exit_code == 0, ok.output
	for bad in ['__global g_n u32', 'fn f() {\n\tC.puts(0)\n}', '@[unsafe]\nfn f() {\n\tmut static n := 0\n\tn++\n}',
		'@[unsafe]\nfn f() {\n\tstatic mut n := 0\n\tn++\n}', 'fn f() int {\n\tstatic n := 1\n\treturn n\n}'] {
		r := lint(bad)
		assert r.exit_code != 0 && r.output.contains('application code may not'), '${bad}\n${r.output}'
	}
}
