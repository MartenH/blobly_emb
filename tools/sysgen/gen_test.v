module main

import os
import sysmodel

// @verifies REQ-TOPO-005, REQ-TOPO-006

// REQ-TOPO-006: a multi-bus GATEWAY node lowers to one [bus.*] per bus (each with
// its own DBC) plus the RESOLVED signal route — from/to interfaces and the concrete
// src/dst DBC frames the routed signal lives in on each bus.
fn test_gateway_lowering() {
	dir := os.join_path(os.temp_dir(), 'sysgen_gw_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""\nBU_: dom gw\nBO_ 288 SpeedFrame: 8 dom\n SG_ Speed : 0|32@1+ (1,0) [0|0] "" gw\n') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'edge.dbc'), 'VERSION ""\nBU_: gw zone\nBO_ 512 Speed_E: 8 gw\n SG_ Speed : 0|32@1+ (1,0) [0|0] "" zone\n') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'gw.toml'), '
[target]
kind    = "threadx"
tick_ms = 1
[telemetry]
enabled = true
bus     = "can0"
id      = 0x7E0
') or { panic(err) }
	sys := sysmodel.System{
		dir:   dir
		buses: [
			sysmodel.Bus{
				name:      'compute'
				interface: 'can0'
				dbc:       'compute.dbc'
			},
			sysmodel.Bus{
				name:      'edge'
				interface: 'can1'
				dbc:       'edge.dbc'
			},
		]
		nodes: [sysmodel.Node{
			name:         'gw'
			ecu:          'gw.toml'
			buses:        ['compute', 'edge']
			nm:           0x11
			has_nm_alloc: true
		}]
		routes: [sysmodel.Route{
			gateway: 'gw'
			signal:  'Speed'
			from:    'compute'
			to:      'edge'
		}]
	}
	out := generate_node(sys, sys.nodes[0]) or { panic(err) }
	assert out.contains('[bus.can0]') && out.contains('[bus.can1]'), 'one [bus.*] per bus:\n${out}'
	assert out.contains('dbc       = "compute.dbc"') && out.contains('dbc       = "edge.dbc"'), 'per-bus dbc:\n${out}'
	// the resolved route: source frame per compute.dbc, dest frame per edge.dbc.
	assert out.contains('signal = "Speed"'), 'route signal:\n${out}'
	assert out.contains('from = { bus = "can0", frame = "SpeedFrame" }'), 'resolved src frame:\n${out}'
	assert out.contains('to   = { bus = "can1", frame = "Speed_E" }'), 'resolved dst frame:\n${out}'
}

// REQ-TOPO-006 (codex #164): a routed signal in MORE THAN ONE destination frame is
// ambiguous — lowering could pick the wrong CAN id/cadence, so it's a hard error.
fn test_gateway_route_ambiguous_dst_frame() {
	dir := os.join_path(os.temp_dir(), 'sysgen_gwamb_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""\nBU_: dom gw\nBO_ 288 SpeedFrame: 8 dom\n SG_ Speed : 0|32@1+ (1,0) [0|0] "" gw\n') or {
		panic(err)
	}
	// edge DBC has Speed in TWO frames -> ambiguous
	os.write_file(os.join_path(dir, 'edge.dbc'), 'VERSION ""\nBU_: gw zone\nBO_ 512 Speed_A: 8 gw\n SG_ Speed : 0|32@1+ (1,0) [0|0] "" zone\nBO_ 513 Speed_B: 8 gw\n SG_ Speed : 0|32@1+ (1,0) [0|0] "" zone\n') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'gw.toml'), '[target]\nkind = "threadx"\ntick_ms = 1\n') or {
		panic(err)
	}
	sys := sysmodel.System{
		dir:   dir
		buses: [
			sysmodel.Bus{
				name:      'compute'
				interface: 'can0'
				dbc:       'compute.dbc'
			},
			sysmodel.Bus{
				name:      'edge'
				interface: 'can1'
				dbc:       'edge.dbc'
			},
		]
		nodes: [sysmodel.Node{
			name:         'gw'
			ecu:          'gw.toml'
			buses:        ['compute', 'edge']
			nm:           0x11
			has_nm_alloc: true
		}]
		routes: [sysmodel.Route{
			gateway: 'gw'
			signal:  'Speed'
			from:    'compute'
			to:      'edge'
		}]
	}
	if _ := generate_node(sys, sys.nodes[0]) {
		assert false, 'an ambiguous destination frame must be a generation error'
	}
}

