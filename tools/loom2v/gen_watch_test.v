module main

// @verifies REQ-WDG-005 REQ-WDG-006 REQ-WDG-008 REQ-IO-014
import os
import toml
import comm.shell
import tools.ecumodel
import tools.sysmodel

// What a node's threads give the watchdog (docs/watchdog.md): their limits, a pass each time round, and
// that a node without one is what it was. The real generator on testdata/threadx_node and eth_node.toml;
// what the judge does with it is tools/watch, and a hung image sim_crash_test.py in system_full's h723_node.
const gw_bin = sysmodel.tool_binary('loom2v') or { panic(err) }

const gw_testdata = os.join_path(@DIR, 'testdata')

const gw_fixture = os.join_path(gw_testdata, 'threadx_node', 'ecu.toml')

const gw_service = '
[[service]]
name    = "Packer"
thread  = "pack"
wait_ms = 50
deadline_ms = 700
'

const gw_service_thread = '  name     = "ctrl_slow"\n  priority = 13\n'

struct GwOut {
	code   int
	output string
	glue   string
	build  string // gen/loom_build.mk
}

fn gw_generate(config string, dbc string, edits map[string]string, extra string) GwOut {
	tmp := os.join_path(os.temp_dir(), 'watch_gen_${os.getpid()}')
	os.mkdir_all(tmp) or { panic(err) }
	defer {
		os.rmdir_all(tmp) or {}
	}
	mut src := (os.read_file(config) or { panic(err) }) + extra
	for from, to in edits {
		assert src.count(from) == 1, from
		src = src.replace(from, to)
	}
	ecu := os.join_path(tmp, 'ecu.toml')
	os.write_file(ecu, src) or { panic(err) }
	out := ['sig.v', 'ports.v', 'gen.v', 'manifest.csv'].map(os.join_path(tmp, it))
	r := os.exec([gw_bin, ecu, dbc, out[0], out[1], out[2], out[3]])
	return GwOut{r.exit_code, r.output, os.read_file(out[2]) or { '' }, os.read_file(os.join_path(tmp,
		'loom_build.mk')) or { '' }}
}

fn gw_node(edits map[string]string, extra string) GwOut {
	return gw_generate(gw_fixture, os.join_path(gw_testdata, 'threadx_node', 'bus.dbc'), edits, extra)
}

fn gw_body(glue string, name string) string {
	assert glue.count('fn ${name}(') == 1, name
	return glue.all_after('fn ${name}(').all_before('\n}\n')
}

fn test_every_thread_has_its_limit_and_shows_its_passes() {
	g := gw_node({
		gw_service_thread: gw_service_thread +
			'  deadline_ms = 450\n\n  [[partition.thread]]\n  name     = "pack"\n  priority = 20\n'
	}, gw_service)
	assert g.code == 0, g.output
	define := gw_body(g.glue, 'tx_application_define')
	// the ids of the manifest: the comm thread, then each of the partition's. Two periods of the thread's
	// fastest handler and at least 100 ms, what it states, a service's own
	for line in ['C.watch_limit(u32(1), u32(1000)) // comm',
		'C.watch_limit(u32(2), u32(100)) // load_fast', 'C.watch_limit(u32(3), u32(100)) // load_mid',
		'C.watch_limit(u32(4), u32(450)) // ctrl_slow', 'C.watch_limit(u32(5), u32(700)) // pack'] {
		assert define.contains(line), '${line}\n${define}'
	}
	// before the kernel runs any of them, and the hardware last
	assert define.all_before(' C._tx_thread_create(').contains('C.watch_limit(u32(5)')
	boot := gw_body(g.glue, 'boot')
	assert boot.contains('\tC.watch_start(&g_watch[0][0], u32(5), u32(1000), u32(5000))\n\tC._tx_initialize_kernel_enter()'), boot

	// each says so inside its loop, as itself
	for run, id in {
		'comm_thread_entry': 1
		'run_load_fast':     2
		'run_load_mid':      3
		'run_ctrl_slow':     4
	} {
		loop := gw_body(g.glue, run).all_after('\tfor {\n')
		assert loop.count('C.watch_pass(') == 1 && loop.contains('C.watch_pass(u32(${id}))'), run
	}
	// a service once before its first wait, then at every look at its queues
	pack := gw_body(g.glue, 'run_pack')
	assert pack.count('C.watch_pass(u32(5))') == pack.count('C.watch_pass('), pack
	assert pack.all_before('\tfor {\n').contains('C.watch_pass(')
	nap := pack.all_after('C.service_wait(')
	assert nap.contains('C.watch_pass('), pack

	assert g.build.contains(r'$(REPO)/boards/common/watch.c $(BOARD_WATCHDOG)'), g.build
}

