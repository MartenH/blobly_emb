module main

import os
import tools.sysmodel

// @verifies REQ-PLACE-012 REQ-PLACE-016 REQ-MPU-017 REQ-MPU-022
// A CAN bus the second core drives: loom2v run on testdata/two_core with `can1` on the satellite's core
// and a frame of every kind on it. scripts/glue_link_check.sh cross-builds and links such a node.

const second_bus_dbc = '
BO_ 768 BodyCmd: 4 Tester
 SG_ BodyCmd : 0|32@1+ (1,0) [0|4294967295] "" SUT

BO_ 769 Pedal: 8 Tester
 SG_ PedalPos : 0|32@1+ (1,0) [0|4294967295] "" SUT
 SG_ PedalRate : 32|32@1- (1,0) [-2147483648|2147483647] "" SUT

BO_ 770 DriveCmd: 4 Tester
 SG_ DriveCmd : 0|32@1+ (1,0) [0|4294967295] "" SUT

BO_ 771 Gear: 2 Tester
 SG_ Gear : 0|16@1+ (1,0) [0|65535] "" SUT

BO_ 772 BodyStatus: 4 SUT
 SG_ BodyStatus : 0|32@1+ (1,0) [0|4294967295] "" Tester

BO_ 773 DriveStatus: 4 SUT
 SG_ DriveStatus : 0|32@1+ (1,0) [0|4294967295] "" Tester
'

fn u32_signal(name string, from string, to string) string {
	return '\n[[signal]]\nname   = "${name}"\nfields = { v = "u32" }\nfrom   = "${from}"\nto     = "${to}"\n'
}

// second_bus: BodyCmd and the two signals of Pedal are the satellite's alone, DriveCmd the owner's,
// Gear both's; BodyStatus is written on the satellite and DriveStatus on the owner.
fn second_bus(src string) string {
	mut s := must_replace(src, '[[partition]]\nname    = "app"', '[bus.can1]\ninterface = "vcan1"\nfd        = false\ncore      = 1\n\n[[partition]]\nname    = "app"')
	s = must_replace(s, 'writes    = ["M4Count"]', 'reads     = ["BodyCmd", "PedalPos", "PedalRate", "Gear"]\nwrites    = ["M4Count", "BodyStatus"]')
	s = must_replace(s, '  reads     = ["Command", "LoadCmd"]\n  writes    = ["LoadCmd"]', '  reads     = ["Command", "LoadCmd", "DriveCmd", "Gear"]\n  writes    = ["LoadCmd", "DriveStatus"]')
	s += u32_signal('BodyCmd', 'can1', 'm4') + u32_signal('PedalPos', 'can1', 'm4')
	s += u32_signal('PedalRate', 'can1', 'm4').replace('"u32"', '"i32"')
	s += u32_signal('DriveCmd', 'can1', 'app') + u32_signal('Gear', 'can1', 'app').replace('"u32"', '"u16"')
	s += u32_signal('BodyStatus', 'm4', 'can1') + u32_signal('DriveStatus', 'app', 'can1')
	s += '\n[[frame]]\nname = "BodyStatus"\nbus  = "can1"\ntx   = { mode = "cyclic", cycle_ms = 100 }\n'
	s += '\n[[frame]]\nname = "DriveStatus"\nbus  = "can1"\ntx   = { mode = "cyclic", cycle_ms = 50 }\n'
	return s
}

fn must_replace(s string, old string, new string) string {
	assert s.count(old) == 1, 'anchor not unique: ${old}'
	return s.replace(old, new)
}

struct Gen {
	code   int
	output string
	owner  string // the owner's gen/loom_gen.v
	sat    string // the satellite image's
	codec  string // the satellite image's gen/dbc_gen.v
	build  string // its gen/loom_build.mk
	own_mk string // the owner's
	cells  string // its gen/ioc_cells.h
	header string // gen/xcore_gen.h
	map    string // the trace manifest
}