// REQ-TOPO-004 (codex #164 r7): a gateway's generated [nm] emits the cluster
// (alive + peers) but NO misleading `bus =` line — [nm].bus only labels the
// manifest, it does not move NM's tx (NM runs on the telemetry bus). That
// telemetry-bus == primary-bus requirement is enforced in validation instead.
fn test_gateway_nm_no_misleading_bus_line() {
	dir := os.join_path(os.temp_dir(), 'sysgen_gwnm_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""\nBU_: dom gw\nBO_ 288 SpeedFrame: 8 dom\n SG_ Speed : 0|32@1+ (1,0) [0|0] "" gw\n') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'edge.dbc'), 'VERSION ""\nBU_: gw zone\nBO_ 512 Speed_E: 8 gw\n SG_ Speed : 0|32@1+ (1,0) [0|0] "" zone\n') or {
		panic(err)
	}
	// telemetry on the SECONDARY bus (can1) — NM must still pin to primary (can0)
	os.write_file(os.join_path(dir, 'gw.toml'), '[target]\nkind = "threadx"\ntick_ms = 1\n[telemetry]\nenabled = true\nbus = "can1"\nid = 0x7E0\n') or {
		panic(err)
	}
	sys := sysmodel.System{
		dir:   dir
		buses: [
			sysmodel.Bus{
				name:           'compute'
				interface:      'can0'
				dbc:            'compute.dbc'
				has_nm_cluster: true
				nm_peers_lo:    0x500
				nm_peers_hi:    0x53f
			},
			sysmodel.Bus{
				name:      'edge'
				interface: 'can1'
				dbc:       'edge.dbc'
			},
		]
		nodes: [sysmodel.Node{
			name:         'gw'
			ecu:          'gw.toml'
			buses:        ['compute', 'edge']
			nm:           0x11
			has_nm_alloc: true
		}]
		routes: [sysmodel.Route{
			gateway: 'gw'
			signal:  'Speed'
			from:    'compute'
			to:      'edge'
		}]
	}
	out := generate_node(sys, sys.nodes[0]) or { panic(err) }
	assert out.contains('alive = 0x511') && out.contains('peers = [0x500, 0x53f]'), 'gateway NM cluster emitted:\n${out}'
	assert !out.contains('bus   = "can0"'), 'no misleading [nm].bus line:\n${out}'
	assert !out.contains('demand')
	// nm_demand is lowered into [nm], whose demand requests the instances by their bits
	mut d := sys
	d.nodes[0].nm_demand = 'PowerMode'
	dout := generate_node(d, d.nodes[0]) or { panic(err) }
	assert dout.contains('[nm]\nnode  = 0x11\ndemand = "PowerMode"\n'), dout
	assert dout.count('demand') == 1, dout
	// nm_requesters is lowered into [nm] beside it
	d.nodes[0].nm_requesters = sysmodel.NmSignals{
		names: ['NmHeard']
	}
	d.nodes[0].nm_wakes = sysmodel.NmSignals{
		names: ['NmWoke']
	}
	rout := generate_node(d, d.nodes[0]) or { panic(err) }
	assert rout.contains('demand = "PowerMode"\nrequesters = "NmHeard"\nwakes = "NmWoke"\n'), rout
	// the second entry is edge's: lowered into that cluster's [[nm_bus]]
	d.buses = sys.buses.clone()
	d.buses[1].has_nm_cluster = true
	d.buses[1].nm_peers_lo = 0x600
	d.buses[1].nm_peers_hi = 0x63f
	d.nodes[0].nm_requesters = sysmodel.NmSignals{
		names: ['', 'NmHeardE']
	}
	d.nodes[0].nm_wakes = sysmodel.NmSignals{
		names: ['', 'NmWokeE']
	}
	eout := generate_node(d, d.nodes[0]) or { panic(err) }
	assert !eout.contains('requesters = "NmHeard"\n'), eout
	assert eout.contains('[[nm_bus]]\nbus   = "can1"\nalive = 0x611\npeers = [0x600, 0x63f]\nrequesters = "NmHeardE"\nwakes = "NmWokeE"\n'), eout
}