// The io thread too: two periods of its fastest point, and a pass each time round.
fn test_the_io_thread_is_one_of_them() {
	g := gw_node({
		'period_ms = 100\n  reads     = ["Command", "LoadCmd"]\n  writes    = ["LoadCmd"]': 'period_ms = 100\n  reads     = ["Command", "LoadCmd"]\n  writes    = ["LoadCmd", "Lamp"]'
	}, '\n[io]\ncore = 0\n\n[[io.gpio]]\nname      = "Lamp"\npin       = "PB0"\nperiod_ms = 80\ninit      = false\n' +
		'\n[[signal]]\nname   = "Lamp"\nfields = { on = "bool" }\nfrom   = "app"\nto     = "io"\n')
	assert g.code == 0, g.output
	id := g.glue.all_before(', u32(160)) // io').all_after_last('C.watch_limit(')
	assert id.starts_with('u32('), g.glue
	io := gw_body(g.glue, 'io_thread_entry')
	assert io.all_after('\tfor {\n').count('C.watch_pass(${id})') == 1, io
	assert io.count('C.watch_pass(') == 2 && io.count('C.watch_pass(${id})') == 2, io
}

fn test_a_service_waits_no_longer_than_the_watchdog_allows() {
	assert service_nap_ms <= ecumodel.watch_service_min_ms / 2
	g := gw_node({
		gw_service_thread: gw_service_thread +
			'\n  [[partition.thread]]\n  name     = "pack"\n  priority = 20\n'
	}, gw_service.replace('wait_ms = 50', 'wait_ms = 60000'))
	assert g.code == 0, g.output
	assert gw_body(g.glue, 'run_pack').contains('if left > ${service_nap_ms * 1000} { u32(${service_nap_ms}) }')
}

// A reset a tester asked for waits for its answer, and at each try of a journal that refuses: held first.
fn test_a_reset_a_tester_asked_for_is_no_hang() {
	g := gw_node(map[string]string{}, '\n[isotp]\nbus   = "can0"\nrx_id = 0x7B0\ntx_id = 0x7B8\n')
	assert g.code == 0, g.output
	reset := gw_body(g.glue, 'comm_thread_entry').all_after('if g_diag.reset_due() != 0 {\n')
	assert reset.trim_space().starts_with('C.watch_hold(u32(${watch_reset_hold_ms}))'), reset
}

fn test_a_node_that_leaves_it_off_is_what_it_was() {
	g := gw_node(map[string]string{}, '\n[watchdog]\nenabled = false\n')
	assert g.code == 0, g.output
	assert !g.glue.contains('watch_') && !g.glue.contains('g_watch'), g.glue
	assert !g.build.contains('WATCHDOG') && !g.build.contains('watch.c'), g.build
}

fn test_the_configuration_reaches_the_judge() {
	g := gw_node(map[string]string{}, '\n[watchdog]\ntimeout_ms = 8000\ncomm_ms = 2500\n\n[lifecycle]\ntransition_ms = 3000\n')
	assert g.code == 0, g.output
	assert g.glue.contains('C.watch_start(&g_watch[0][0], u32(4), u32(3000), u32(8000))'), g.glue
	assert g.glue.contains('C.watch_limit(u32(1), u32(2500)) // comm'), g.glue
}

