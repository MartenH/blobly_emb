module main

import os
import tools.sysmodel

// @verifies REQ-DIAG-130
// [[did]] can_errors = "<bus>" (gen_canerr.v): the CAN driver's counts of one bus, written once a pass
// by the thread that owns that bus's channel; a row the server could never answer refused; and a
// generated node run on the PC, asked for its record by a tester in place of the bus.

const ce_dir = os.join_path(@DIR, 'testdata')

const ce_isotp = '
[isotp]
bus   = "can0"
rx_id = 0x7B0
tx_id = 0x7B8
'

fn ce_did(id string, bus string) string {
	return '\n[[did]]\nid         = ${id}\ncan_errors = "${bus}"\n'
}

fn ce_tool(name string) string {
	return sysmodel.tool_binary(name) or { panic(err) }
}

// ce_generate runs loom2v on `ecu` and `dbc`: its exit code, what it said and gen/loom_gen.v
fn ce_generate(name string, dbc string, ecu string) (int, string, string) {
	tmp := os.join_path(os.vtmp_dir(), 'can_errors_${name}_${os.getpid()}')
	os.mkdir_all(tmp) or { panic(err) }
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.write_file(os.join_path(tmp, 'ecu.toml'), ecu) or { panic(err) }
	os.write_file(os.join_path(tmp, 'bus.dbc'), dbc) or { panic(err) }
	glue := os.join_path(tmp, 'gen.v')
	r := os.exec([ce_tool('loom2v'), os.join_path(tmp, 'ecu.toml'), os.join_path(tmp, 'bus.dbc'),
		os.join_path(tmp, 'sig.v'), os.join_path(tmp, 'ports.v'), glue,
		os.join_path(tmp, 'manifest.csv')])
	return r.exit_code, r.output, os.read_file(glue) or { '' }
}

fn ce_node(node string) string {
	return os.read_file(os.join_path(ce_dir, node, 'ecu.toml')) or { panic(err) }
}

// ce_dbc: the gateway's DBC with both frames laid out and timed alike, which a target's route needs
fn ce_dbc() string {
	dbc := os.read_file(os.join_path(ce_dir, 'signal_route', 'bus.dbc')) or { panic(err) }
	layout, cycle := ' SG_ Speed : 8|16@1+ (1,0) [0|65535]', 'BO_ 512 100;'
	assert dbc.count(layout) == 1 && dbc.count(cycle) == 1, dbc
	return dbc.replace(layout, ' SG_ Speed : 0|16@1+ (0.1,0) [0|6553.5]').replace(cycle, 'BO_ 512 20;')
}

fn ce_refused(name string, ecu string, why string) {
	code, out, _ := ce_generate(name, ce_dbc(), ecu)
	assert code != 0, name
	assert out.contains(why), out
}

// The host: the bridge that serves the node's diagnostics reads its own channel, after its sends.
fn test_the_host_bridge_writes_its_own_buss_counts() {
	code, out, glue := ce_generate('host', ce_dbc(), ce_node('signal_route') + ce_isotp +
		ce_did('0x0122', 'can0'))
	assert code == 0, out
	assert glue.contains('\tst.conn_diag.server.dids[0].len = 8'), glue
	assert glue.count('.set_can_errors(') == 1, glue
	assert glue.contains('\tst.conn_diag.server.set_can_errors(0, st.chan.rx_overruns(), st.chan.busoff_recoveries())'), glue
}

// The target: the comm thread drives every bus the node routes on, so a gateway has a row for each.
fn test_the_comm_thread_writes_every_bus_it_drives() {
	code, out, glue := ce_generate('target', ce_dbc(), ce_node('signal_route') + ce_isotp +
		ce_did('0x0123', 'can1') + ce_did('0x0122', 'can0') + ce_target)
	assert code == 0, out
	assert glue.contains('\t\tg_diag.server.set_can_errors(0, ch_can1.rx_overruns(), ch_can1.busoff_recoveries()) // can1\n' +
		'\t\tg_diag.server.set_can_errors(1, ch.rx_overruns(), ch.busoff_recoveries()) // can0'), glue
}

const ce_target = '
[telemetry]
enabled   = true
bus       = "can0"
id        = 0x7E0
period_ms = 500