// REQ-TOPO-006: a routed signal absent from the destination DBC is a generation
// error — the re-encode has no frame.
fn test_gateway_route_signal_not_in_dst_dbc() {
	dir := os.join_path(os.temp_dir(), 'sysgen_gwbad_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""\nBU_: dom gw\nBO_ 288 SpeedFrame: 8 dom\n SG_ Speed : 0|32@1+ (1,0) [0|0] "" gw\n') or {
		panic(err)
	}
	// edge DBC has NO Speed signal
	os.write_file(os.join_path(dir, 'edge.dbc'), 'VERSION ""\nBU_: gw zone\nBO_ 512 Other_E: 8 gw\n SG_ Other : 0|32@1+ (1,0) [0|0] "" zone\n') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'gw.toml'), '[target]\nkind = "threadx"\ntick_ms = 1\n') or {
		panic(err)
	}
	sys := sysmodel.System{
		dir:   dir
		buses: [
			sysmodel.Bus{
				name:      'compute'
				interface: 'can0'
				dbc:       'compute.dbc'
			},
			sysmodel.Bus{
				name:      'edge'
				interface: 'can1'
				dbc:       'edge.dbc'
			},
		]
		nodes: [sysmodel.Node{
			name:         'gw'
			ecu:          'gw.toml'
			buses:        ['compute', 'edge']
			nm:           0x11
			has_nm_alloc: true
		}]
		routes: [sysmodel.Route{
			gateway: 'gw'
			signal:  'Speed'
			from:    'compute'
			to:      'edge'
		}]
	}
	if _ := generate_node(sys, sys.nodes[0]) {
		assert false, 'a routed signal not in the destination DBC must be a generation error'
	}
}