// on_second_bus: loom2v on a scratch copy of the node, `edit`ed
fn on_second_bus(name string, edit fn (string) string) Gen {
	tmp := os.join_path(os.vtmp_dir(), 'satcomm_${name}_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	defer {
		os.rmdir_all(tmp) or {}
	}
	ex := os.join_path(tmp, 'two_core')
	os.mkdir_all(ex) or { panic(err) }
	from := os.join_path(@DIR, 'testdata', 'two_core')
	ecu := os.join_path(ex, 'ecu.toml')
	os.write_file(ecu, edit(os.read_file(os.join_path(from, 'ecu.toml')) or { panic(err) })) or {
		panic(err)
	}
	dbc := os.join_path(ex, 'bus.dbc')
	frames := os.read_file(os.join_path(from, 'bus.dbc')) or { panic(err) }
	os.write_file(dbc, must_replace(frames, '\nBA_DEF_ BO_ "GenMsgCycleTime"', '${second_bus_dbc}\nBA_DEF_ BO_ "GenMsgCycleTime"')) or {
		panic(err)
	}
	owner := os.join_path(tmp, 'gen.v')
	bin := sysmodel.tool_binary('loom2v') or { panic(err) }
	r := os.exec([bin, ecu, dbc, os.join_path(tmp, 'sig.v'), os.join_path(tmp, 'ports.v'), owner,
		os.join_path(tmp, 'manifest.csv')])
	sat := os.join_path(tmp, 'two_core_m4', 'gen')
	return Gen{
		code:   r.exit_code
		output: r.output
		owner:  os.read_file(owner) or { '' }
		sat:    os.read_file(os.join_path(sat, 'loom_gen.v')) or { '' }
		codec:  os.read_file(os.join_path(sat, 'dbc_gen.v')) or { '' }
		build:  os.read_file(os.join_path(sat, 'loom_build.mk')) or { '' }
		own_mk: os.read_file(os.join_path(tmp, 'loom_build.mk')) or { '' }
		cells:  os.read_file(os.join_path(sat, 'ioc_cells.h')) or { '' }
		header: os.read_file(os.join_path(tmp, 'xcore_gen.h')) or { '' }
		map:    os.read_file(os.join_path(tmp, 'manifest.csv')) or { '' }
	}
}

// between: the text of `s` from `a` to the next `b`
fn between(s string, a string, b string) string {
	assert s.contains(a), 'no "${a}"'
	return s.all_after(a).all_before(b)
}

fn refused(name string, why string, edit fn (string) string) {
	r := on_second_bus(name, edit)
	assert r.code != 0, '${name} was generated'
	assert r.output.contains(why), r.output
}

fn test_the_satellite_has_a_comm_thread_of_its_own() {
	r := on_second_bus('thread', second_bus)
	assert r.code == 0, r.output
	// it opens the controller of its bus, and takes a received frame at once
	entry := between(r.sat, 'fn comm_thread_entry(_ u32) {', '\n}\n')
	assert entry.contains("if !ch.open('1', false) {")
	assert entry.contains('C.comm_rx_irq_enable_idx(1)')
	assert entry.contains('C.comm_rx_wait(1)')
	// the first of its threads, above the application's, on the lifecycle's list and in the manifest
	create := between(r.sat, 'fn tx_application_define(_ voidptr) {', '\n}\n')
	assert create.index("c'comm'")? < create.index("c'm4_app'")?
	assert create.contains('&g_comm_stack[0], u32(g_comm_stack.len), u32(10), u32(10), u32(0), u32(1))')
	assert r.sat.contains('return g_life_up_comm && g_life_up_m4_app && g_life_up_m4_stress')
	assert r.map.contains('\nthread,1,comm,1,10\nthread,2,m4_app,1,11\nthread,3,m4_stress,1,12\n')
	// and the owner no longer opens that controller
	assert !r.owner.contains("open('1'")
	assert r.owner.contains("open('0'")
}