[target]
kind = "threadx"

[[partition]]
name    = "app"
core    = 0
trusted = false

  [[partition.thread]]
  name     = "main"
  priority = 11

[[fb]]
name   = "Idle"
thread = "main"
  [[fb.handler]]
  name      = "on_100ms"
  period_ms = 100
'

fn test_a_row_the_server_could_never_answer_is_refused() {
	bare := ce_node('signal_route')
	did := ce_did('0x0122', 'can0')
	ce_refused('no_server', bare + did, "needs the node's diagnostic server — an [isotp] connection")
	host := bare + ce_isotp
	ce_refused('no_bus', host + ce_did('0x0122', 'can7'), 'no [bus.can7] is declared')
	ce_refused('empty', host + ce_did('0x0122', ''), 'can_errors names the CAN bus')
	ce_refused('other_bridge', host + ce_did('0x0122', 'can1'), 'the one that serves the node\'s diagnostics is on "can0"')
	ce_refused('twice', host + did + ce_did('0x0123', 'can0'), '0x122 reports that bus already')
	for k, v in {
		'bytes':          '"00"'
		'signal':         '"Speed"'
		'writable':       'true'
		'tx_saturations': 'true'
		'write':          '{ session = ["extended"] }'
	} {
		ce_refused('key_${k}', host + did + '${k} = ${v}\n', 'which the driver keeps and a tester only reads — `${k}`')
	}
	// on the target, a bus the comm thread has no channel on, and a bus of another driver
	more := '\n[bus.can2]\ninterface = "vcan2"\nfd        = false\ncore      = 0\n' +
		'\n[bus.eth0]\nkind      = "eth"\ninterface = "eth0"\ncore      = 0\n'
	ce_refused('unopened', host + ce_target + more + ce_did('0x0122', 'can2'), 'opens [telemetry].bus "can0" and the buses it routes on (can1)')
	ce_refused('eth', host + ce_target + more + ce_did('0x0122', 'eth0'), 'that is no CAN bus')
}

// A generated node answers the record: its own bridge, server and ISO-TP link.
fn test_a_generated_node_answers_its_counts() {
	tmp := os.join_path(os.vtmp_dir(), 'can_errors_run_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.cp_all(os.join_path(ce_dir, 'frame_node'), tmp, true) or { panic(err) }
	os.cp(os.join_path(ce_dir, 'can_errors', 'can.v'), os.join_path(tmp, 'driver', 'can', 'can.v')) or {
		panic(err)
	}
	for d in ['gen', 'sig', 'ports'] {
		os.mkdir_all(os.join_path(tmp, d)) or { panic(err) }
	}
	ecu, dbc := os.join_path(tmp, 'ecu.toml'), os.join_path(tmp, 'bus.dbc')
	os.write_file(ecu, ce_node('frame_node') + ce_isotp + ce_did('0x0122', 'can0')) or { panic(err) }
	ce_run([ce_tool('dbc2cfg'), dbc, os.join_path(tmp, 'gen', 'dbc_gen.v')])
	ce_run([ce_tool('cfg2v'), ecu, os.join_path(tmp, 'gen', 'ecu_gen.v')])
	ce_run([ce_tool('loom2v'), ecu, dbc, os.join_path(tmp, 'sig', 'signals_gen.v'),
		os.join_path(tmp, 'ports', 'ports_gen.v'), os.join_path(tmp, 'gen', 'loom_gen.v'),
		os.join_path(tmp, 'gen', 'manifest.csv')])
	bin := os.join_path(tmp, 'app_bin')
	ce_run([@VEXE, '-cc', 'cc', '-gc', 'none', '-path', '@vlib|@vmodules|${tmp}|${@VMODROOT}',
		'-o', bin, tmp])
	out := ce_run(['timeout', '20', bin]).split_into_lines()
	assert out.filter(it.starts_with('answer ')).map(it.all_after(' ')) == ['62', '01', '22', '01',
		'02', '03', '04', '0a', '0b', '0c', '0d'], out.str()
}

fn ce_run(cmd []string) string {
	r := os.exec(cmd)
	assert r.exit_code == 0, '${cmd.join(' ')}\n${r.output}'
	return r.output
}