// codex #142 round 9: a bus without a declared [bus.*.nm] cluster must NOT emit
// an enabled [nm] — loom2v defaults a scalar-key [nm] to enabled = true with its
// default peer range, which syscheck's NM checks (gated on has_nm_cluster) never
// validate. sysgen must disable NM explicitly for such a bus.
fn test_generated_nm_disabled_without_cluster() {
	dir := os.join_path(os.temp_dir(), 'sysgen_nocluster_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'n.toml'), '
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "t" # trailing comment (vlang/v#27684)
[target]
kind    = "threadx"
tick_ms = 1
[telemetry]
enabled = true
bus     = "can0"
id      = 0x7E0
') or { panic(err) }
	sys := sysmodel.System{
		dir:   dir
		buses: [sysmodel.Bus{
			name:      'compute'
			interface: 'can0'
		}] // no nm cluster on this bus
		nodes: [sysmodel.Node{
			name:         'n'
			ecu:          'n.toml'
			buses:        ['compute']
			nm:           0x11
			has_nm_alloc: true
		}]
	}
	out := generate_node(sys, sys.nodes[0]) or { panic(err) }
	assert out.contains('enabled = false'), 'a bus without an NM cluster must disable NM:\n${out}'
	assert !out.contains('peers ='), 'no cluster -> no peers range emitted:\n${out}'
}

// the inverse: a bus WITH a cluster emits the enabled NM (alive + peers), never
// the disabling line.
fn test_generated_nm_enabled_with_cluster() {
	dir := os.join_path(os.temp_dir(), 'sysgen_cluster_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'n.toml'), '
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "t" # trailing comment (vlang/v#27684)
[target]
kind    = "threadx"
tick_ms = 1
[telemetry]
enabled = true
bus     = "can0"
id      = 0x7E0
') or { panic(err) }
	sys := sysmodel.System{
		dir:   dir
		buses: [sysmodel.Bus{
			name:           'compute'
			interface:      'can0'
			has_nm_cluster: true
			nm_peers_lo:    0x500
			nm_peers_hi:    0x53f
		}]
		nodes: [sysmodel.Node{
			name:         'n'
			ecu:          'n.toml'
			buses:        ['compute']
			nm:           0x11
			has_nm_alloc: true
		}]
	}
	out := generate_node(sys, sys.nodes[0]) or { panic(err) }
	assert out.contains('peers = [0x500, 0x53f]'), 'a cluster bus emits the peer range:\n${out}'
	assert !out.contains('enabled = false'), 'a cluster bus must not disable NM:\n${out}'
}

// REQ-COM-008, REQ-E2E-002: a CAN receiver of a frame its bus's DBC declares E2E-protected gets the
// bridge's receive status and lost count on the lowered signal, as a someip E2E receiver does —
// loom2v refuses a received E2E frame whose signals carry no status, so without this a system could
// not declare one. An unprotected frame's receiver gets the value alone.
fn test_a_can_receiver_of_an_e2e_frame_gets_its_status() {
	dir := os.join_path(os.temp_dir(), 'sysgen_rxe2e_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'edge.dbc'), 'VERSION ""\nBU_: src zone\n' +
		'BO_ 296 CmdFrame: 8 src\n SG_ Cmd : 0|16@1+ (1,0) [0|1000] "" zone\n SG_ CmdCrc : 16|8@1+ (1,0) [0|255] "" zone\n SG_ CmdCtr : 24|4@1+ (1,0) [0|15] "" zone\n' +
		'BO_ 297 PlainFrame: 8 src\n SG_ Plain : 0|32@1+ (1,0) [0|0] "" zone\n' +
		'BA_DEF_ BO_ "E2ECounterSignal" STRING;\nBA_DEF_ BO_ "E2ECrcSignal" STRING;\nBA_DEF_ BO_ "E2EProfile" STRING;\nBA_DEF_ BO_ "E2EDataId" INT 0 65535;\nBA_DEF_ BO_ "E2ETimeout" INT 0 65535;\n' +
		'BA_ "E2ECounterSignal" BO_ 296 "CmdCtr";\nBA_ "E2ECrcSignal" BO_ 296 "CmdCrc";\nBA_ "E2EProfile" BO_ 296 "P01";\nBA_ "E2EDataId" BO_ 296 85;\nBA_ "E2ETimeout" BO_ 296 300;\n') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'zone.toml'), '
[[partition]]
name = "front"
core = 0

  [[partition.thread]]
  name = "t"

[[fb]]
name   = "Mon"
thread = "t"

  [[fb.handler]]
  name      = "on_50ms"
  period_ms = 50
  reads     = ["Cmd", "Plain"] # trailing comment terminates the nested block (vlang/v#27684)
') or {
		panic(err)
	}
	sys := sysmodel.System{
		dir:     dir
		buses:   [sysmodel.Bus{
			name:      'edge'
			interface: 'can1'
			dbc:       'edge.dbc'
		}]
		nodes:   [sysmodel.Node{
			name:  'zone'
			ecu:   'zone.toml'
			buses: ['edge']
		}]
		signals: [sysmodel.SysSignal{
			name:     'Cmd'
			fields:   {
				'level': 'u16'
			}
			producer: 'src'
			bus:      'edge'
			frame:    'CmdFrame'
		}, sysmodel.SysSignal{
			name:     'Plain'
			fields:   {
				'v': 'u32'
			}
			producer: 'src'
			bus:      'edge'
			frame:    'PlainFrame'
		}]
	}
	out := generate_node(sys, sys.nodes[0]) or { panic(err) }
	cmd := out.all_after('name   = "Cmd"').all_before('[[')
	assert cmd.contains('status = "RxStatus"') && cmd.contains('lost = "u32"'), out
	assert cmd.contains('level = "u16"'), out
	plain := out.all_after('name   = "Plain"').all_before('[[')
	assert !plain.contains('RxStatus') && !plain.contains('lost'), out
}

