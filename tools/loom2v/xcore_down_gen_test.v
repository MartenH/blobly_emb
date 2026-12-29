module main

import os
import tools.sysmodel

// @verifies REQ-INV-006, REQ-PLACE-001, REQ-PLACE-002, REQ-PLACE-005, REQ-PLACE-006, REQ-PLACE-007, REQ-PLACE-008, REQ-PLACE-009, REQ-PLACE-010, REQ-PLACE-011, REQ-PLACE-016, REQ-EVQ-008
// Owner -> satellite signals end to end: loom2v run on a scratch copy of testdata/two_core
// (an owner with a generated CM4 image) with signals added in each shape — a received signal read
// on both cores, an owner FB output in the wider lane types, a wide satellite signal an owner FB
// reads — and the one refusal that needs the whole model. Then the generated lane code itself is
// compiled and run, since no committed image carries f32/f64/signed/64-bit lanes.

const owner_ex = os.join_path(@DIR, 'testdata', 'two_core')

struct GenRun {
	code   int
	output string
	owner  string // the owner's gen/loom_gen.v
	sat    string // the satellite image's gen/loom_gen.v
	header string // gen/xcore_gen.h
	build  string // the satellite image's gen/loom_build.mk
	satsig string // the satellite image's sig/signals_gen.v
}

// gen_scratch copies the owner example into a fresh directory, edits its ecu.toml, runs loom2v
fn gen_scratch(name string, edit fn (string) string) GenRun {
	return gen_scratch_dbc(name, edit, fn (d string) string {
		return d
	})
}