fn test_each_core_decodes_the_frames_its_function_blocks_read() {
	r := on_second_bus('decode', second_bus)
	assert r.code == 0, r.output
	sat := between(r.sat, 'fn comm_thread_entry(_ u32) {', '\n}\n')
	// BodyCmd and Pedal are the satellite's alone: its cells, two signals of a frame as one value
	assert sat.contains('v_body_cmd.v = u32(body_cmd_body_cmd_raw(rx.data))')
	assert sat.contains('f_rx_can1_pedal_to_m4_app.v_pedal_rate = v_pedal_rate.v')
	assert !r.owner.contains('body_cmd_id') && !r.owner.contains('pedal_id')
	// DriveCmd is the owner's, Gear both's: both cross, whole and before they are decoded here
	cross := between(sat, 'for ch.recv(mut rx) { // bus can1', 'C.xcore_uq_push(')
	assert cross.contains('rx.id == drive_cmd_id && rx.len == drive_cmd_dlc && rx.ext == false')
	assert cross.contains('rx.id == gear_id && rx.len == gear_dlc && rx.ext == false')
	assert !cross.contains('body_cmd_id') && !cross.contains('pedal_id')
	assert !sat.contains('v_drive_cmd')
	assert sat.contains('v_gear.v = u16(gear_gear_raw(rx.data))')
	assert sat.contains('C.xcore_doorbell_ring()')
	// the owner takes what crossed through the arms of its receive path, id, length and format asked
	assert r.owner.contains('for _ in 0 .. 32 { // a queue full at most: the other core cannot hold this thread\n\t\t\tif C.xcore_uq_pop(xq_ring_raw_can1_up')
	take := between(r.owner, 'C.xcore_uq_pop(xq_ring_raw_can1_up', '// pass: tick')
	assert take.contains('g_raw_can1_up_lost += raw_can1_up_lost')
	assert take.contains('if rx.id == drive_cmd_id && rx.len == drive_cmd_dlc && rx.ext == false {')
	assert take.contains('v_gear.v = u16(gear_gear_raw(rx.data))')
	// the satellite's image has the node's codec
	assert r.codec.contains('body_cmd_id') && r.codec.contains('gear_id')
}

fn test_a_frame_is_built_where_what_it_needs_is() {
	r := on_second_bus('build', second_bus)
	assert r.code == 0, r.output
	// BodyStatus is written on the satellite and plain: built and sent there, by the owner's template
	assert r.sat.contains('fn comm_tx_body_status(mut st Comm_state, mut ch can.Channel, now u64) {')
	assert !r.owner.contains('comm_tx_body_status')
	// DriveStatus is the owner's: built there, with the queue in the controller's place, which the
	// satellite puts on the wire
	assert r.owner.contains('fn comm_tx_drive_status(mut st Comm_state, mut ch SatTx_can1, now u64) {')
	assert r.owner.contains('comm_tx_drive_status(mut st, mut sat_tx_can1, ')
	assert r.owner.contains('\tg_sat_tx_can1  SatTx_can1') // bss, or V3 moves it to the heap
	assert !r.sat.contains('comm_tx_drive_status')
	assert r.sat.contains('for _ in 0 .. 16 { // a queue full at most: the other core cannot hold this thread\n\t\t\tif !ch.tx_ready() || C.xcore_oq_pop(xq_ring_raw_can1_down')
	// ... and no more bytes than the item holds, whatever length it says
	send := between(r.sat, 'if !ch.tx_ready() || C.xcore_oq_pop(', 'ch.send(g_comm_tx)')
	assert send.contains('if raw_can1_down.len > 4 {\n\t\t\t\tg_raw_can1_down_unsent++\n\t\t\t\tcontinue\n')
	// what an earlier run of this core left is thrown away, a queue full at most
	assert r.sat.contains('\tfor _ in 0 .. 16 {\n\t\tif C.xcore_oq_pop(xq_ring_raw_can1_down')
	// it builds one only when the satellite can send it now: said last in each pass, and not at start
	taking := 'C.xcore_oq_taking(xq_ring_raw_can1_down, xq_end_raw_can1_down, '
	entry := between(r.sat, 'fn comm_thread_entry(_ u32) {', '\n}\n')
	assert entry.all_before('\n\tfor {\n').contains('\t${taking}0)\n')
	assert entry.trim_space().ends_with('${taking}if tx_on && ch.tx_ready() { 1 } else { 0 })\n\t\tC.watch_pass(u32(1)) // for the watchdog: a pass is made\n\t}')
	assert between(r.owner, 'fn (t &SatTx_can1) tx_ready() bool {', '}').contains('C.xcore_oq_room(xq_ring_raw_can1_down')

	// E2E has one counter a frame, the owner's: it reads the satellite's signal across the cores
	e2e := on_second_bus('build_e2e', fn (src string) string {
		s := must_replace(second_bus(src), 'tx   = { mode = "cyclic", cycle_ms = 100 }\n\n[[frame]]\nname = "DriveStatus"', 'tx   = { mode = "cyclic", cycle_ms = 100 }\ne2e  = { data_id = 0x43, crc_pos = 2, counter_pos = 3 }\n\n[[frame]]\nname = "DriveStatus"')
		return must_replace(s, 'name   = "BodyStatus"\nfields = { v = "u32" }', 'name   = "BodyStatus"\nfields = { v = "u16" }')
	})
	assert e2e.code == 0, e2e.output
	assert e2e.owner.contains('fn comm_tx_body_status(mut st Comm_state, mut ch SatTx_can1, now u64) {')
	assert !e2e.sat.contains('comm_tx_body_status') && !e2e.sat.contains('import comm.e2e')

	// so does NM, which goes by the networks' demand
	need := on_second_bus('build_demand', fn (src string) string {
		return must_replace(second_bus(src), 'alive = 0x513 ', 'demand = "BodyStatus"\nalive = 0x513 ')
	})
	assert need.code == 0, need.output
	assert need.owner.contains('fn comm_tx_body_status(mut st Comm_state, mut ch SatTx_can1, now u64) {')
	assert need.owner.contains(', 1, &g_commx_body_status[0], &g_commx_body_status[1])')
	assert !need.sat.contains('comm_tx_body_status')
}

