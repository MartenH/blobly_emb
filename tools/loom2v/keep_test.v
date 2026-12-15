module main

import os
import tools.sysmodel

// [[signal]] retain (gen_keep.v): where a retained signal is restored and saved, its slot in the
// board's keep cell, and what is refused. Runs the real generator on testdata/threadx_node; a
// refusal is a panic, which cannot be caught in-process.

const keep_fixture = os.join_path(@DIR, 'testdata', 'threadx_node')

// keep_cfg: the fixture with LoadMid reading and writing `rw`, and `extra` appended
fn keep_cfg(rw string, extra string) string {
	src := os.read_file(os.join_path(keep_fixture, 'ecu.toml')) or { panic(err) }
	hdr := '  name      = "on_20ms"\n  period_ms = 20\n'
	return src.replace(hdr, hdr + '  reads     = ${rw}\n  writes    = ${rw}\n') + extra
}

// gen_keep_from runs loom2v on keep_cfg(rw, extra); returns the exit code, the output, the glue
// and gen/loom_build.mk.
fn gen_keep_from(name string, rw string, extra string) (int, string, string, string) {
	return gen_keep(name, keep_cfg(rw, extra))
}

fn gen_keep(name string, cfg string) (int, string, string, string) {
	tmp := os.join_path(os.temp_dir(), 'keep_${name}_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(tmp) or { panic(err) }
	ecu := os.join_path(tmp, 'ecu.toml')
	os.write_file(ecu, cfg) or { panic(err) }
	dbc := os.join_path(tmp, 'bus.dbc')
	os.cp(os.join_path(keep_fixture, 'bus.dbc'), dbc) or { panic(err) }
	glue := os.join_path(tmp, 'gen.v')
	r := os.exec([sysmodel.tool_binary('loom2v') or { panic(err) }, ecu, dbc, os.join_path(tmp,
		'sig.v'), os.join_path(tmp, 'ports.v'), glue, os.join_path(tmp, 'manifest.csv')])
	return r.exit_code, r.output, os.read_file(glue) or { '' }, os.read_file(os.join_path(tmp,
		'loom_build.mk')) or { '' }
}

fn kept_sig(name string, fields string, more string) string {
	return '\n[[signal]]\nname   = "${name}"\nfields = ${fields}\nretain = true\n${more}'
}

// the body of `fn <name>() {`, to the next top-level `}`
fn fn_body(glue string, name string) string {
	start := glue.index('\nfn ${name}() {') or { return '' }
	end := glue.index_after('\n}', start + 1) or { glue.len }
	return glue[start..end]
}

fn test_a_retained_signal_is_restored_in_its_writers_thread_and_saved_after_it() {
	code, out, glue, mk := gen_keep_from('kept', '["Kept"]', kept_sig('Kept', '{ a = "u32", b = "u32" }',
		''))
	assert code == 0, out
	load := glue.split_into_lines().filter(it.starts_with('\tC.keep_load('))
	assert load.len == 1, load.str()
	assert fn_body(glue, 'run_load_mid').contains(load[0]), glue
	assert load[0].contains('C.keep_load(0, 0x${keep_id(SigInfo{
		name:   'Kept'
		fields: [SigField{'a', 'u32'}, SigField{'b', 'u32'}]
	}).hex()}, unsafe { &u32(&st.cell_kept) }, 2)'), load[0]
	save := glue.index('\tst.cell_kept = outp.kept // local\n\tC.keep_save(0, ') or { -1 }
	assert save >= 0, glue
	assert mk.contains(r'$(REPO)/boards/common/keep.c'), mk
	for d in keep_c_decls(Model{
		target:     TargetCfg{
			threadx: true
		}
		keep_names: ['Kept']
	}) {
		assert d['fn C.'.len..].all_before('(') in keep_glue_syms, d
	}
}

fn test_each_retained_signal_has_a_slot_of_its_own() {
	code, out, glue, _ := gen_keep_from('two', '["Kept", "Kept2"]', kept_sig('Kept', '{ a = "u32" }',
		'') + kept_sig('Kept2', '{ b = "u32", c = "u32" }', ''))
	assert code == 0, out
	assert glue.contains('C.keep_load(0, '), glue
	assert glue.contains('C.keep_load(4, '), glue
}

fn test_a_signal_the_keep_cell_cannot_hold_is_refused() {
	code, out, _, _ := gen_keep_from('persist', '["Kept"]', kept_sig('Kept', '{ a = "u32" }',
		'persist = "now"\n'))
	assert code != 0 && out.contains('signal "Kept" is both persist and retain'), out
	code2, out2, _, _ := gen_keep_from('u16', '["Kept"]', kept_sig('Kept', '{ a = "u16" }', ''))
	assert code2 != 0 && out2.contains('retained signal "Kept" field "a" is u16'), out2
	code3, out3, _, _ := gen_keep_from('nofb', '[]', kept_sig('Kept', '{ a = "u32" }',
		'from = "app"\nto = "app"\n'))
	assert code3 != 0 && out3.contains('retained signal "Kept" is written by no FB'), out3
	code4, out4, _, _ := gen_keep('bus', keep_cfg('[]', '').replace('name = "Command"\n',
		'name = "Command"\nretain = true\n'))
	assert code4 != 0 && out4.contains('retained signal "Command" is not node-internal'), out4
	code6, out6, _, _ := gen_keep('bare', keep_cfg('["Kept"]', kept_sig('Kept', '{ a = "u32" }', '')).replace('kind    = "threadx"',
		'kind    = "baremetal"'))
	assert code6 != 0 && out6.contains('a retained signal needs [target] kind = "threadx"'), out6
	wide := '{ a = "u32", b = "u32", c = "u32", d = "u32", e = "u32", f = "u32", g = "u32", h = "u32", i = "u32", j = "u32", k = "u32", l = "u32", m = "u32", n = "u32" }'
	code5, out5, _, _ := gen_keep_from('wide', '["Kept"]', kept_sig('Kept', wide, ''))
	assert code5 != 0 && out5.contains('take 17 words of the keep cell, which holds 16'), out5
}

// the generator's keep cell is the board's
fn test_the_keep_cell_is_the_boards() {
	h := os.read_file(os.join_path(@DIR, '..', '..', 'boards', 'h735dk', 'bootmap.h')) or { panic(err) }
	words := h.split_into_lines().filter(it.starts_with('#define KEEP_WORDS '))
	assert words.len == 1 && words[0].all_after('KEEP_WORDS ').all_before('u').int() == keep_cell_words, words.str()
}