// a receive deadline (`rx_timeout_ms`, Q7) reaches every reader: `status` on the signal and one rx
// [[frame]] per frame carrying it; E2E keeps its `lost`; a signal without one gets neither
fn test_a_can_receiver_of_a_signal_with_a_deadline_gets_its_status_and_frame() {
	dir := os.join_path(os.temp_dir(), 'sysgen_rxdl_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'edge.dbc'), 'VERSION ""\nBU_: src zone\n' +
		'BO_ 272 ModeFrame: 8 src\n SG_ ModeA : 0|16@1+ (1,0) [0|0] "" zone\n SG_ ModeB : 16|16@1+ (1,0) [0|0] "" zone\n' +
		'BO_ 296 CmdFrame: 8 src\n SG_ Cmd : 0|16@1+ (1,0) [0|1000] "" zone\n SG_ CmdCrc : 16|8@1+ (1,0) [0|255] "" zone\n SG_ CmdCtr : 24|4@1+ (1,0) [0|15] "" zone\n' +
		'BO_ 297 PlainFrame: 8 src\n SG_ Plain : 0|32@1+ (1,0) [0|0] "" zone\n' +
		'BA_DEF_ BO_ "E2ECounterSignal" STRING;\nBA_DEF_ BO_ "E2ECrcSignal" STRING;\nBA_DEF_ BO_ "E2EProfile" STRING;\nBA_DEF_ BO_ "E2EDataId" INT 0 65535;\nBA_DEF_ BO_ "E2ETimeout" INT 0 65535;\n' +
		'BA_ "E2ECounterSignal" BO_ 296 "CmdCtr";\nBA_ "E2ECrcSignal" BO_ 296 "CmdCrc";\nBA_ "E2EProfile" BO_ 296 "P01";\nBA_ "E2EDataId" BO_ 296 85;\nBA_ "E2ETimeout" BO_ 296 300;\n') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'zone.toml'), '
[[partition]]
name = "front"
core = 0

  [[partition.thread]]
  name = "t"

[[fb]]
name   = "Mon"
thread = "t"

  [[fb.handler]]
  name      = "on_50ms"
  period_ms = 50
  reads     = ["ModeA", "ModeB", "Cmd", "Plain"] # trailing comment terminates the nested block (vlang/v#27684)
') or {
		panic(err)
	}
	sig := fn (name string, frame string, deadline int) sysmodel.SysSignal {
		return sysmodel.SysSignal{
			name:           name
			fields:         {
				'v': 'u32'
			}
			producer:       'src'
			bus:            'edge'
			frame:          frame
			has_rx_timeout: deadline > 0
			rx_timeout_raw: deadline
			rx_timeout_ms:  deadline
		}
	}
	sys := sysmodel.System{
		dir:     dir
		buses:   [sysmodel.Bus{
			name:      'edge'
			interface: 'can1'
			dbc:       'edge.dbc'
		}]
		nodes:   [sysmodel.Node{
			name:  'zone'
			ecu:   'zone.toml'
			buses: ['edge']
		}]
		signals: [sig('ModeA', 'ModeFrame', 300), sig('ModeB', 'ModeFrame', 300),
			sig('Cmd', 'CmdFrame', 400), sig('Plain', 'PlainFrame', 0)]
	}
	out := generate_node(sys, sys.nodes[0]) or { panic(err) }
	for name in ['ModeA', 'ModeB'] {
		assert out.all_after('name   = "${name}"').all_before('[[').contains('status = "RxStatus"'), out
	}
	assert !out.all_after('name   = "ModeA"').all_before('[[').contains('lost'), out
	assert out.count('name = "ModeFrame"') == 1, out
	assert out.all_after('name = "ModeFrame"').all_before('\n\n').contains('rx   = { timeout_ms = 300 }'), out
	cmd := out.all_after('name   = "Cmd"').all_before('[[')
	assert cmd.contains('status = "RxStatus"') && cmd.contains('lost = "u32"'), out
	assert out.all_after('name = "CmdFrame"').all_before('\n\n').contains('rx   = { timeout_ms = 400 }'), out
	plain := out.all_after('name   = "Plain"').all_before('[[')
	assert !plain.contains('RxStatus'), out
	assert !out.contains('name = "PlainFrame"'), out
}