fn test_silence_reaches_the_other_cores_bus() {
	// 0x28 and the network's sleep, one word a pass; before the first the satellite sends nothing
	r := on_second_bus('gate', fn (src string) string {
		return second_bus(src) + diag_keys
	})
	assert r.code == 0, r.output
	gate := between(r.owner, 'mut sat_gate := u32(0)', 'C.xcore_opub_n(')
	assert gate.contains('if g_diag.server.rx_enabled() {\n\t\t\tsat_gate |= 1')
	assert gate.contains('if g_diag.server.tx_enabled() {\n\t\t\tsat_gate |= 2')
	assert gate.contains('if nm_up {\n\t\t\tsat_gate |= 4')
	assert r.sat.contains('gated := if C.xcore_down_read(u32(0), u32(1), &gate[0]) != 0 { gate[2] } else { u32(0) }')
	assert r.sat.contains('tx_on := gated & 6 == 6')
	// one gate for both buses: 0x28 is served for all of them, and for one of them refused
	assert r.owner.contains('.all_networks = true')
	assert !r.owner.contains('single_network = true')

	// ... and not at all beside Ethernet, whose frames no gate holds
	mut m := Model{}
	m.target.on, m.target.threadx = true, true
	m.part.bus_part['can1'] = 'm4'
	assert diag_unbuilt(m, 0x28) == ''
	m.eth = 'eth0'
	assert diag_unbuilt(m, 0x28).contains('Ethernet')

	// a node with neither a diagnostic server nor a network to sleep has nothing to say
	plain := on_second_bus('nogate', fn (src string) string {
		mut s := must_replace(second_bus(src), 'persist = "now"\n', '')
		for section in ['nm', 'nvm'] {
			s = must_replace(s, '[${section}]' + between(s, '[${section}]', '\n['), '')
		}
		return s
	})
	assert plain.code == 0, plain.output
	assert !plain.owner.contains('sat_gate') && !plain.sat.contains('gated')
}

const diag_keys = '\n[isotp]\nbus   = "can0"\nrx_id = 0x7A0\ntx_id = 0x7A8\n'

fn test_the_board_says_whether_its_second_core_has_a_controller() {
	r := on_second_bus('board', second_bus)
	assert r.build.contains('ifneq ($(BOARD_SAT_CAN),1)\n$(error bus "can1" is on the core of partition "m4"')
	for src in ['comm_glue.c', '$(BOARD_CAN_GLUE)', 'driver/can/can_backend.c'] {
		assert r.build.contains(src), '${src} is not linked'
	}
	// which one it drives, for both images: the owner clocks it, routes its interrupt and leaves it alone
	for mk in [r.build, r.own_mk] {
		assert mk.split_into_lines().filter(it.starts_with('LOOM_SAT_CANS')) == ['LOOM_SAT_CANS := 2'], mk
	}
	// a satellite with no bus asks for none of it, and neither core's code has any of the above
	bare := on_second_bus('without', fn (src string) string {
		return src
	})
	assert bare.code == 0, bare.output
	assert !bare.build.contains('BOARD_SAT_CAN') && !bare.build.contains('can_backend.c')
	assert bare.own_mk.contains('LOOM_VDEFS') && !bare.own_mk.contains('LOOM_SAT_CANS') && !bare.build.contains('LOOM_SAT_CANS')
	assert !bare.sat.contains('comm_thread_entry') && !bare.owner.contains('raw_can')
}