// gen_scratch_dbc: gen_scratch with the DBC edited too
fn gen_scratch_dbc(name string, edit fn (string) string, edit_dbc fn (string) string) GenRun {
	tmp := os.join_path(os.vtmp_dir(), 'xdown_gen_${name}_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	ex := os.join_path(tmp, 'two_core')
	os.mkdir_all(ex) or { panic(err) }
	src := os.read_file(os.join_path(owner_ex, 'ecu.toml')) or { panic(err) }
	ecu := os.join_path(ex, 'ecu.toml')
	os.write_file(ecu, edit(src)) or { panic(err) }
	dbc := os.read_file(os.join_path(owner_ex, 'bus.dbc')) or { panic(err) }
	os.write_file(os.join_path(ex, 'bus.dbc'), edit_dbc(dbc)) or { panic(err) }
	glue := os.join_path(tmp, 'gen.v')
	bin := sysmodel.tool_binary('loom2v') or { panic(err) }
	r := os.exec([bin, ecu, os.join_path(ex, 'bus.dbc'), os.join_path(tmp, 'sig.v'), os.join_path(tmp,
		'ports.v'), glue, os.join_path(tmp, 'manifest.csv')])
	sat := os.join_path(tmp, 'two_core_m4', 'gen')
	out := GenRun{
		code:   r.exit_code
		output: r.output
		owner:  os.read_file(glue) or { '' }
		sat:    os.read_file(os.join_path(sat, 'loom_gen.v')) or { '' }
		header: os.read_file(os.join_path(tmp, 'xcore_gen.h')) or { '' }
		build:  os.read_file(os.join_path(sat, 'loom_build.mk')) or { '' }
		satsig: os.read_file(os.join_path(tmp, 'two_core_m4', 'sig', 'signals_gen.v')) or { '' }
	}
	os.rmdir_all(tmp) or {}
	return out
}

fn must_replace(s string, old string, new string) string {
	assert s.count(old) == 1, 'anchor not unique: ${old}'
	return s.replace(old, new)
}

// three crossings at once: Command (a received frame) read by Governor AND the CM4's M4Load;
// Tune (f32/i16/u64) from Governor to the CM4; M4Wide (u32/i32/f64) from the CM4 to LoadFast
fn three_ways(src string) string {
	mut s := must_replace(src, 'writes    = ["M4Count"]', 'reads     = ["Command", "Tune"]\nwrites    = ["M4Count", "M4Wide"]')
	s = must_replace(s, '  writes    = ["LoadCmd"]', '  writes    = ["LoadCmd", "Tune"]')
	s = must_replace(s, '  name      = "on_10ms"\n  period_ms = 10\n', '  name      = "on_10ms"\n  period_ms = 10\n  reads     = ["M4Wide"] # trailing comment ends the nested table (vlang/v#27684)\n')
	s += '\n[[signal]]\nname   = "Tune"\nfields = { gain = "f32", bias = "i16", big = "u64" }\nfrom   = "app"\nto     = "m4"\n'
	s += '\n[[signal]]\nname   = "M4Wide"\nfields = { a = "u32", b = "i32", c = "f64" }\nfrom   = "m4"\nto     = "app"\n'
	return s
}

fn test_signals_cross_both_ways_in_one_generated_node() {
	r := gen_scratch('both', three_ways)
	assert r.code == 0, r.output
	// contract: the down channels in the owner window, Command one lane, Tune four lanes
	assert r.header.contains('#define XCORE_OW_COMMAND_OFF 0u')
	assert r.header.contains('#define XCORE_OW_COMMAND_WORDS 1u')
	assert r.header.contains('#define XCORE_OW_TUNE_OFF 32u')
	assert r.header.contains('#define XCORE_OW_TUNE_WORDS 4u')
	assert r.header.contains('#define XCORE_XW_M4_WIDE_WORDS 4u') // u32 + i32 + f64 (two)
	// owner: boot brings the window up before the satellite is released
	b := r.owner.index('\tC.xcore_owner_begin()') or { -1 }
	i := r.owner.index('C.xcore_ow_init(u32(32), u32(4)) // Tune') or { -1 }
	c := r.owner.index('\tC.xcore_owner_commit()') or { -1 }
	rel := r.owner.index('\tC.xcore_clocks_ready()') or { -1 }
	assert b >= 0 && b < i && i < c && c < rel
	// owner: Command still reaches Governor through its IOC cell, and the CM4 through its channel
	assert r.owner.contains('fn xdown_pub_command(v sig.Command) {')
	assert r.owner.contains('C.ioc_get(')
	// owner: Tune packed by its writer, M4Wide read through the thread's own reader state
	assert r.owner.contains('xdown_pub_tune(outp.tune)')
	assert r.owner.contains('l[2] = xlane_f32_bits(v.gain)')
	assert r.owner.contains('xr_m4_wide [5]u32')
	assert r.owner.contains('inp.m4_wide.c = xlane_f64_from(')
	// satellite: gated reads of both down channels into its thread state, the reader linked
	assert r.sat.contains('mut xr_command := [3]u32{}')
	assert r.sat.contains('if C.xcore_down_read(u32(32), u32(4), &st.xr_tune[0]) != 0 {')
	assert r.sat.contains('inp.tune.big = (u64(st.xr_tune[3]) << 32) | u64(st.xr_tune[2])')
	assert r.sat.contains('inp.tune.bias = i16(st.xr_tune[5])')
	assert r.sat.contains('fn xlane_f32_from(l u32) f32')
	assert r.build.contains(r' $(BOARD_XCORE_SAT) ')
}

fn test_a_second_owner_writer_thread_is_refused_end_to_end() {
	r := gen_scratch('writers', fn (src string) string {
		s := three_ways(src)
		return must_replace(s, '  name      = "on_20ms"\n  period_ms = 20\n', '  name      = "on_20ms"\n  period_ms = 20\n  writes    = ["Tune"] # trailing comment ends the nested table (vlang/v#27684)\n')
	})
	assert r.code != 0
	assert r.output.contains('cross-core signal "Tune" is written from 2 threads')
}

fn test_the_unchanged_example_generates_no_owner_window() {
	r := gen_scratch('plain', fn (src string) string {
		return src
	})
	assert r.code == 0, r.output
	assert !r.header.contains('XCORE_OW_')
	assert !r.owner.contains('xcore_ow_init')
	// every satellite owner still retracts and re-acks the window: a satellite built for down
	// channels this owner no longer has must read never-fresh, not a retained ack
	b := r.owner.index('\tC.xcore_owner_begin()') or { -1 }
	c := r.owner.index('\tC.xcore_owner_commit()') or { -1 }
	rel := r.owner.index('\tC.xcore_clocks_ready()') or { -1 }
	assert b >= 0 && b < c && c < rel
}

// io_both_cores: a point of each kind and direction read or written on the CM4, and one, Knob, read
// on the CM7
fn io_both_cores(src string) string {
	mut s := must_replace(src, 'writes    = ["M4Count"]', 'reads     = ["Pot", "Btn"]\nwrites    = ["M4Count", "Fan", "Beep"]')
	s = must_replace(s, '  name      = "on_20ms"\n  period_ms = 20\n', '  name      = "on_20ms"\n  period_ms = 20\n  reads     = ["Knob"] # trailing comment ends the nested table (vlang/v#27684)\n')
	s += '\n[[io.adc]]\nname      = "Pot"\npin       = "PA0"\nperiod_ms = 10\ndefault   = 2000\n'
	s += '\n[[io.gpio]]\nname      = "Btn"\npin       = "PC13"\nperiod_ms = 20\n'
	s += '\n[[io.gpio]]\nname      = "Knob"\npin       = "PB2"\nperiod_ms = 10\n'
	s += '\n[[io.gpio]]\nname      = "Beep"\npin       = "PB1"\nperiod_ms = 10\ninit      = true\n'
	s += '\n[[io.pwm]]\nname      = "Fan"\npin       = "PB0"\nperiod_ms = 10\nfreq_hz   = 20000\ninit      = 150\n'
	s += '\n[[signal]]\nname   = "Pot"\nfields = { count = "u16" }\nfrom   = "io"\nto     = "m4"\n'
	s += '\n[[signal]]\nname   = "Btn"\nfields = { on = "bool" }\nfrom   = "io"\nto     = "m4"\n'
	s += '\n[[signal]]\nname   = "Knob"\nfields = { on = "bool" }\nfrom   = "io"\nto     = "app"\n'
	s += '\n[[signal]]\nname   = "Beep"\nfields = { on = "bool" }\nfrom   = "m4"\nto     = "io"\n'
	s += '\n[[signal]]\nname   = "Fan"\nfields = { duty = "u16" }\nfrom   = "m4"\nto     = "io"\n'
	return s
}

fn test_io_points_are_read_and_written_on_the_satellite() {
	r := gen_scratch('io', io_both_cores)
	assert r.code == 0, r.output
	// the io thread, the owner's, serves every point: an input down its channel, an output from its
	// up channel once the satellite acks this build, the CM7's own through its IOC cell
	io := r.owner.all_after('fn io_thread_entry(').all_before('\n}\n')
	assert io.contains('xdown_pub_pot(sig.Pot{ count: u16(pot_v) })'), io
	assert io.contains('xdown_pub_btn(sig.Btn{ on: btn_v })'), io
	assert io.count('C.ioc_pub(') == 1 && !io.contains('C.ioc_get'), io
	fan := r.header.all_after('#define XCORE_XW_FAN_OFF ').all_before('u')
	beep := r.header.all_after('#define XCORE_XW_BEEP_OFF ').all_before('u')
	in_order(io, ['mut xr_beep := [2]u32{}', 'if C.xcore_layout_ok() != 0 {',
		'C.xcore_poll_n(u32(${beep}), 1, &xr_beep[0], &xr_beep[1])', 'if xr_beep[0] != 0 {',
		'io.gpio_write(', ', xr_beep[1] != 0)', 'mut xr_fan := [2]u32{}', 'if C.xcore_layout_ok() != 0 {',
		'C.xcore_poll_n(u32(${fan}), 1, &xr_fan[0], &xr_fan[1])', 'if xr_fan[0] != 0 {',
		'io.pwm_write(', ', xr_fan[1])'])
	// every point configured, each output at its init and each input sampled before the satellite
	// starts (REQ-IO-009): the window is there, the release comes after
	boot := r.owner.all_after('pub fn boot() {').all_before('\n}\n')
	in_order(boot, ['C.xcore_owner_commit()', 'C.ioc_pool_init()', "io.cfg(0, 'Btn'", 'if !io.start() {',
		'xdown_pub_btn(sig.Btn{ on: boot_btn_v })', 'C.ioc_pub(', 'xdown_pub_pot(sig.Pot{ count: u16(boot_pot_v) })',
		'C.xcore_clocks_ready()', 'C._tx_initialize_kernel_enter()'])
	assert boot.count('io.cfg(') == 5
	// an output that never reaches its init stops the start there, with the watchdog running to end it
	in_order(boot, ['C.watch_start(', 'C.watch_core(', 'io_out_fault = true', 'for {}', 'C.xcore_clocks_ready()'])
	assert boot.count('C.watch_start(') == 1
	assert !r.owner.all_after('fn tx_application_define(').all_before('\n}\n').contains('io.cfg(')
	// the satellite reads and writes its channels and touches no pin
	assert r.sat.contains('inp.pot.count = u16(xr_pot[2])') && r.sat.contains('inp.btn.on = u8(xr_btn[2]) != 0')
	assert r.sat.contains('C.xcore_pub_n(u32(${fan}), 1, &xw_fan[0])')
	assert r.sat.contains('C.xcore_pub_n(u32(${beep}), 1, &xw_beep[0])')
	assert !r.sat.contains('io.') && !r.sat.contains('io_thread_entry')
}

// an output alone comes before the satellite's release too: where it does not reach its init, no FB
// that would command it dispatches (REQ-IO-009)
fn test_an_output_of_the_satellites_is_at_its_init_before_it_runs() {
	r := gen_scratch('io_out', fn (src string) string {
		s := must_replace(src, 'writes    = ["M4Count"]', 'writes    = ["M4Count", "Beep"]')
		return s + '\n[[io.gpio]]\nname      = "Beep"\npin       = "PB1"\nperiod_ms = 10\ninit      = true\n' +
			'\n[[signal]]\nname   = "Beep"\nfields = { on = "bool" }\nfrom   = "m4"\nto     = "io"\n'
	})
	assert r.code == 0, r.output
	assert r.owner.contains('io.gpio_write(0, xr_beep[1] != 0)')
	boot := r.owner.all_after('pub fn boot() {').all_before('\n}\n')
	in_order(boot, ['C.watch_start(', "io.cfg(0, 'Beep'", 'if !io.start() {', 'for {}', 'C.xcore_clocks_ready()',
		'C._tx_initialize_kernel_enter()'])
	assert !r.owner.all_after('fn tx_application_define(').all_before('\n}\n').contains('io.cfg(')
}

// points that only the owner's FBs use leave the start as it was
fn test_the_owners_own_io_points_are_set_up_in_the_kernels_start() {
	r := gen_scratch('io_own', fn (src string) string {
		s := must_replace(src, 'name      = "LoadMid"\nthread    = "load_mid"\n  [[fb.handler]]\n  name      = "on_20ms"\n  period_ms = 20\n',
			'name      = "LoadMid"\nthread    = "load_mid"\n  [[fb.handler]]\n  name      = "on_20ms"\n  period_ms = 20\n  reads     = ["OwnBtn"]\n')
		return s + '\n[[io.gpio]]\nname      = "OwnBtn"\npin       = "PB1"\nperiod_ms = 10\ndefault   = false\n' +
			'\n[[signal]]\nname   = "OwnBtn"\nfields = { on = "bool" }\nfrom   = "io"\nto     = "app"\n'
	})
	assert r.code == 0, r.output
	boot := r.owner.all_after('pub fn boot() {').all_before('\n}\n')
	assert !boot.contains('io.cfg(')
	in_order(boot, ['C.xcore_clocks_ready()', 'C.watch_start(', 'C._tx_initialize_kernel_enter()'])
	assert r.owner.all_after('fn tx_application_define(').all_before('\n}\n').contains("io.cfg(0, 'OwnBtn'")
}

// each core's total load (trace_hooks.c): the owner's comm thread closes its window every pass, and
// the satellite's first thread closes its own and publishes it for the owner's `ps`, linking the
// glue that publishes it
// someip_both_cores: the CM4 sends Pair and, in one event with the CM7's Own, Tiny; it reads Order, which
// is E2E-protected. Heard comes in for the CM7.
fn someip_both_cores(src string) string {
	mut s := must_replace(src, '[[partition]]\nname    = "app"', '[bus.eth0]\nkind      = "eth"\ninterface = "10.0.0.5"\ncore      = 0\n\n[someip]\nbus     = "eth0"\nservice = 0x0100\nversion = 1\nport    = 30490\npeer    = "10.0.0.1:30491"\n\n[[partition]]\nname    = "app"')
	s = must_replace(s, '[trace]\nenabled        = true', '[trace]\nenabled        = false')
	s = must_replace(s, 'writes    = ["M4Count"]', 'reads     = ["Order"]\nwrites    = ["M4Count", "Pair", "Tiny"]')
	s = must_replace(s, '  name      = "on_20ms"\n  period_ms = 20\n', '  name      = "on_20ms"\n  period_ms = 20\n  reads     = ["Heard"]\n  writes    = ["Own"] # trailing comment ends the nested table (vlang/v#27684)\n')
	s += '\n[[signal]]\nname   = "Pair"\nfields = { a = "u32", b = "u32" }\nfrom   = "m4"\nto     = "eth0"\n'
	s += '\n[[signal]]\nname   = "Tiny"\nfields = { t = "i8" }\nfrom   = "m4"\nto     = "eth0"\n'
	s += '\n[[signal]]\nname   = "Own"\nfields = { o = "u16" }\nfrom   = "app"\nto     = "eth0"\n'
	s += '\n[[signal]]\nname   = "Order"\nfields = { n = "u16", status = "RxStatus", lost = "u16" }\nfrom   = "eth0"\nto     = "m4"\n'
	s += '\n[[signal]]\nname   = "Heard"\nfields = { h = "u32" }\nfrom   = "eth0"\nto     = "app"\n'
	s += '\n[[frame]]\nname    = "PairEvent"\nbus     = "eth0"\nid      = 0x8001\nsignals = ["Pair"]\ntx      = { mode = "event", min_delay_ms = 10 }\n'
	s += '\n[[frame]]\nname    = "MixEvent"\nbus     = "eth0"\nid      = 0x8002\nsignals = ["Own", "Tiny"]\ntx      = { mode = "cyclic", cycle_ms = 50 }\n'
	s += '\n[[frame]]\nname    = "OrderEvent"\nbus     = "eth0"\nid      = 0x8010\nsignals = ["Order"]\ne2e     = { data_id = 0x22, counter_pos = 2, crc_pos = 3, timeout_ms = 500 }\n'
	s += '\n[[frame]]\nname    = "HeardEvent"\nbus     = "eth0"\nid      = 0x8011\nsignals = ["Heard"]\n'
	return s
}

fn test_someip_signals_are_sent_and_received_on_the_satellite() {
	r := gen_scratch('someip', someip_both_cores)
	assert r.code == 0, r.output
	// sent: the eth thread reads the up channel once the satellite acks this build, and keeps the last value
	tiny := r.header.all_after('#define XCORE_XW_TINY_OFF ').all_before('u')
	mix := r.owner.all_after('fn eth_send_mix_event(').all_before('\n}\n')
	in_order(mix, ['C.iocb_get_ever(', ', s_own) != 0 {', 'any = true', 'if C.xcore_layout_ok() != 0 {',
		'C.xcore_poll_n(u32(${tiny}), 1, &g_ethx_tiny[0], &g_ethx_tiny[1])', 'if g_ethx_tiny[0] != 0 {',
		's_tiny.t = i8(', 'any = true', 'if !any {', 'mix_event_pack(pay, s_own, s_tiny)'])
	// two words ride a pair slot, whose read says only that they are new
	pair := r.owner.all_after('fn eth_send_pair_event(').all_before('\n}\n')
	in_order(pair, ['if C.xcore_layout_ok() != 0 {', 'if C.xcore_poll(', ', &g_ethx_pair[1], &g_ethx_pair[2]) != 0 {',
		'g_ethx_pair[0] = 1', 'if g_ethx_pair[0] != 0 {', 's_pair.a = g_ethx_pair[1]', 's_pair.b = g_ethx_pair[2]',
		'any = true'])
	assert !pair.contains('C.iocb_')
	assert r.owner.contains('g_ethx_tiny [2]u32') && r.owner.contains('g_ethx_pair [3]u32')
	assert r.sat.contains('C.xcore_pub_n(u32(${tiny}), 1, &xw_tiny[0])') && r.sat.contains('u32(outp.pair.a), u32(outp.pair.b))')
	// received: the value and, where it is withheld, its status and lost count go down
	for f in ['fn eth_take_order_event(', 'fn eth_withhold_order_event('] {
		take := r.owner.all_after(f).all_before('\n}\n')
		in_order(take, ['s_order.status = ', 's_order.lost = u16(g_eth_e2e_order_event.lost_frames)', 'xdown_pub_order(*s_order)'])
		assert !take.contains('C.iocb_')
	}
	assert r.sat.contains('inp.order.n = u16(st.xr_order[2])') && r.sat.contains('inp.order.status = xlane_rx_status(')
	assert r.owner.all_after('fn eth_take_heard_event(').all_before('\n}\n').contains('C.iocb_pub(')
	// byte cells for the CM7's own two alone, and nothing of the network in the CM4's image
	assert r.owner.count('sizeof(sig.Own)') == 1 && r.owner.count('sizeof(sig.Heard)') == 1
	assert !r.owner.contains('sizeof(sig.Order)') && !r.owner.contains('sizeof(sig.Tiny)')
	assert !r.sat.contains('blob_eth') && !r.sat.contains('someip.')
}

// an array rides an event, and no channel between the cores: the refusal is the channel's
fn test_a_someip_signal_no_lane_carries_is_refused_on_the_satellite() {
	r := gen_scratch('someip_array', fn (src string) string {
		return must_replace(someip_both_cores(src), 'fields = { t = "i8" }', 'fields = { t = "[8]u32" }')
	})
	assert r.code != 0
	assert r.output.contains('cross-core signal "Tiny" field "t" is [8]u32'), r.output
}

fn test_both_cores_close_their_load_window_and_the_satellite_publishes_it() {
	r := gen_scratch('load', fn (src string) string {
		return src
	})
	assert r.code == 0, r.output
	w := r.owner.index('\t\tC.comm_rx_wait(') or { -1 }
	t := r.owner.index('\t\tC.core_load_tick()') or { -1 }
	assert w >= 0 && w < t, 'the comm thread closes the window after its wait:\n${r.owner}'
	assert r.sat.contains('\t\tC.core_load_tick()\n\t\tC.xcore_busy_pub(1, C.core_busy_bp())'), r.sat
	// with no down channel, the busy publish is what links the satellite glue
	assert r.build.contains(r' $(BOARD_XCORE_SAT) '), r.build
}

// an owner FB output read on the owner (its writer's thread) AND by a satellite with two threads:
// the owner keeps its local cell, and the satellite's thread check leaves the down channel alone
fn test_an_owner_local_signal_fans_out_to_a_multi_thread_satellite() {
	r := gen_scratch('fanout_local', fn (src string) string {
		mut s := must_replace(src, '  writes    = ["LoadCmd"]', '  writes    = ["LoadCmd", "Gain"]')
		s = must_replace(s, '  reads     = ["LoadCmd"]\n', '  reads     = ["LoadCmd", "Gain"]\n')
		s = must_replace(s, 'writes    = ["M4Count"]', 'reads     = ["Gain"]\nwrites    = ["M4Count"]')
		s += '\n[[signal]]\nname   = "Gain"\nfields = { k = "i32" }\nfrom   = "app"\nto     = "app"\n'
		return s
	})
	assert r.code == 0, r.output
	assert r.owner.contains('st.cell_gain = outp.gain')
	assert r.owner.contains('xdown_pub_gain(outp.gain) // and to the satellite readers')
	assert r.sat.contains('if C.xcore_down_read(u32(0), u32(1), &xr_gain[0]) != 0 {')
	assert r.sat.contains('inp.gain.k = i32(xr_gain[2])')
}

// SatLoc, written and read on the satellite (declared local there); `owner_reads` adds an owner reader
fn satloc_edit(src string, owner_reads bool) string {
	mut s := must_replace(src, 'writes    = ["M4Count"]', 'reads     = ["SatLoc"]\nwrites    = ["M4Count", "SatLoc"]')
	if owner_reads {
		s = must_replace(s, '  name      = "on_10ms"\n  period_ms = 10\n', '  name      = "on_10ms"\n  period_ms = 10\n  reads     = ["SatLoc"] # trailing comment ends the nested table (vlang/v#27684)\n')
	}
	s += '\n[[signal]]\nname   = "SatLoc"\nfields = { v = "u32" }\nfrom   = "m4"\nto     = "m4"\n'
	return s
}

// a satellite-local signal an owner FB reads too: the satellite writes its cell AND the up channel,
// and the owner reads the channel; with no owner reader it gets no channel at all
fn test_a_satellite_local_signal_read_on_the_owner_rides_an_up_channel() {
	r := gen_scratch('satloc', fn (src string) string {
		return satloc_edit(src, true)
	})
	assert r.code == 0, r.output
	assert r.header.contains('#define XCORE_XW_SAT_LOC_OFF 0u')
	assert r.header.contains('#define XCORE_XW_CELLS 1u')
	assert r.sat.contains('st.cell_sat_loc = outp.sat_loc')
	assert r.sat.contains('C.xcore_pub_n(u32(0), 1, &xw_sat_loc[0])')
	assert r.owner.contains('C.xcore_poll_n(u32(0), 1, &xr_sat_loc[0], &xr_sat_loc[1])')
	assert !r.owner.contains('st.cell_sat_loc')
	quiet := gen_scratch('satloc_quiet', fn (src string) string {
		return satloc_edit(src, false)
	})
	assert quiet.code == 0, quiet.output
	assert !quiet.header.contains('SAT_LOC')
}

// the generated encode and decode, compiled and run on extreme values of every lane type
fn test_generated_lane_code_round_trips_every_type() {
	si := SigInfo{
		name:   'All'
		fields: [
			SigField{'a', 'u8'},
			SigField{'b', 'u16'},
			SigField{'c', 'u32'},
			SigField{'d', 'i8'},
			SigField{'e', 'i16'},
			SigField{'f', 'i32'},
			SigField{'g', 'f32'},
			SigField{'h', 'u64'},
			SigField{'i', 'i64'},
			SigField{'j', 'f64'},
			SigField{'k', 'bool'},
			SigField{'status', 'RxStatus'},
		]
	}
	n := sig_lanes(si)
	assert n == 11 // 24 bytes of 64-bit fields, 12 of 32-bit ones, 4 of 16-bit ones, 4 single bytes: 44
	mut p := ['module main', '', 'enum RxStatus as u8 {', '\tnever_received', '\tok', '\ttimeout',
		'\tintegrity', '}', '', 'struct All {', 'mut:']
	for fld in si.fields {
		p << '\t${fld.name} ${fld.typ}'
	}
	p << '}'
	p << xlane_helpers([si]).map(it.replace('sig.', '')) // this program is its own sig module
	p << ''
	p << 'fn main() {'
	p << '\tv := All{a: 255, b: 65535, c: 4294967295, d: -128, e: -32768, f: -2147483648, g: -1.5e-30, h: 18446744073709551615, i: -9223372036854775807 - 1, j: -2.5e300, k: true, status: .integrity}'
	p << '\tmut l := [${n}]u32{}'
	p << lane_pack_lines(si, 'v', 'l', '\t')
	p << '\tmut st := [${n + 2}]u32{}'
	p << '\tfor x in 0 .. ${n} {'
	p << '\t\tst[2 + x] = l[x]'
	p << '\t}'
	p << '\tmut w := All{}'
	p << lane_unpack_lines(si, 'st', 2, 'w', '\t')
	p << '\tassert w == v'
	// the same lanes from the u32s a cell or the journal carries, and back into one
	small := SigInfo{
		fields: si.fields.filter(field_bytes(it.typ) < 8 && it.typ !in ['f32', 'RxStatus'])
	}
	cells := small.fields.map(if it.typ == 'bool' { 'u32(1)' } else { 'u32(v.${it.name})' })
	p << '\tc := ${cells_to_lanes(small.fields, cells)}'
	p << '\tmut x := All{g: v.g, h: v.h, i: v.i, j: v.j, status: v.status}'
	p << lane_unpack_lines(small, 'c', 0, 'x', '\t')
	p << '\tassert x == v'
	for i, fld in small.fields {
		p << '\tassert ${cells[i]} == ${lanes_to_cell(small, fld.name, 'c', 0)}'
	}
	p << "\tprintln('round trip ok')"
	p << '}'
	dir := os.join_path(os.vtmp_dir(), 'xlane_rt_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	src := os.join_path(dir, 'rt.v')
	os.write_file(src, p.join('\n') + '\n') or { panic(err) }
	r := os.exec([@VEXE, '-nocache', 'run', src])
	os.rmdir_all(dir) or {}
	assert r.exit_code == 0, r.output
	assert r.output.contains('round trip ok')
}

// @verifies REQ-PLACE-004
// a satellite with more 2 x u32 signals than the board's pair pool: the ones past it ride wide
// channels, decided at generation — the C build's #error is only the backstop
fn test_satellite_signals_past_the_pair_pool_ride_wide_channels() {
	r := gen_scratch('pairs', fn (src string) string {
		mut s := must_replace(src, 'writes    = ["M4Stress"]', 'writes    = ["M4Stress", "P3", "P4", "P5"]')
		for n in ['P3', 'P4', 'P5'] {
			s += '\n[[signal]]\nname   = "${n}"\nfields = { v = "u32", w = "u32" }\nfrom   = "m4"\nto     = "app"\n'
		}
		return s
	})
	assert r.code == 0, r.output
	assert r.header.contains('#define XCORE_SLOT_P4 3')
	assert r.header.contains('#define XCORE_GEN_SLOTS 4')
	assert r.header.contains('#define XCORE_XW_P5_OFF ')
	assert r.sat.contains('C.xcore_pub_n(')
}

// @verifies REQ-PLACE-003
// a satellite FB's output read on the satellite AND by an owner FB, its endpoints left to follow
// the FBs: the satellite keeps its cell and publishes up, the owner reads the channel
fn test_a_satellite_output_fans_out_to_both_cores_with_derived_endpoints() {
	r := gen_scratch('fanout_up', fn (src string) string {
		mut s := must_replace(src, 'writes    = ["M4Count"]', 'reads     = ["Fan"]\nwrites    = ["M4Count", "Fan"]')
		s = must_replace(s, '  name      = "on_10ms"\n  period_ms = 10\n', '  name      = "on_10ms"\n  period_ms = 10\n  reads     = ["Fan"] # trailing comment ends the nested table (vlang/v#27684)\n')
		s += '\n[[signal]]\nname   = "Fan"\nfields = { v = "u32" }\n'
		return s
	})
	assert r.code == 0, r.output
	assert r.sat.contains('st.cell_fan = outp.fan')
	assert r.sat.contains('C.xcore_pub_n(u32(0), 1, &xw_fan[0])')
	assert r.owner.contains('C.xcore_poll_n(u32(0), 1, &xr_fan[0], &xr_fan[1])')
}

// a satellite's CAN signal takes the DBC's frame as an owner FB's does: a DLC past its lanes is
// fine (those bytes keep the initial payload, whatever SG the DBC puts there); one short of them
// is refused
fn test_a_satellite_frame_may_be_longer_than_its_lanes_never_shorter() {
	one_field := fn (src string) string {
		return must_replace(src, 'fields = { n = "u32", acc = "u32" }', 'fields = { n = "u32" }')
	}
	r := gen_scratch_dbc('dlc_long', one_field, fn (d string) string {
		return must_replace(d, ' SG_ M4Acc : 32|32@1+ (1,0) [0|4294967295] "" Tester',
			' SG_ M4Flags : 40|8@1+ (1,0) [0|255] "" Tester')
	})
	assert r.code == 0, r.output
	assert r.owner.contains('len: m4_load_frame_dlc')
	// M4Count's encode: its one field only, the rest left to the initial payload
	b := r.owner.index('if st.xs_m4_count_have {') or { -1 }
	assert b >= 0, r.owner
	enc := r.owner[b..].all_before('if ch.send(fr)')
	assert enc.contains('m4_load_frame_m4_count_set(mut fr.data, '), enc
	assert enc.count('_set(') == 1, enc
	short := gen_scratch_dbc('dlc_short', fn (src string) string {
		return src
	}, fn (d string) string {
		return must_replace(d, 'BO_ 513 M4LoadFrame: 8 SUT', 'BO_ 513 M4LoadFrame: 4 SUT')
	})
	assert short.code != 0
	assert short.output.contains('M4Count'), short.output
	// what the signal leaves alone must still be representable: it is not itself on a multiplexor's
	// page (no switch is set), and a trailing signal is inside the frame (its initial value has
	// nowhere else to be)
	muxed := gen_scratch_dbc('dlc_mux', one_field, fn (d string) string {
		return must_replace(must_replace(d, ' SG_ M4Count : ', ' SG_ M4Count m1 : '),
			' SG_ M4Acc : 32|32@1+ (1,0) [0|4294967295] "" Tester', ' SG_ M4Sel M : 32|8@1+ (1,0) [0|255] "" Tester')
	})
	assert muxed.code != 0
	assert muxed.output.contains('"M4Count" is multiplexed'), muxed.output
	outside := gen_scratch_dbc('dlc_out', one_field, fn (d string) string {
		return must_replace(d, ' SG_ M4Acc : 32|32@1+ (1,0) [0|4294967295] "" Tester',
			' SG_ M4Spare : 60|8@1+ (1,0) [1|10] "" Tester')
	})
	assert outside.code != 0
	assert outside.output.contains('"M4Spare"'), outside.output
}

// a parameter read on both cores: the owner's cell and a down channel, both written by param_pub
fn param_both_cores(src string) string {
	mut s := must_replace(src, '  reads     = ["Command", "LoadCmd"]', '  reads     = ["Command", "LoadCmd", "M4Gain"]')
	s = must_replace(s, 'writes    = ["M4Count"]', 'reads     = ["M4Gain"]\nwrites    = ["M4Count"]')
	s += '\n[isotp]\nbus   = "can0"\nrx_id = 0x7B0\ntx_id = 0x7B8\n'
	s += '\n[[param]]\nname    = "M4Gain"\nfields  = { k = "i16", on = "bool" }\ndefault = { k = -3, on = true }\n'
	s += '\n[[did]]\nid    = 0x0130\nparam = "M4Gain"\nwrite = { session = ["extended"] }\n'
	return s
}

fn test_a_parameter_reaches_satellite_fbs_through_its_publish_point() {
	r := gen_scratch('param', param_both_cores)
	assert r.code == 0, r.output
	assert r.header.contains('#define XCORE_OW_M4_GAIN_WORDS 1u') // i16 and bool in one word
	// owner: the one publish point writes the owner cell and the channel
	assert r.owner.contains('\t\t\tC.ioc_pub(')
	assert r.owner.contains('\t\t\tl := [u32(u16(a)) | (u32(u8(b)) << 16)]!\n\t\t\tC.xcore_opub_n(u32(0), 1, &l[0])')
	// owner boot: the window up, the journal restored and published, THEN the satellite released
	c := r.owner.index('\tC.xcore_owner_commit()') or { -1 }
	res := r.owner.index('\tg_param.restore(') or { -1 }
	rel := r.owner.index('\tC.xcore_clocks_ready()') or { -1 }
	k := r.owner.index('\tC._tx_initialize_kernel_enter()') or { -1 }
	assert c >= 0 && c < res && res < rel && rel < k
	// satellite: each field from its lane, the declared default when nothing of this boot is there
	assert r.sat.contains('if C.xcore_down_read(u32(0), u32(1), &xr_m4_gain[0]) != 0 {')
	assert r.sat.contains('\t\tinp.m4_gain.k = i16(xr_m4_gain[2])')
	assert r.sat.contains('\t\tinp.m4_gain.on = u8(xr_m4_gain[2] >> 16) != 0')
	assert r.sat.contains('\t} else {\n\t\tinp.m4_gain.k = i16(-3)\n\t\tinp.m4_gain.on = true\n\t}')
	assert !r.sat.contains('ioc_get') // never the owner's cell
	assert r.satsig.contains('pub struct M4Gain {')
}

// two persisted signals a satellite FB writes: M4Keep (one u32, a word up) floored "now", and
// M4Mode (u8 + u16, packed in one) at "shutdown" — the floor raised so the wear check passes
fn persist_on_satellite(src string) string {
	mut s := must_replace(src, 'writes    = ["M4Count"]', 'reads     = ["M4Keep", "M4Mode"]\nwrites    = ["M4Count", "M4Keep", "M4Mode"]')
	s = must_replace(s, 'min_write_ms   = 10000', 'min_write_ms   = 40000')
	s += '\n[[signal]]\nname    = "M4Keep"\nfields  = { n = "u32" }\npersist = "now"\n'
	s += '\n[[signal]]\nname    = "M4Mode"\nfields  = { lo = "u8", hi = "u16" }\npersist = "shutdown"\n'
	return s
}

fn test_a_persisted_signal_written_on_a_satellite_is_journalled_and_restored() {
	r := gen_scratch('persist', persist_on_satellite)
	assert r.code == 0, r.output
	// up for the journal, down for the restore
	assert r.header.contains('#define XCORE_XW_M4_KEEP_WORDS 1u'), r.header
	assert r.header.contains('#define XCORE_XW_M4_MODE_WORDS 1u'), r.header
	assert r.header.contains('#define XCORE_OW_M4_KEEP_WORDS 1u'), r.header
	assert r.header.contains('#define XCORE_OW_M4_MODE_WORDS 1u'), r.header
	// owner boot: the window up, the journal restored down the channels, THEN the satellite released
	c := r.owner.index('\tC.xcore_owner_commit()') or { -1 }
	keep := r.owner.index('&l[0]) // M4Keep -> the satellite') or { -1 }
	mode := r.owner.index('&l[0]) // M4Mode -> the satellite') or { -1 }
	rel := r.owner.index('\tC.xcore_clocks_ready()') or { -1 }
	assert c >= 0 && c < keep && c < mode && keep < rel && mode < rel
	// owner comm thread: the journal reads the up channels, the restored value until the first
	assert r.owner.contains('C.xcore_layout_ok() != 0 && C.xcore_poll_n(')
	assert r.owner.contains('&g_nvm_m4_keep_seq, &g_nvm_m4_keep_lanes[0]) != 0 {')
	assert r.owner.contains('C.xcore_poll_n(') && r.owner.contains('&g_nvm_m4_mode_seq, &g_nvm_m4_mode_lanes[0]) != 0 {')
	assert r.owner.contains('\ta = g_nvm_m4_keep_a // nothing from the satellite yet: unchanged')
	assert r.owner.contains('\tif g_nvmres_m4_keep_n == 4 {')
	assert !r.owner.contains('&g_nvm_m4_keep_a, &g_nvm_m4_keep_b)') // no owner staging cell
	assert r.owner.contains('{ // persist "now": M4Keep')
	assert !r.owner.contains('{ // persist "now": M4Mode') // "shutdown": the flush alone
	assert r.owner.contains('{ // flush M4Mode')
	// satellite: the cell seeded from the restore before the scheduler runs, then the FB's own
	seed := r.sat.index("{ // M4Keep: the value the owner's journal restored") or { -1 }
	sched := r.sat.index('\tmut sched := &g_sched_') or { -1 }
	assert seed >= 0 && seed < sched, r.sat
	assert r.sat.contains('\t\t\tst.cell_m4_keep.n = xr[2]')
	assert r.sat.contains('\t\t\tst.cell_m4_mode.lo = u8(xr[2] >> 16)\n\t\t\tst.cell_m4_mode.hi = u16(xr[2])')
	assert r.sat.contains('\tinp.m4_keep = st.cell_m4_keep // local') // never a down-channel input
	assert !r.sat.contains('xr_m4_keep')
	assert r.sat.contains('C.xcore_pub_n(') && r.sat.contains('&xw_m4_mode[0])')
}

fn test_a_satellite_persisted_signal_has_the_journal_as_its_one_owner_reader() {
	r := gen_scratch('persist_owner_reader', fn (src string) string {
		s := persist_on_satellite(src)
		return must_replace(s, '  reads     = ["Command", "LoadCmd"]', '  reads     = ["Command", "LoadCmd", "M4Keep"]')
	})
	assert r.code != 0
	assert r.output.contains('persistent signal "M4Keep" is written on satellite partition "m4" and read by an owner FB'), r.output
}

fn test_a_persisted_signal_on_a_hand_written_satellite_is_refused() {
	r := gen_scratch('persist_external', fn (src string) string {
		return must_replace(persist_on_satellite(src), 'image = "../two_core_m4"', 'external = true\nwatched  = true')
	})
	assert r.code != 0
	assert r.output.contains('persistent signal "M4Keep" is local to partition "m4", a hand-written satellite'), r.output
}

// fault_on_satellite: M4Load (on the CM4) owns a fault that freezes a live DID on its own output,
// and a second live DID reads a CM4 signal nothing else reads — the CM4 partition made one thread
// (a fault-owning FB is refused in a multi-thread partition on every core)
fn fault_on_satellite(src string) string {
	mut s := must_replace(src, '[[partition.thread]]\nname     = "m4_stress"\npriority = 12\n', '')
	s = must_replace(s, 'name   = "M4Churn"\nthread = "m4_stress"', 'name   = "M4Churn"\nthread = "m4_app"')
	s = must_replace(s, 'writes    = ["M4Count"]', 'writes    = ["M4Count", "M4Probe"]')
	s = must_replace(s, 'min_write_ms   = 10000', 'min_write_ms   = 20000')
	s += '\n[isotp]\nbus   = "can0"\nrx_id = 0x7B0\ntx_id = 0x7B8\n'
	s += '\n[[signal]]\nname   = "M4Probe"\nfields = { v = "u16" }\n'
	s += '\n[[did]]\nid     = 0xF1A2\nsignal = "M4Count"\n'
	s += '\n[[did]]\nid     = 0xF1A3\nsignal = "M4Probe"\n'
	s += '\n[[fault]]\nname   = "M4Stuck"\ndtc    = 0xD00100\nfrom   = "M4Load.on_10ms"\nfreeze = [0xF1A2]\n'
	return s
}

fn test_a_fault_owned_by_a_satellite_fb_reaches_the_owner_fault_memory() {
	r := gen_scratch('fault', fault_on_satellite)
	assert r.code == 0, r.output
	// the two exchanges as channels: reports up (two lanes a fault), control down (one)
	assert r.header.contains('#define XCORE_XW_M4_LOAD__FAULTS_WORDS 2u'), r.header
	assert r.header.contains('#define XCORE_OW_M4_LOAD__FAULTS_WORDS 1u'), r.header
	// owner: the control channel up before the satellite is released, no byte-IOC cell for it
	init := r.owner.index("u32(1)) // M4Load's fault control") or { -1 }
	c := r.owner.index('\tC.xcore_owner_commit()') or { -1 }
	assert init >= 0 && init < c, r.owner
	assert !r.owner.contains('// M4Load: reports')
	// the comm thread reads the reports behind the gate, consumes them, publishes the control
	take := r.owner.index(', 2, &g_frx_m4_load[0], &g_frx_m4_load[1]) != 0 {') or { -1 }
	cons := r.owner.index('g_fmem.consume(0, g_frep_m4_load.r[0])') or { -1 }
	give := r.owner.index("&g_fxl_m4_load[0]) // M4Load's control -> the satellite") or { -1 }
	assert take >= 0 && take < cons && cons < give, r.owner
	assert r.owner.contains('C.xcore_layout_ok() != 0 && C.xcore_poll_n(')
	assert r.owner.contains('\t\t\t\tfailed: g_frx_m4_load[1] & 0x1_0000 != 0')
	assert r.owner.contains('g_fxl_m4_load[0] = u32(g_fctl_m4_load.gen[0]) | if g_fctl_m4_load.held[0] {')
	// satellite: its debounce, the control from the owner, the reports AFTER its outputs
	assert r.sat.contains('import comm.fault'), r.sat
	assert r.sat.contains('\tfxr_m4_load [3]u32')
	assert !r.sat.contains('iocb')
	ctl := r.sat.index('u32(1), &st.fxr_m4_load[0]) != 0 {') or { -1 }
	step := r.sat.index('\tst.fdeb_m4_load[0].step(outp.fault.m4_stuck') or { -1 }
	outs := r.sat.index('&xw_m4_count[0])') or { -1 }
	rep := r.sat.index('&fxw_m4_load[0]) // debounced state + counters') or { -1 }
	assert ctl >= 0 && ctl < step && step < rep && outs < rep, r.sat
	assert r.sat.contains('\tfxw_m4_load[1] = u32(st.frep_m4_load.r[0].fails) | (u32(st.frep_m4_load.r[0].tests) << 16)')
	assert r.sat.contains("u32(2)) // M4Load's fault reports") // its channel initialised at boot
	// its debouncers configured on its own thread before the first dispatch, never on the owner
	deb := r.sat.index('\tst.fdeb_m4_load[0] = fault.Debounce{') or { -1 }
	sched := r.sat.index('\tmut sched := &g_sched_m4_app') or { -1 }
	assert deb >= 0 && deb < sched, r.sat
	assert !r.owner.contains('fdeb_m4_load')
}

// the faults' order is part of the cross-core contract: their lanes are positional
fn test_reordered_satellite_faults_change_the_layout_id() {
	second := '\n[[fault]]\nname   = "M4Slow"\ndtc    = 0xD00200\nfrom   = "M4Load.on_10ms"\n'
	a := gen_scratch('fault_ab', fn [second] (src string) string {
		return fault_on_satellite(src) + second
	})
	b := gen_scratch('fault_ba', fn [second] (src string) string {
		s := fault_on_satellite(src)
		f := s.index('\n[[fault]]') or { panic('no fault') }
		return s[..f] + second + s[f..]
	})
	assert a.code == 0 && b.code == 0, a.output + b.output
	id := fn (h string) string {
		return h.all_after('#define XCORE_LAYOUT_ID ').all_before('\n')
	}
	assert id(a.header) != '' && id(a.header) != id(b.header)
}

fn test_a_live_did_reads_a_value_a_satellite_fb_writes() {
	r := gen_scratch('did', fault_on_satellite)
	assert r.code == 0, r.output
	// a DID-read signal rides a wide channel, so the refresh holds reader state of its own beside
	// the comm thread's send of it; one nothing else reads is promoted to an up channel
	assert !r.header.contains('XCORE_SLOT_M4_COUNT'), r.header
	assert r.header.contains('#define XCORE_XW_M4_COUNT_WORDS 2u')
	assert r.header.contains('#define XCORE_XW_M4_PROBE_WORDS 1u')
	assert r.owner.contains('\tg_didx_m4_count [3]u32')
	assert r.owner.contains(', 2, &g_didx_m4_count[0], &g_didx_m4_count[1])')
	assert r.owner.contains('u8(g_didx_m4_count[1] >> 24)') // n, the value field, big-endian
	assert r.owner.contains(', 1, &g_didx_m4_probe[0], &g_didx_m4_probe[1])')
	assert r.owner.contains('&st.xs_m4_count_seq, &st.xs_m4_count_lanes[0])') // the send's own state
	assert r.sat.contains('&xw_m4_probe[0])') // the satellite publishes it
}

fn test_a_live_did_on_a_hand_written_satellite_signal_is_refused() {
	r := gen_scratch('did_external', fn (src string) string {
		mut s := must_replace(src, 'image = "../two_core_m4"', 'external = true\nwatched  = true')
		s += '\n[isotp]\nbus   = "can0"\nrx_id = 0x7B0\ntx_id = 0x7B8\n'
		return s + '\n[[did]]\nid     = 0xF1A2\nsignal = "M4Count"\n'
	})
	// refused, never a pair slot moved to a wide channel the hand-written image does not publish
	assert r.code != 0
	assert r.output.contains('[[did]] 0xf1a2 reads signal "M4Count"'), r.output
}

// m4_demand: the networks' demand `sig`, a node-internal signal of `fields` that M4Load writes
fn m4_demand(src string, sig string, fields string) string {
	s := must_replace(src, 'alive = 0x513 ', 'demand = "${sig}"\nalive = 0x513 ')
	if fields == '' {
		return s
	}
	return must_replace(s, 'writes    = ["M4Count"]', 'writes    = ["M4Count", "${sig}"]') +
		'\n[[signal]]\nname   = "${sig}"\nfields = { ${fields} }\n'
}

fn test_the_networks_are_requested_by_a_satellite_fb() {
	r := gen_scratch('demand', fn (src string) string {
		return m4_demand(src, 'M4Need', 'request = "u8", keep = "bool"')
	})
	assert r.code == 0, r.output
	assert r.header.contains('#define XCORE_XW_M4_NEED_WORDS 1u'), r.header
	assert r.sat.contains('&xw_m4_need[0])')
	assert r.owner.contains('\tg_commx_m4_need [2]u32'), r.owner
	// every comm pass, before NM: the channel's newest value, 0 until the FB has published one
	in_order(r.owner, [
		'if C.xcore_layout_ok() != 0 { // M4Need',
		', 1, &g_commx_m4_need[0], &g_commx_m4_need[1])',
		'mut nd_a := u32(0)',
		'if g_commx_m4_need[0] != 0 {',
		'nd_a = u32(u8(g_commx_m4_need[1]))',
		'nd_b = if u8(g_commx_m4_need[1] >> 8) != 0 { u32(1) } else { u32(0) }',
		'g_nm.demand(t1, nd_a & 1 != 0)',
		'g_nm.keep(t1, nd_b & 1 != 0)',
		'g_nm.produce(t1',
	])
}

// an FB on the comm thread's core may read what it goes by too: two readers of one channel
fn test_what_the_comm_thread_goes_by_may_be_read_beside_it() {
	r := gen_scratch('demand_read', fn (src string) string {
		mut s := m4_ready(m4_demand(src, 'M4Need', 'request = "u8", keep = "bool"').replace('writes    = ["M4Count", "M4Need"]',
			'writes    = ["M4Count", "M4Need", "M4Parked"]'))
		return must_replace(s, '  reads     = ["Command", "LoadCmd"]', '  reads     = ["Command", "LoadCmd", "M4Need", "M4Parked"]')
	})
	assert r.code == 0, r.output
	assert r.owner.contains(', 1, &g_commx_m4_need[0], &g_commx_m4_need[1])')
	assert r.owner.contains('g_nm.keep(t1, nd_b & 1 != 0)'), r.owner
	assert r.owner.contains('C.power_ready_set(if g_commx_m4_parked[0] == 0 || '), r.owner
	need := r.header.all_after('#define XCORE_XW_M4_NEED_OFF ').all_before('u')
	assert r.owner.count('C.xcore_poll_n(u32(' + need + '), 1, ') == 2, r.owner
}

fn test_what_no_satellite_fb_writes_is_refused() {
	r := gen_scratch('demand_unwritten', fn (src string) string {
		s := m4_demand(src, 'M4Need', 'request = "u8"').replace('writes    = ["M4Count", "M4Need"]', 'writes    = ["M4Count"]')
		return s.replace('name   = "M4Need"\n', 'name   = "M4Need"\nfrom   = "m4"\nto     = "m4"\n')
	})
	assert r.code != 0
	assert r.output.contains('[nm] demand "M4Need" is neither a CAN signal'), r.output
	r2 := gen_scratch('ready_unwritten', fn (src string) string {
		return m4_ready(src).replace('name   = "M4Parked"\n', 'name   = "M4Parked"\nfrom   = "m4"\nto     = "m4"\n')
	})
	assert r2.code != 0
	assert r2.output.contains('[uds] ready "M4Parked" must be written by FBs of one thread'), r2.output
}

// a demand that is sent on CAN too is read beside the send, each with reader state of its own
fn test_a_demand_a_satellite_fb_writes_may_be_a_can_signal() {
	r := gen_scratch_dbc('demand_can', fn (src string) string {
		return m4_demand(src, 'M4Count', '')
	}, fn (d string) string {
		return d + '\nBA_DEF_ SG_ "GenSigStartValue" INT 0 65535;\nBA_DEF_DEF_ "GenSigStartValue" 0;\nBA_ "GenSigStartValue" SG_ 513 M4Count 1;\n'
	})
	assert r.code == 0, r.output
	assert r.header.contains('#define XCORE_XW_M4_COUNT_WORDS 2u'), r.header
	assert r.owner.contains('&st.xs_m4_count_seq, &st.xs_m4_count_lanes[0])')
	assert r.owner.contains('&g_commx_m4_count[0], &g_commx_m4_count[1])')
	assert r.owner.contains('mut nd_a := u32(1) // [nm] demand: M4Count, its start value until published'), r.owner
	assert !r.owner.contains('mut nd_b')
}

fn test_a_demand_on_a_hand_written_satellite_is_refused() {
	r := gen_scratch('demand_external', fn (src string) string {
		return must_replace(m4_demand(src, 'M4Count', ''), 'image = "../two_core_m4"', 'external = true\nwatched  = true')
	})
	assert r.code != 0
	assert r.output.contains('[nm] demand "M4Count" is neither a CAN signal an FB of this node sends'), r.output
}

fn test_a_demand_two_satellite_threads_write_is_refused() {
	r := gen_scratch('demand_two', fn (src string) string {
		return must_replace(m4_demand(src, 'M4Need', 'request = "u8"'), 'writes    = ["M4Stress"]',
			'writes    = ["M4Stress", "M4Need"]')
	})
	assert r.code != 0
	assert r.output.contains('remote signal "M4Need" is written from 2 threads (m4_app, m4_stress)'), r.output
}

// m4_ready: a diagnostic server with a programming handoff, whose [uds] ready is M4Parked
fn m4_ready(src string) string {
	return src +
		'\n[isotp]\nbus           = "can0"\nrx_id         = 0x7B0\ntx_id         = 0x7B8\nfunctional_id = 0x7DF\n' +
		'\n[uds]\nready = "M4Parked"\n\n[[signal]]\nname   = "M4Parked"\nfields = { yes = "bool" }\n' +
		'\n[boot]\nimage_key   = "03a107bff3ce10be1d70dd18e74bc09967e4d6309ba50d5f1ddc8664125531b8"\n' +
		'session_key = "29acbae141bccaf0b22e1a94d34d0bc7361e526d0bfe12c89794bc9322966dd7"\n'
}

// [uds] ready: ready until the satellite's FB has said otherwise
fn test_the_programming_handoff_waits_for_a_satellite_fb() {
	r := gen_scratch('ready', fn (src string) string {
		return must_replace(m4_ready(src), 'writes    = ["M4Count"]', 'writes    = ["M4Count", "M4Parked"]')
	})
	assert r.code == 0, r.output
	in_order(r.owner, [
		'\tg_commx_m4_parked [2]u32',
		'if C.xcore_layout_ok() != 0 { // M4Parked',
		', 1, &g_commx_m4_parked[0], &g_commx_m4_parked[1])',
		'C.power_ready_set(if g_commx_m4_parked[0] == 0 || u8(g_commx_m4_parked[1]) != 0 { 1 } else { 0 })',
	])
}

fn test_a_fault_on_a_hand_written_satellite_is_refused() {
	r := gen_scratch('fault_external', fn (src string) string {
		return must_replace(fault_on_satellite(src), 'image = "../two_core_m4"', 'external = true\nwatched  = true')
	})
	assert r.code != 0
	assert r.output.contains('M4Load lives in a hand-written satellite (external = true)'), r.output
}

// one DBC message has one function, one schedule and one protection counter on the comm thread, so
// it goes out on one bus
fn test_a_message_sent_on_two_buses_is_refused() {
	r := gen_scratch_dbc('two_buses', fn (src string) string {
		return src + '\n[bus.can1]\ninterface = "can1"\nbitrate = 500000\n\n' +
			'[[signal]]\nname = "Workload2"\nfields = { n = "u8" }\nfrom = "app"\nto = "can1"\n'
	}, fn (d string) string {
		wide := must_replace(d, 'BO_ 512 WorkloadFrame: 4 SUT', 'BO_ 512 WorkloadFrame: 5 SUT')
		return must_replace(wide, ' SG_ Workload : 0|32@1+ (1,0) [0|4294967295] "" Tester',
			' SG_ Workload : 0|32@1+ (1,0) [0|4294967295] "" Tester\n SG_ Workload2 : 32|8@1+ (1,0) [0|255] "" Tester')
	})
	assert r.code != 0
	assert r.output.contains('is sent on two buses'), r.output
}

// a received signal named like a local of the comm thread's loop is decoded into a local of its own
fn test_a_received_signal_may_be_named_like_a_local() {
	r := gen_scratch_dbc('local_name', fn (src string) string {
		return src.replace('"Command"', '"Now"').replace('Command.', 'Now.')
	}, fn (d string) string {
		return must_replace(d, ' SG_ Command : ', ' SG_ Now : ')
	})
	assert r.code == 0, r.output
	assert r.owner.contains('mut v_now := sig.Now{}'), r.owner
	assert !r.owner.contains('mut now := sig.')
}

// Event queues with an end on a satellite (gen_xqueue.v), one in each shape: a received
// frame's event and an owner FB's to the satellite, a satellite FB's to the owner, and one between
// two threads of the satellite. The queue itself runs in tools/xioc/xcore_queue_test.v, and both
// images are linked by scripts/glue_link_check.sh.

const xq_tables = '
[[signal]]
name   = "KeyFar"
fields = { key = "u16" }
from   = "can0"
to     = "m4"
queue  = 8

[[signal]]
name   = "Order"
fields = { id = "u32", at = "u64", last = "bool" }
from   = "app"
to     = "m4"
queue  = 4

[[signal]]
name   = "Done"
fields = { id = "u32" }
from   = "m4"
to     = "app"
queue  = 6

[[signal]]
name   = "SatStep"
fields = { n = "u32" }
from   = "m4"
to     = "m4"
queue  = 5

[[fb]]
name   = "Orders"
thread = "load_fast"
  [[fb.handler]]
  name      = "on_100ms"
  period_ms = 100
  writes    = ["Order"]

[[fb]]
name   = "Tally"
thread = "ctrl_slow"
  [[fb.handler]]
  name  = "on_done_received"
  on    = "Done"
  reads = ["Done"]

[[fb]]
name   = "Worker"
thread = "m4_app"
  [[fb.handler]]
  name   = "on_order_received"
  on     = "Order"
  reads  = ["Order"]
  writes = ["Done", "SatStep"]
  [[fb.handler]]
  name  = "on_key_far_received"
  on    = "KeyFar"
  reads = ["KeyFar"]

[[fb]]
name   = "SatCount"
thread = "m4_stress"
  [[fb.handler]]
  name  = "on_sat_step_received"
  on    = "SatStep"
  reads = ["SatStep"]
'

const xq_frame = 'BO_ 292 KeyFrame: 8 Tester
 SG_ KeyFar : 8|12@1+ (1,0) [0|4095] "" SUT

BO_ 512 WorkloadFrame'

fn xq_dbc(d string) string {
	return must_replace(d, 'BO_ 512 WorkloadFrame', xq_frame)
}

// in_order: `parts` all stand in `s`, each behind the one before it
fn in_order(s string, parts []string) {
	mut at := 0
	for p in parts {
		i := s.index_after(p, at) or { -1 }
		assert i >= 0, 'not there, or not behind the one before it: ${p}'
		at = i + p.len
	}
}

fn test_queues_cross_both_ways_in_one_generated_node() {
	r := gen_scratch_dbc('xqueue', fn (src string) string {
		return src + xq_tables
	}, xq_dbc)
	assert r.code == 0, r.output
	// the two windows: each ring in its sender's, each end in its reader's
	for want in ['XCORE_OQ_KEY_FAR_RING', 'XCORE_OQ_KEY_FAR_END', 'XCORE_OQ_ORDER_RING',
		'XCORE_UQ_DONE_RING', 'XCORE_UQ_DONE_END'] {
		assert r.header.contains('#define ${want} '), r.header
	}
	assert !r.header.contains('SAT_STEP') // it does not cross
	assert !r.header.contains('XCORE_OW_ORDER_OFF') && !r.header.contains('XCORE_XW_DONE_OFF')

	// owner: its rings made while its window is closed, a received event pushed by the comm thread
	in_order(r.owner, ['\tC.xcore_owner_begin()', '\tC.xcore_oq_init(xq_ring_key_far)',
		'\tC.xcore_oq_init(xq_ring_order)', '\tC.xcore_owner_commit()'])
	assert r.owner.contains('C.xcore_oq_push(xq_ring_key_far, xq_end_key_far, u32(8), u32(sizeof(sig.KeyFar)), &')
	assert r.owner.contains('C.xcore_oq_push(xq_ring_order, xq_end_order, u32(4), u32(sizeof(sig.Order)), &outp.order.items[i])')
	assert r.owner.contains('C.xcore_oq_drop(xq_ring_order, outp.order.refused)')
	assert r.owner.contains('return C.xcore_uq_pending(xq_ring_done, xq_end_done, 6) != 0')
	assert r.owner.contains('if C.xcore_uq_pop(xq_ring_done, xq_end_done, u32(6), u32(sizeof(sig.Done)), &inp.done, &inp.done_lost) == 0 {')
	assert !r.owner.contains('import comm.evq') && !r.owner.contains('evq_seen_') // no queue on the owner alone

	// satellite: the same places, its own ring behind the layout acknowledgement, its own arena
	in_order(r.sat, ['\tC.xcore_layout_retract()', '\tC.xcore_uq_init(xq_ring_done)',
		'\tC.xcore_layout_publish() // AFTER'])
	for q in ['key_far', 'order', 'done'] {
		for end in ['ring', 'end'] {
			line := r.owner.split_into_lines().filter(it.starts_with('const xq_${end}_${q} '))
			assert line.len == 1 && r.sat.contains(line[0])
		}
	}
	assert r.sat.contains('sched.on_event(evq_pending_order, 4, ')
	assert r.sat.contains('return C.xcore_oq_pending(xq_ring_order, xq_end_order, 4) != 0')
	// a bool the other core left is read as its byte, so it is 0 or 1 here whatever it was
	in_order(r.sat, ['C.xcore_oq_pop(xq_ring_order, xq_end_order, u32(4), ', '\t\treturn // no event',
		'\tinp.order.last = unsafe { *(&u8(&inp.order.last)) } != 0\n', 'loom.app_call'])
	assert r.sat.contains('C.xcore_uq_push(xq_ring_done, xq_end_done, u32(6), u32(sizeof(sig.Done)), &outp.done.items[i])')
	assert r.sat.contains('import comm.evq') && r.sat.contains('const evq_off_sat_step = u32(0)')
	assert r.sat.contains('evq.push(evq_off_sat_step, 5, ')
	assert r.sat.contains('evq_seen_sat_step u32') && !r.sat.contains('evq_seen_order')
	assert r.build.contains(' -d evq_words=16') // 4 + 5 * 2 words, in sixteens
}