// The Ethernet thread has the comm thread's limit, but is not counted before its endpoint is open.
fn test_an_ethernet_node() {
	g := gw_generate(os.join_path(gw_testdata, 'eth_node.toml'), os.join_path(gw_testdata, 'threadx_node',
		'bus.dbc'), map[string]string{}, '')
	assert g.code == 0, g.output
	id := g.glue.all_after('C.watch_limit(u32(').all_before('// eth').all_after_last('C.watch_limit(u32(').all_before(')')
	assert id.int() > 0, g.glue
	eth := gw_body(g.glue, 'eth_thread_entry')
	assert eth.contains('C.watch_park(u32(${id}))'), eth
	assert !eth.all_before('C.watch_park(').contains('open('), eth
	assert eth.all_after('\tfor {\n').count('C.watch_pass(u32(${id}))') == 1, eth
}

// An Ethernet node has no other shell to ask: `watch` is served there too, but not what reads another thread's figures.
fn test_an_ethernet_nodes_shell_has_watch() {
	dbc := os.join_path(gw_testdata, 'threadx_node', 'bus.dbc')
	shell_on := '\n[shell]\nbus = "eth0"\nmethod = 0x0001\n'
	g := gw_generate(os.join_path(gw_testdata, 'eth_node.toml'), dbc, map[string]string{}, shell_on)
	assert g.code == 0, g.output
	assert gw_body(g.glue, 'eth_thread_entry').count("g_sh.register('watch',") == 1, g.glue
	assert gw_body(g.glue, 'shell_watch_cmd').contains('C.shell_watch('), g.glue
	assert g.glue.count("g_sh.register('") == 1, g.glue

	off := gw_generate(os.join_path(gw_testdata, 'eth_node.toml'), dbc, map[string]string{},
		shell_on + '\n[watchdog]\nenabled = false\n')
	assert off.code == 0, off.output
	assert !off.glue.contains('watch'), off.glue
}

// The network's own threads make no passes of ours: they are shown and never judged.
fn test_the_networks_own_threads_are_shown() {
	examples := os.join_path(os.dir(os.dir(@DIR)), 'examples')
	glue := os.read_file(os.join_path(examples, 'linux_eth', 'gen', 'loom_gen.v')) or { panic(err) }
	define := gw_body(glue, 'tx_application_define')
	for i in 0 .. 3 {
		id := 4 + i
		assert define.contains('C.watch_shown(u32(${id}), C.doip_net_tcb(${i}))')
		assert !define.contains('C.watch_limit(u32(${id})')
	}
}

// @verifies REQ-WDG-010
// A second core's image judges its own threads, its comm thread among them. What it feeds is a word the main
// core watches, so it starts no hardware.
fn test_a_second_core_judges_its_own_threads() {
	examples := os.join_path(os.dir(os.dir(@DIR)), 'examples')
	own := os.read_file(os.join_path(examples, 'linux_two_core', 'gen', 'loom_gen.v')) or { panic(err) }
	sat := os.read_file(os.join_path(examples, 'linux_two_core_sat', 'gen', 'loom_gen.v')) or { panic(err) }
	s32 := os.read_file(os.join_path(examples, 's32k358_threadx', 'gen', 'loom_gen.v')) or { panic(err) }
	core := '\tC.watch_core(C.xcore_alive_word(), u32(${ecumodel.watch_core_ms}))\n'
	assert gw_body(own, 'boot').contains(', u32(5000))\n' + core) // before the io points, which the second core uses (xcore_down_gen_test.v)
	assert gw_body(s32, 'boot').contains(core + '\tC._tx_initialize_kernel_enter()')
	assert !sat.contains('watch_core')
	assert gw_body(sat, 'boot').contains('\tC.watch_start(&g_watch[0][0], u32(3), u32(1000), u32(0))\n\tC._tx_initialize_kernel_enter()')
	define := gw_body(sat, 'tx_application_define')
	for id, entry in {
		1: ['comm', 'comm_thread_entry']
		2: ['sat_main', 'run_sat_main']
		3: ['sat_work', 'run_sat_work']
	} {
		assert define.contains(') // ${entry[0]}') && define.contains('C.watch_limit(u32(${id}), ')
		loop := gw_body(sat, entry[1]).all_after('\tfor {\n')
		assert loop.count('C.watch_pass(') == 1 && loop.contains('C.watch_pass(u32(${id}))'), entry[1]
	}
	assert define.contains('C.watch_limit(u32(1), u32(1000)) // comm')
	assert define.contains('C.watch_limit(u32(3), u32(200)) // sat_work')
	mk := os.read_file(os.join_path(examples, 'linux_two_core_sat', 'gen', 'loom_build.mk')) or { panic(err) }
	assert mk.contains(r'$(REPO)/boards/common/watch.c $(REPO)/boards/common/watchdog_sat.c') && !mk.contains(r'$(BOARD_WATCHDOG)')
}

