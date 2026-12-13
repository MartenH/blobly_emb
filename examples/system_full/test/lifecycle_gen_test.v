module main

// @verifies REQ-ECU-007
// Which system_full images run the ECU manager, as their builds generate them (gen_life.v): an
// image that can sleep runs it — domain across its two cores, its CM4 image (domain_m4) taking
// part, and sysnode and zone_a, NM nodes, each on its one core through the same Coordinator and
// Participant — while telem (no NM) runs none. sysgen lowers the system into a private
// copy, then loom2v runs on each node with the DBC its Makefile gives it.
import os
import tools.sysmodel

const life_full = os.join_path(@VMODROOT, 'examples', 'system_full')

// life_stage copies system_full's configuration into a private tree and lowers it
fn life_stage() string {
	dir := sysmodel.private_temp_dir('lifecycle_gen') or { panic(err) }
	for f in os.ls(life_full) or { panic(err) } {
		if f == 'system.toml' || f.ends_with('.dbc') {
			os.cp(os.join_path(life_full, f), os.join_path(dir, f)) or { panic(err) }
		}
	}
	for n in os.ls(os.join_path(life_full, 'nodes')) or { panic(err) } {
		src := os.join_path(life_full, 'nodes', n, 'ecu.toml')
		if os.is_file(src) {
			os.mkdir_all(os.join_path(dir, 'nodes', n)) or { panic(err) }
			os.cp(src, os.join_path(dir, 'nodes', n, 'ecu.toml')) or { panic(err) }
		}
	}
	sysgen := sysmodel.tool_binary('sysgen') or { panic(err) }
	r := os.exec([sysgen, os.join_path(dir, 'system.toml')])
	assert r.exit_code == 0, r.output
	return dir
}

// life_node runs loom2v on a lowered node and returns its generated loom_gen.v
fn life_node(dir string, node string, dbc string) string {
	out := os.join_path(dir, 'nodes', node)
	for sub in ['sig', 'ports', 'gen'] {
		os.mkdir_all(os.join_path(out, sub)) or { panic(err) }
	}
	loom2v := sysmodel.tool_binary('loom2v') or { panic(err) }
	glue := os.join_path(out, 'gen', 'loom_gen.v')
	r := os.exec([loom2v, os.join_path(dir, 'gen-${node}.toml'), dbc, os.join_path(out, 'sig',
		'signals_gen.v'), os.join_path(out, 'ports', 'ports_gen.v'), glue, os.join_path(out, 'gen',
		'trace-manifest.csv')])
	assert r.exit_code == 0, '${node}: ${r.output}'
	return os.read_file(glue) or { panic(err) }
}

fn test_the_images_that_can_sleep_run_the_manager() {
	dir := life_stage()
	defer {
		os.rmdir_all(dir) or {}
	}
	domain := life_node(dir, 'domain', os.join_path(dir, 'compute.dbc'))
	assert domain.contains('g_life = ecu.new_coordinator(2, '), 'domain: the CM7 and its CM4'
	assert domain.contains('C.xcore_owner_nonce(), 0)')
	sat := os.read_file(os.join_path(dir, 'nodes', 'domain_m4', 'gen', 'loom_gen.v')) or {
		panic(err)
	}
	assert sat.contains('fn life_serve()'), 'domain_m4 takes part'
	merged := os.join_path(dir, 'merged.dbc')
	dbcmerge := sysmodel.tool_binary('dbcmerge') or { panic(err) }
	m := os.exec([dbcmerge, merged, os.join_path(dir, 'compute.dbc'), os.join_path(dir, 'edge.dbc')])
	assert m.exit_code == 0, m.output
	sysnode := life_node(dir, 'sysnode', merged)
	assert sysnode.contains('g_life = ecu.new_coordinator(1, u64(1000000), u32(1), 0)'), 'sysnode: its one core'
	assert !sysnode.contains('xcore_')
	zone := life_node(dir, 'zone_a', os.join_path(dir, 'edge.dbc'))
	assert zone.contains('g_life = ecu.new_coordinator(1, u64(1000000), u32(1), 0)'), 'zone_a: its one core'
	assert !zone.contains('xcore_')
	telem := life_node(dir, 'telem', os.join_path(dir, 'nodes', 'telem', 'bus.dbc'))
	assert !telem.contains('import ecu') && !telem.contains('g_life'), 'telem cannot sleep: no manager'
}