// two-image node for the partition tests: `own` is the owner image, `sat` a satellite image.
fn two_image_node(dir string, fbs []string) sysmodel.System {
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""\nBU_: dom src\n' +
		'BO_ 288 SpeedFrame: 4 dom\n SG_ Speed : 0|32@1+ (1,0) [0|0] "" src\n' +
		'BO_ 289 CmdFrame: 4 src\n SG_ Cmd : 0|32@1+ (1,0) [0|0] "" dom\n') or { panic(err) }
	os.write_file(os.join_path(dir, 'dom.toml'), '
[[partition]]
name = "own"
core = 0

  [[partition.thread]]
  name = "t0"

[[partition]]
name  = "sat"
core  = 1
image = "../m4"

  [[partition.thread]]
  name = "t1"
' + fbs.join('\n')) or {
		panic(err)
	}
	return sysmodel.System{
		dir:     dir
		buses:   [sysmodel.Bus{
			name:      'compute'
			interface: 'can0'
			dbc:       'compute.dbc'
		}]
		nodes:   [sysmodel.Node{
			name:  'dom'
			ecu:   'dom.toml'
			buses: ['compute']
		}]
		signals: [sysmodel.SysSignal{
			name:     'Speed'
			fields:   {
				'v': 'u32'
			}
			producer: 'dom'
			bus:      'compute'
			frame:    'SpeedFrame'
		}, sysmodel.SysSignal{
			name:     'Cmd'
			fields:   {
				'v': 'u32'
			}
			producer: 'src'
			bus:      'compute'
			frame:    'CmdFrame'
		}]
	}
}

fn fb_block(name string, thr string, rw string) string {
	return '
[[fb]]
name   = "${name}"
thread = "${thr}"

  [[fb.handler]]
  name      = "on_10ms"
  period_ms = 10
  ${rw} # trailing comment terminates the nested block (vlang/v#27684)
'
}

// REQ-TOPO-005: a produced signal takes its WRITER partition — a satellite FB reading it, declared
// after the owner FB writing it, does not move the TX `from`.
fn test_a_satellite_reader_does_not_move_the_tx_from() {
	dir := os.join_path(os.temp_dir(), 'sysgen_txfrom_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	sys := two_image_node(dir, [fb_block('Ctl', 't0', 'writes = ["Speed"]'),
		fb_block('Probe', 't1', 'reads  = ["Speed"]')])
	out := generate_node(sys, sys.nodes[0]) or { panic(err) }
	speed := out.all_after('name   = "Speed"').all_before('[[')
	assert speed.contains('from   = "own"') && speed.contains('to     = "can0"'), out
}