fn test_whether_the_chip_holds_the_cores_apart_is_in_both_images() {
	on := on_second_bus('protected', fn (src string) string {
		return must_replace(second_bus(src), '[target]\n', '[target]\ncore_protection = true\n')
	})
	assert on.code == 0, on.output
	off := on_second_bus('unprotected', fn (src string) string {
		return must_replace(src, '[target]\n', '[target]\ncore_protection = false\n')
	})
	assert off.code == 0, off.output
	for mk in [on.build, on.own_mk, off.build, off.own_mk] {
		// a board with nothing to hold them apart refuses either word
		assert mk.contains('ifneq ($(BOARD_CORE_PROTECTION),1)\n$(error [target] core_protection is stated'), mk
	}
	for mk in [on.build, on.own_mk] {
		assert mk.contains('LOOM_CORE_PROTECTION := 1\n'), mk
	}
	for mk in [off.build, off.own_mk] {
		assert mk.contains('LOOM_CORE_PROTECTION := 0\n'), mk
	}
	// a node that says nothing leaves it to the board
	silent := on_second_bus('silent', second_bus)
	assert !silent.build.contains('CORE_PROTECTION') && !silent.own_mk.contains('CORE_PROTECTION')

	refused('openbus', 'bus "can1" is on the second core, and [target] core_protection = false', fn (src string) string {
		return must_replace(second_bus(src), '[target]\n', '[target]\ncore_protection = false\n')
	})
	// a second core with a hand-written image has the board's protection too, so its node may leave it off
	by_hand := on_second_bus('byhand', fn (src string) string {
		return must_replace(must_replace(src, 'image = "../two_core_m4"', 'external = true\nwatched  = true'), '[target]\n', '[target]\ncore_protection = false\n')
	})
	assert by_hand.code == 0, by_hand.output
	assert by_hand.own_mk.contains('LOOM_CORE_PROTECTION := 0\n'), by_hand.own_mk
	refused('onecore', 'no [[partition]] has its own `image` or is `external`', fn (src string) string {
		return must_replace(must_replace(src, 'image = "../two_core_m4"', ''), '[target]\n', '[target]\ncore_protection = true\n')
	})
}

fn test_a_queued_signal_comes_from_either_cores_bus() {
	r := on_second_bus('queued', fn (src string) string {
		mut s := must_replace(second_bus(src), 'reads     = ["BodyCmd", ', 'reads     = [')
		s = must_replace(s, 'name   = "BodyCmd"\n', 'name   = "BodyCmd"\nqueue  = 8\n')
		return must_replace(s, 'writes    = ["M4Count", "BodyStatus"]\n', 'writes    = ["M4Count", "BodyStatus"]\n\n[[fb.handler]]\nname  = "on_cmd"\non    = "BodyCmd"\nreads = ["BodyCmd"]\n')
	})
	assert r.code == 0, r.output
	assert between(r.sat, 'fn comm_thread_entry(_ u32) {', '\n}\n').contains('evq.push(evq_off_body_cmd, 8, ')
}

fn test_what_a_satellites_bus_does_not_serve_is_refused() {
	refused('telemetry', '[telemetry] is on bus "can1"', fn (src string) string {
		return must_replace(second_bus(src), 'bus       = "can0"\nid        = 0x7E0', 'bus       = "can1"\nid        = 0x7E0')
	})
	refused('trace', '[trace] is on bus "can1"', fn (src string) string {
		return must_replace(second_bus(src), 'bus            = "can0"', 'bus            = "can1"')
	})
	refused('shell', '[shell] is on bus "can1"', fn (src string) string {
		return must_replace(second_bus(src), 'bus = "can0"\nin ', 'bus = "can1"\nin ')
	})
	refused('isotp', '[isotp] is on bus "can1"', fn (src string) string {
		return second_bus(src) + diag_keys.replace('can0', 'can1')
	})
	refused('nm', '[nm] is on bus "can1"', fn (src string) string {
		return must_replace(second_bus(src), '[nm]\n', '[nm]\nbus = "can1"\n')
	})
	// the driver of that bus counts in the second core's image, which the diagnostic server does not read
	refused('counts', '0x122 can_errors = "can1": the second core drives that bus', fn (src string) string {
		return second_bus(src) + '\n[[did]]\nid         = 0x0122\ncan_errors = "can1"\n'
	})
	refused('commname', 'its own thread "comm" needs another name', fn (src string) string {
		return second_bus(src).replace('"m4_stress"', '"comm"')
	})
}