// A second core without a bus has no comm thread, and what its node turns off is off there too.
fn test_a_second_core_without_a_bus() {
	example := os.join_path(gw_testdata, 'two_core')
	for extra, on in {
		'':                                true
		'\n[watchdog]\nenabled = false\n': false
	} {
		tmp := os.join_path(os.temp_dir(), 'gw_two_core_${os.getpid()}')
		ex := os.join_path(tmp, 'two_core')
		os.mkdir_all(os.join_path(ex, 'gen')) or { panic(err) }
		defer {
			os.rmdir_all(tmp) or {}
		}
		src := os.read_file(os.join_path(example, 'ecu.toml')) or { panic(err) }
		os.write_file(os.join_path(ex, 'ecu.toml'), src + extra) or { panic(err) }
		out := ['sig.v', 'ports.v', 'gen/loom_gen.v', 'manifest.csv'].map(os.join_path(ex, it))
		r := os.exec([gw_bin, os.join_path(ex, 'ecu.toml'), os.join_path(example, 'bus.dbc'), out[0],
			out[1], out[2], out[3]])
		assert r.exit_code == 0, r.output
		sat := os.read_file(os.join_path(tmp, 'two_core_m4', 'gen', 'loom_gen.v')) or { panic(err) }
		own := os.read_file(out[2]) or { panic(err) }
		assert own.contains('C.watch_core(') == on
		assert sat.contains('watch_') == on
		if on {
			assert sat.contains('C.watch_limit(u32(1), u32(100)) // m4_app')
			assert sat.contains('C.watch_limit(u32(2), u32(100)) // m4_stress')
		}
		mk := os.read_file(os.join_path(tmp, 'two_core_m4', 'gen', 'loom_build.mk')) or { panic(err) }
		assert mk.contains('watchdog_sat.c') == on
	}
}

fn test_a_node_without_a_kernel_has_none() {
	doc := toml.parse_text('[target]\nkind = "baremetal"\n') or { panic(err) }
	assert !watch_cfg(Model{}, doc, false).on
}

// The shell has room for every command the platform adds, `watch` among them, and for all a node may add;
// one more is refused, where it would have been left out of the image without a word.
fn test_the_shell_has_room_for_every_command() {
	names := []string{len: shell.max_node_commands, init: '"own${index}"'}
	g := gw_node({
		'["boot"]': '[${names.join(', ')}]'
	}, '')
	assert g.code == 0, g.output
	assert g.glue.contains("g_sh.register('watch',")
	assert g.glue.count('g_sh.register(') + 2 == shell.max_commands, 'and uptime and clear, which the module adds'

	more := gw_node({
		'["boot"]': '[${names.join(', ')}, "own"]'
	}, '')
	assert more.code != 0
	assert more.output.contains('[shell] commands: 13 of them, and there is room for 12'), more.output
}