// REQ-TOPO-005: a bus RX signal read on both images is one [[signal]] whose `to` is the owner-image
// reader, whichever FB is declared first.
fn test_a_bus_rx_signal_read_on_both_images_goes_to_the_owner() {
	dir := os.join_path(os.temp_dir(), 'sysgen_rxboth_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	writer := fb_block('Out', 't0', 'writes = ["Speed"]')
	own := fb_block('Ctl', 't0', 'reads  = ["Cmd"]')
	sat := fb_block('Probe', 't1', 'reads  = ["Cmd"]')
	for fbs in [[writer, own, sat], [writer, sat, own]] {
		sys := two_image_node(dir, fbs)
		out := generate_node(sys, sys.nodes[0]) or { panic(err) }
		assert out.count('name   = "Cmd"') == 1, out
		cmd := out.all_after('name   = "Cmd"').all_before('[[')
		assert cmd.contains('from   = "can0"') && cmd.contains('to     = "own"'), out
	}
}

// @verifies REQ-TOPO-014
// lower_isotp writes a node's diag allocation under its [isotp] header when that states no ids —
// as the allocation states them — and leaves every other node's text as authored
fn test_the_diag_allocation_is_lowered_into_an_isotp_that_states_no_ids() {
	lowered := sysmodel.IsotpConn{
		iface:      'can0'
		ids_stated: false
		lowered:    true
	}
	std := sysmodel.Node{
		name: 'n'
		diag: sysmodel.Diag{
			req: 0x7A0
			rsp: 0x7A8
		}
		view: sysmodel.NodeView{
			isotp_conns: [lowered]
		}
	}
	text := '[uds]\ns3_ms = 5000\n\n[ isotp ] # the server\nbus = "can0"\nbs  = 8\n'
	assert lower_isotp(std, text)! == '[uds]\ns3_ms = 5000\n\n[ isotp ] # the server\n# lowered by sysgen from the node\'s diag in system.toml (REQ-TOPO-014)\nrx_id = 0x7A0\ntx_id = 0x7A8\nbus = "can0"\nbs  = 8\n'
	ext := sysmodel.Node{
		...std
		diag: sysmodel.Diag{
			req: 0x18DA10F1
			rsp: 0x18DAF110
			ext: true
		}
	}
	assert lower_isotp(ext, '[isotp]\nbus = "can0"')!.contains('rx_id = 0x18DA10F1\ntx_id = 0x18DAF110\next = true\nbus')
	// an ext and a functional_id the [isotp] states beside the allocation stay as authored: ext
	// written once
	kept := sysmodel.Node{
		...ext
		view: sysmodel.NodeView{
			isotp_conns: [sysmodel.IsotpConn{
				...lowered
				functional_stated: true
				ext_stated:        true
				ext_authored:      true
			}]
		}
	}
	both := lower_isotp(kept, '[isotp]\nbus = "can0"\next = true\nfunctional_id = 0x18DB33F1')!
	assert both.count('ext = true') == 1, both
	assert both.contains('tx_id = 0x18DAF110\nbus = "can0"\next = true\nfunctional_id = 0x18DB33F1'), both
	fixed := sysmodel.Node{
		...std
		diag: sysmodel.Diag{
			req:   0x18DA10F1
			rsp:   0x18DAF110
			ext:   true
			fixed: true
			sa:    0x10
			ta:    0xF1
		}
	}
	got := lower_isotp(fixed, '[isotp]\nbus = "can0"')!
	assert got.contains('addressing = "normal_fixed"\nsa = 0x10\nta = 0xF1\nbus'), got
	assert !got.contains('functional_ta') && !got.contains('rx_id')
	// a node whose [isotp] states its ids: as authored
	stated := sysmodel.Node{
		...std
		view: sysmodel.NodeView{
			isotp_conns: [sysmodel.IsotpConn{
				iface: 'can0'
				rx_id: 0x7A0
				tx_id: 0x7A8
			}]
		}
	}
	assert lower_isotp(stated, text)! == text
	// no table header to write under (a dotted or inline [isotp]): refused, saying so
	if r := lower_isotp(std, 'isotp.bus = "can0"\n') {
		assert false, 'lowered without a header: ${r}'
	} else {
		assert err.msg().contains('its [isotp] states no ids, and sysgen lowers its diag allocation under an `[isotp]` table header'), err.msg()
	}
}