fn test_a_core_that_cannot_drive_a_bus_is_refused() {
	refused('nocore', 'bus "can1" is on core 2, which runs no partition of this node', fn (src string) string {
		return must_replace(second_bus(src), 'fd        = false\ncore      = 1', 'fd        = false\ncore      = 2')
	})
	refused('handwritten', 'is a hand-written satellite', fn (src string) string {
		return must_replace(second_bus(src), 'image = "../two_core_m4"', 'external = true\nwatched  = true')
	})
	refused('third', 'a frame crosses to the owner image, not from one satellite to another', fn (src string) string {
		return second_bus(src) + third_core + 'reads     = ["Gear"]\n'
	})
	// both would acknowledge the owner's layout in one cell
	refused('producer', '2 satellite partitions publish to the owner (m4, m5)', fn (src string) string {
		mut s := must_replace(second_bus(src), 'writes    = ["M4Count", "BodyStatus"]', 'writes    = ["BodyStatus"]')
		s = must_replace(s, 'writes    = ["M4Stress"]', 'writes    = []')
		s = must_replace(s, 'from   = "m4"\nto     = "can0"', 'from   = "m5"\nto     = "can0"')
		s = must_replace(s, 'from   = "m4"\nto     = "app"', 'from   = "m5"\nto     = "app"')
		return s + third_core + 'writes    = ["M4Count", "M4Stress"]\n'
	})
}

fn test_a_satellites_bus_is_a_controller_of_its_own() {
	refused('name', 'its name says which CAN controller it is', fn (src string) string {
		return second_bus(src).replace('can1', 'body')
	})
	refused('same', 'bus "body1" is the same CAN controller, 1, which one core drives', fn (src string) string {
		return second_bus(src) + '\n[bus.body1]\ninterface = "vcan2"\nfd        = false\n'
	})
}

fn test_a_wide_signal_has_one_reading_thread_there_too() {
	refused('readers', 'received signal "BodyCmd" is read on 2 threads (m4_app, m4_stress)', fn (src string) string {
		s := must_replace(second_bus(src), 'name   = "BodyCmd"\nfields = { v = "u32" }', 'name   = "BodyCmd"\nfields = { v = "u32", status = "RxStatus" }\nrx_timeout_ms = 200')
		return must_replace(s, 'writes    = ["M4Stress"]', 'reads     = ["BodyCmd"]\nwrites    = ["M4Stress"]')
	})
}

// (the watchdog watches one second core)
const third_core = '
[watchdog]
enabled = false

[[partition]]
name  = "m5"
core  = 2
image = "../two_core_m5"

[[partition.thread]]
name     = "m5_app"
priority = 11

[[fb]]
name   = "M5Load"
thread = "m5_app"

[[fb.handler]]
name      = "on_10ms"
period_ms = 10
'

// Two signals of one frame read on the owner are one value in a cell of the OWNER's image: a satellite
// that drives no bus has only the cells between its own threads.
fn test_a_satellite_without_a_bus_has_none_of_the_owners_cells() {
	r := on_second_bus('nobus', fn (src string) string {
		mut s := must_replace(second_bus(src), '[bus.can1]\ninterface = "vcan1"\nfd        = false\ncore      = 1\n', '').replace('can1', 'can0')
		s = must_replace(s, '"DriveCmd", "Gear"]\n', '"DriveCmd", "Gear", "PedalPos", "PedalRate"]\n')
		s = must_replace(s, 'writes    = ["M4Stress"]', 'reads     = ["Mix"]\nwrites    = ["M4Stress"]')
		s = must_replace(s, '"BodyStatus"]\n', '"BodyStatus", "Mix"]\n')
		return s + '\n[[signal]]\nname   = "Mix"\nfields = { a = "f64", b = "u8" }\n'
	})
	assert r.code == 0, r.output
	assert r.owner.contains('u16(sizeof(Rx_can0_pedal_to_ctrl_slow))')
	assert r.sat.contains('u16(sizeof(sig.Mix))')
	assert !r.sat.contains('pedal_to_')
	assert r.sat.count('C.iocb_cfg(') == 2 // its declaration and Mix
}
