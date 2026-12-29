module main

import os
import rand
import tools.sysmodel
import tools.ecumodel
import tools.doipcfg
import toml

// Lowering a someip member (#245). The system owns the segment's contract — the service and its
// events — because a someip bus has no DBC to own it, so sysgen emits what the CAN path takes
// from the DBC: the event id, its signal set, its tx mode and its E2E trailer.

fn tel_system() sysmodel.System {
	return sysmodel.System{
		buses:   [
			sysmodel.Bus{
				name:        'tel'
				kind:        'someip'
				service:     0x0100
				has_service: true
				version:     1
				has_version: true
			},
		]
		nodes:   [
			sysmodel.Node{
				name:         'telem'
				ecu:          'nodes/telem/ecu.toml'
				buses:        ['tel']
				endpoint:     '192.168.0.51'
				port:         30490
				port_raw:     30490
				has_port:     true
				has_endpoint: true
				view:         sysmodel.NodeView{
					fb_writes: ['BenchLoad']
					fb_reads:  ['LampCmd']
				}
			},
			sysmodel.Node{
				name:         'bench'
				ecu:          'nodes/bench/ecu.toml'
				buses:        ['tel']
				endpoint:     '192.168.0.190'
				port:         30491
				port_raw:     30491
				has_port:     true
				has_endpoint: true
				view:         sysmodel.NodeView{
					fb_writes: ['LampCmd']
					fb_reads:  ['BenchLoad']
				}
			},
		]
		signals: [
			sysmodel.SysSignal{
				name:     'BenchLoad'
				producer: 'telem'
				bus:      'tel'
				frame:    'BenchTelem'
				fields:   {
					'load': 'u8'
				}
			},
			sysmodel.SysSignal{
				name:     'LampCmd'
				producer: 'bench'
				bus:      'tel'
				frame:    'BenchCmd'
				fields:   {
					'level': 'u8'
				}
			},
		]
		frames:  [
			sysmodel.SysFrame{
				name:            'BenchTelem'
				bus:             'tel'
				id:              0x8001
				id_raw:          0x8001
				has_id:          true
				signals:         ['BenchLoad']
				tx_mode:         'cyclic'
				cycle_ms:        300
				cycle_ms_raw:    300
				has_tx:          true
				has_cycle_ms:    true
				has_e2e:         true
				has_e2e_data_id: true
				e2e_data_id_int: true
				e2e_data_id:     0x21
				e2e_data_id_raw: 0x21
				e2e_counter:     1
				e2e_counter_raw: 1
				e2e_crc:         2
				e2e_crc_raw:     2
				has_e2e_timeout: true
				e2e_timeout_raw: 500
			},
			sysmodel.SysFrame{
				name:    'BenchCmd'
				bus:     'tel'
				id:      0x8010
				id_raw:  0x8010
				has_id:  true
				signals: ['LampCmd']
			},
		]
	}
}

// The fixture above is a VALID system: each refusal test below perturbs exactly one thing, so a
// failure names the rule that fired rather than the fixture's own gaps.
fn test_the_fixture_is_a_valid_segment() {
	assert seg_errs(tel_system()).len == 0, seg_errs(tel_system()).str()
}

// @verifies REQ-NET-023
// an event's signal may hold arrays, which the node's config states as the system does
fn test_a_segments_signal_may_hold_an_array() {
	mut sys := tel_system()
	sys.signals[0].fields = {
		'samples': '[350]f32'
	}
	assert seg_errs(sys) == []
	out := generate_someip_node(sys, sys.nodes[0], sys.buses[0], sysmodel.NodeView{}, both({
		'BenchLoad': 'app'
	}), '') or { panic(err) }
	assert out.contains('samples = "[350]f32"'), out
	for typ in ['[0]f32', '[2][2]u8', '[]f32', '[4]string'] {
		sys.signals[0].fields = {
			'samples': typ
		}
		assert seg_errs(sys).any(it.contains('unsupported type "${typ}"')), typ
	}
}

fn test_the_producer_gets_its_endpoint_service_and_event() {
	sys := tel_system()
	out := generate_someip_node(sys, sys.nodes[0], sys.buses[0], sysmodel.NodeView{}, both({
		'BenchLoad': 'app'
	}), '[target]\nkind = "threadx"') or { panic(err) }
	// its own address and port, and the service the BUS holds every member to
	assert out.contains('interface = "192.168.0.51"')
	assert out.contains('port    = 30490')
	assert out.contains('service = 0x100')
	// the peer is the OTHER member's endpoint — which is what makes reciprocity checkable
	assert out.contains('peer    = "192.168.0.190:30491"')
	// the event it produces, with the layout the system declared
	assert out.contains('id      = 0x8001')
	assert out.contains('tx      = { mode = "cyclic", cycle_ms = 300 }')
	assert out.contains('e2e     = { data_id = 0x21, counter_pos = 1, crc_pos = 2 }')
	// and the authored internals, appended verbatim
	assert out.contains('[target]')
}

// A frame's `tx` belongs to the PRODUCER. Emitted on a receiving node it would never publish,
// and loom2v refuses it for exactly that reason — so the rx side gets the event without a mode.
fn test_the_receiver_gets_the_event_without_a_tx_mode() {
	sys := tel_system()
	view := sysmodel.NodeView{
		fb_reads: ['BenchLoad']
	}
	out := generate_someip_node(sys, sys.nodes[1], sys.buses[0], view, both({
		'BenchLoad': 'bench'
		'LampCmd':   'bench'
	}), '') or { panic(err) }
	assert out.contains('id      = 0x8001'), out
	assert !out.contains('tx      ='), 'a receiving node must not declare a tx mode:\n${out}'
	// ...and the direction is bus -> partition
	assert out.contains('from   = "eth0"')
	// the E2E sender-loss timeout is the RECEIVER's (REQ-E2E-002), and so is the receive status
	// the bridge fills — loom2v requires both on a received E2E frame
	assert out.contains('e2e     = { data_id = 0x21, counter_pos = 1, crc_pos = 2, timeout_ms = 500 }'), out
	assert out.contains('status = "RxStatus"'), out
	assert out.contains('lost = "u32"'), 'a generated receiver cannot see skipped frames:\n${out}'
}

// A lone member cannot be lowered: the generated bridge sends to ONE static peer and has no
// service discovery to find a second, so check_someip_segment refuses the segment rather than
// letting sysgen emit a config loom2v would reject for a missing `peer` (self-review on #245).
fn test_a_lone_member_segment_is_refused() {
	mut sys := tel_system()
	sys.nodes = [sys.nodes[0]]
	e := sysmodel.validate_system_gen(sys).filter(it.severity == .error).map(it.msg)
	assert e.any(it.contains('has 1 member(s)')), e.str()
}

// A third member is legal when an EVENT connects it: each event is point-to-point (one producer,
// one receiver), so a segment of three is pairs sharing one service. One that no event reaches
// has no peer to lower, and is refused.
fn third_member() sysmodel.Node {
	return sysmodel.Node{
		name:         'gw'
		buses:        ['tel']
		endpoint:     '192.168.0.50'
		port:         30490
		port_raw:     30490
		has_port:     true
		has_endpoint: true
		view:         sysmodel.NodeView{
			fb_writes: ['GwUptime']
		}
	}
}

// tel_system plus a third member publishing GwStatus to the bench — the system_full shape.
fn tel_system_of_three() sysmodel.System {
	mut sys := tel_system()
	sys.nodes << third_member()
	sys.nodes[1].view.fb_reads << 'GwUptime'
	sys.signals << sysmodel.SysSignal{
		name:     'GwUptime'
		producer: 'gw'
		bus:      'tel'
		frame:    'GwStatus'
		fields:   {
			'seconds': 'u32'
		}
	}
	sys.frames << sysmodel.SysFrame{
		name:    'GwStatus'
		bus:     'tel'
		id:      0x8020
		id_raw:  0x8020
		has_id:  true
		signals: ['GwUptime']
	}
	return sys
}

fn test_a_third_member_an_event_connects_is_a_valid_segment() {
	assert seg_errs(tel_system_of_three()).len == 0, seg_errs(tel_system_of_three()).str()
}

fn test_a_third_member_no_event_reaches_is_refused() {
	mut sys := tel_system()
	sys.nodes << sysmodel.Node{
		name:         'extra'
		buses:        ['tel']
		endpoint:     '192.168.0.60'
		port:         30492
		port_raw:     30492
		has_port:     true
		has_endpoint: true
	}
	e := seg_errs(sys)
	assert e.any(it.contains('"extra"') && it.contains('exchanges no event')), e.str()
}

// An event is sent to ONE address: two members reading it need the address of a group, and the
// refusal says so.
fn test_an_event_read_by_two_members_needs_a_group() {
	mut sys := tel_system_of_three()
	sys.nodes[2].view.fb_reads << 'BenchLoad'
	e := seg_errs(sys)
	assert e.any(it.contains('event "BenchTelem" is read by 2 members') && it.contains('multicast `group`')), e.str()
	to_group(mut sys, 'BenchTelem', '239.77.0.1:30490')
	assert seg_errs(sys).len == 0, seg_errs(sys).str()
}

fn to_group(mut sys sysmodel.System, frame string, group string) {
	for mut fr in sys.frames {
		if fr.name == frame {
			fr.group = group
			fr.has_group = true
			return
		}
	}
	panic('no event ${frame}')
}

// tel_system_of_three with the gateway's GwStatus sent to a group, which telem reads beside the
// bench — system_full's PowerStatusEvent.
fn tel_system_with_a_group() sysmodel.System {
	mut sys := tel_system_of_three()
	to_group(mut sys, 'GwStatus', '239.77.0.1:30490')
	sys.nodes[0].view.fb_reads << 'GwUptime'
	return sys
}

// @verifies REQ-NET-022
fn test_an_event_with_a_group_lowers_to_every_member_that_reads_it() {
	sys := tel_system_with_a_group()
	assert seg_errs(sys).len == 0, seg_errs(sys).str()
	lowered := fn [sys] (at int) (string, string) {
		n := sys.nodes[at]
		out := generate_someip_node(sys, n, sys.buses[0], n.view, both({
			'LampCmd':   'app'
			'BenchLoad': 'app'
			'GwUptime':  'app'
		}), '') or { panic(err) }
		i := out.index('name    = "GwStatus"') or { panic('GwStatus not lowered on ${n.name}:\n${out}') }
		return out[..i], out[i..].all_before('\n\n')
	}
	// the sender: to the group, and no peer beside it
	_, gw := lowered(2)
	assert gw.contains('group   = "239.77.0.1:30490"'), gw
	assert !gw.contains('peer'), gw
	// both receivers: join the group, and accept the event from the gateway alone. Each keeps the
	// member its other events connect it to as the default peer.
	telem_head, telem := lowered(0)
	assert telem_head.contains('peer    = "192.168.0.190:30491"'), telem_head
	bench_head, bench := lowered(1)
	assert bench_head.contains('peer    = "192.168.0.51:30490"'), bench_head
	for f in [telem, bench] {
		assert f.contains('group   = "239.77.0.1:30490"'), f
		assert f.contains('peer    = "192.168.0.50:30490"'), f
	}
}

// Whoever joins a group gets everything sent to it, so events of one group have the same receivers.
fn test_events_of_one_group_go_to_the_same_members() {
	mut sys := tel_system_with_a_group()
	sys.signals << sysmodel.SysSignal{
		name:     'GwLoad'
		producer: 'gw'
		bus:      'tel'
		frame:    'GwLoadEvent'
		fields:   {
			'pct': 'u8'
		}
	}
	sys.frames << sysmodel.SysFrame{
		name:    'GwLoadEvent'
		bus:     'tel'
		id:      0x8022
		id_raw:  0x8022
		has_id:  true
		signals: ['GwLoad']
	}
	to_group(mut sys, 'GwLoadEvent', '239.77.0.1:30490')
	sys.nodes[2].view.fb_writes << 'GwLoad'
	sys.nodes[1].view.fb_reads << 'GwLoad'
	e := seg_errs(sys)
	assert e.len == 1 && e[0].contains('"GwStatus" and "GwLoadEvent" are both sent to group'), e.str()
	// ...the same members: fine; or a group of its own
	sys.nodes[0].view.fb_reads << 'GwLoad'
	assert seg_errs(sys).len == 0, seg_errs(sys).str()
	sys.nodes[0].view.fb_reads = sys.nodes[0].view.fb_reads.filter(it != 'GwLoad')
	to_group(mut sys, 'GwLoadEvent', '239.77.0.2:30490')
	assert seg_errs(sys).len == 0, seg_errs(sys).str()
}

fn test_a_group_that_is_no_multicast_address_is_refused() {
	mut sys := tel_system_with_a_group()
	for bad in ['192.168.0.51:30490', '224.0.0.1:30490', '239.77.0.1', ''] {
		to_group(mut sys, 'GwStatus', bad)
		e := sysmodel.validate_system_gen(sys).filter(it.severity == .error).map(it.msg)
		assert e.any(it.contains('frame "GwStatus": group "${bad}"')), '${bad}: ${e}'
	}
}

// A member's RPC client is the partner its own events connect it to: a group's event says who
// hears it. Where the group is all there is, its members are the candidates.
fn test_a_group_does_not_give_a_shell_a_second_client() {
	mut sys := tel_system_with_a_group()
	sys.nodes[0].view.shell_on = true
	sys.nodes[0].view.shell_bus = 'eth0'
	assert seg_errs(sys).len == 0, seg_errs(sys).str()
	assert sys.someip_partners(sys.nodes[0], 'tel') == ['bench', 'gw']
	// the gateway sends nothing but that event, to two members
	assert sys.someip_partners(sys.nodes[2], 'tel') == ['telem', 'bench']
	sys.nodes[2].view.shell_on = true
	sys.nodes[2].view.shell_bus = 'eth0'
	e := seg_errs(sys)
	assert e.len == 1 && e[0].contains('"gw": serves its [shell] over SOME/IP but exchanges events with 2 members'), e.str()
}

// ...and an event nobody reads has nowhere to go once the segment is larger than two.
fn test_an_event_no_member_reads_is_refused_on_a_larger_segment() {
	mut sys := tel_system_of_three()
	sys.nodes[1].view.fb_reads = sys.nodes[1].view.fb_reads.filter(it != 'GwUptime')
	e := seg_errs(sys)
	assert e.any(it.contains('no member receives event "GwStatus"')), e.str()
}

// The lowering: the member with two partners keeps the first one its events reach as [someip].peer
// (telem, by BenchTelem's place in the system) and names the other on the event it exchanges with it.
fn test_a_member_with_two_partners_gets_a_peer_per_event() {
	sys := tel_system_of_three()
	bench := sys.nodes[1]
	out := generate_someip_node(sys, bench, sys.buses[0], bench.view, both({
		'LampCmd':   'bench'
		'BenchLoad': 'bench'
		'GwUptime':  'bench'
	}), '') or { panic(err) }
	assert out.contains('peer    = "192.168.0.51:30490"'), out
	gw := out.index('name    = "GwStatus"') or { panic('GwStatus not lowered:\n${out}') }
	assert out[gw..].contains('peer    = "192.168.0.50:30490"'), out
	// telem's own events carry no per-event peer: telem is the default
	tl := out.index('name    = "BenchTelem"') or { panic(out) }
	assert !out[tl..gw].contains('peer'), out
	// ...and a member with ONE partner lowers exactly as a segment of two always has
	g := sys.nodes[2]
	gout := generate_someip_node(sys, g, sys.buses[0], g.view, both({
		'GwUptime': 'gateway'
	}), '') or { panic(err) }
	assert gout.contains('peer    = "192.168.0.190:30491"'), gout
	assert gout.count('peer    =') == 1, gout
}

// Two members answering at one address is an ARP conflict on the segment, and the generated
// configs would both claim it.
fn test_duplicate_endpoints_are_refused() {
	mut sys := tel_system()
	sys.nodes[1].endpoint = sys.nodes[0].endpoint
	e := sysmodel.validate_system_gen(sys).filter(it.severity == .error).map(it.msg)
	assert e.any(it.contains('both answer at')), e.str()
}

// NM is a CAN cluster protocol: an [nm] on a someip member would ride a generated config
// nothing serves.
fn test_nm_on_a_someip_member_is_refused() {
	mut sys := tel_system()
	sys.nodes[0].nm = 0x14
	sys.nodes[0].has_nm_alloc = true
	e := sysmodel.validate_system_gen(sys).filter(it.severity == .error).map(it.msg)
	assert e.any(it.contains('has no NM')), e.str()
}

// An event is received WHOLE — one datagram at fixed offsets — so a partial subscriber is
// REFUSED rather than lowered: dropping the unread signals would shift the offsets of the ones
// it does read, and declaring them anyway creates rx channels with no reading handler, which
// the generated-config gate rejects (codex on #245).
fn test_a_partial_subscriber_is_refused() {
	mut sys := tel_system()
	sys.signals << sysmodel.SysSignal{
		name:     'BenchTicks'
		producer: 'telem'
		bus:      'tel'
		frame:    'BenchTelem'
		fields:   {
			'ticks': 'u32'
		}
	}
	sys.frames[0].signals = ['BenchLoad', 'BenchTicks']
	sys.nodes[1].view.fb_reads = ['BenchLoad'] // reads ONE of the two
	e := sysmodel.validate_system_gen(sys).filter(it.severity == .error).map(it.msg)
	assert e.any(it.contains('no FB reads "BenchTicks"')), e.str()
}

// ...and a whole-event subscriber gets every signal of it declared, so the payload offsets the
// producer packed are the offsets it decodes.
fn test_a_whole_event_subscriber_declares_every_signal() {
	mut sys := tel_system()
	sys.signals << sysmodel.SysSignal{
		name:     'BenchTicks'
		producer: 'telem'
		bus:      'tel'
		frame:    'BenchTelem'
		fields:   {
			'ticks': 'u32'
		}
	}
	sys.frames[0].signals = ['BenchLoad', 'BenchTicks']
	view := sysmodel.NodeView{
		fb_reads: ['BenchLoad', 'BenchTicks']
	}
	out := generate_someip_node(sys, sys.nodes[1], sys.buses[0], view, both({
		'BenchLoad':  'bench'
		'BenchTicks': 'bench'
		'LampCmd':    'bench'
	}), '') or { panic(err) }
	assert out.contains('name   = "BenchLoad"')
	assert out.contains('name   = "BenchTicks"'), out
}

// `tx = { cycle_ms = 300 }` is valid shorthand: gating on a non-empty mode dropped the whole
// table and the node silently ran on loom2v's 100 ms default (codex on #245).
fn test_a_tx_table_without_a_mode_survives_lowering() {
	mut sys := tel_system()
	sys.frames[0].tx_mode = ''
	out := generate_someip_node(sys, sys.nodes[0], sys.buses[0], sysmodel.NodeView{}, both({
		'BenchLoad': 'app'
	}), '') or { panic(err) }
	assert out.contains('tx      = { cycle_ms = 300 }'), out
}

// An event carrying no signals is lowered into no node at all — a system-declared contract that
// silently does not exist.
fn test_an_event_with_no_signals_is_refused() {
	mut sys := tel_system()
	sys.frames << sysmodel.SysFrame{
		name:   'Empty'
		bus:    'tel'
		id:     0x8020
		has_id: true
	}
	e := sysmodel.validate_system_gen(sys).filter(it.severity == .error).map(it.msg)
	assert e.any(it.contains('declares no `signals`')), e.str()
}

// Two members spelling one address differently still collide on the wire.
fn test_endpoints_are_compared_canonically() {
	mut sys := tel_system()
	sys.nodes[1].endpoint = '192.168.000.051'
	e := sysmodel.validate_system_gen(sys).filter(it.severity == .error).map(it.msg)
	assert e.any(it.contains('both answer at')), e.str()
}

// LOWERING IS RE-SERIALIZATION, so whatever the parser normalizes away is a wire contract the
// target never sees. These pin the four ways that bit (codex on #245 r2).

fn seg_errs(sys sysmodel.System) []string {
	return sysmodel.validate_system_gen(sys).filter(it.severity == .error).map(it.msg)
}

// u32() turned an out-of-range id into a legal-looking one, which then passed the generated
// config's own 16-bit check and transmitted under an id nobody declared.
fn test_an_event_id_wider_than_the_header_is_refused() {
	mut sys := tel_system()
	sys.frames[0].id_raw = 0x100008001
	assert seg_errs(sys).any(it.contains('is not a SOME/IP event id')), seg_errs(sys).str()
}

fn test_an_out_of_range_endpoint_port_is_refused() {
	mut sys := tel_system()
	sys.nodes[0].port_raw = 70000
	assert seg_errs(sys).any(it.contains('is outside 1..65535')), seg_errs(sys).str()
}

// A typo is DISCARDED by a parser that copies only what it recognises: `e2ee` would silently
// mean "no E2E", and the generated file no longer carries the misspelling for ecucheck to see.
fn test_an_unknown_frame_key_is_refused() {
	mut sys := tel_system()
	sys.frames[0].unknown_keys = ['e2ee']
	assert seg_errs(sys).any(it.contains('unknown key "e2ee"')), seg_errs(sys).str()
}

// 0 is a legal E2E data id, so a defaulted one is indistinguishable from a declared one once
// written out — the authored form rejects the omission, and so must this.
fn test_an_e2e_table_without_a_data_id_is_refused() {
	mut sys := tel_system()
	sys.frames[0].has_e2e_data_id = false
	assert seg_errs(sys).any(it.contains('no `data_id`')), seg_errs(sys).str()
}

// The EVENT transmits, and several signals share one, so a signal-level cadence would be
// accepted by the CAN-shaped checks and then lowered nowhere.
fn test_a_signal_level_cadence_on_someip_is_refused() {
	mut sys := tel_system()
	sys.signals[0].cycle_ms = 300
	sys.signals[0].has_cycle_ms = true // presence is what is rejected: an explicit -1 counts too
	assert seg_errs(sys).any(it.contains('the EVENT is what transmits')), seg_errs(sys).str()
}

// The receiver judges the EVENT by its E2E timeout, so a signal-level receive deadline is refused
// as a signal-level cadence is.
fn test_a_signal_level_receive_deadline_on_someip_is_refused() {
	mut sys := tel_system()
	sys.signals[0].has_rx_timeout = true
	sys.signals[0].rx_timeout_raw = 300
	assert seg_errs(sys).any(it.contains('carries rx_timeout_ms on a someip bus')), seg_errs(sys).str()
}

// An event id must carry the EVENT CLASS bit, not merely fit 16 bits: a signal frame is an
// event, and the generated gate says so — checking only the width let syscheck report OK on a
// config sysgen then refused (codex on #245 r4).
fn test_a_method_class_id_is_refused_for_a_signal_frame() {
	mut sys := tel_system()
	sys.frames[0].id_raw = 0x1234
	assert seg_errs(sys).any(it.contains('is not a SOME/IP event id')), seg_errs(sys).str()
}

// The E2E TRAILER POSITIONS narrow like every other number: 4294967303 became 7, a legal offset
// for the reference payload, silently relocating the counter.
fn test_an_out_of_range_e2e_position_is_refused() {
	mut sys := tel_system()
	sys.frames[0].e2e_counter_raw = 4294967303
	assert seg_errs(sys).any(it.contains('counter_pos')), seg_errs(sys).str()
}

// 0 is a legal interface version, so an omitted one becomes a real wire version once lowered.
fn test_a_someip_bus_without_a_version_is_refused() {
	mut sys := tel_system()
	sys.buses[0].has_version = false
	assert seg_errs(sys).any(it.contains('needs a `version`')), seg_errs(sys).str()
}

fn test_an_endpoint_without_a_port_is_refused() {
	mut sys := tel_system()
	sys.nodes[0].has_port = false
	assert seg_errs(sys).any(it.contains('has no `port`')), seg_errs(sys).str()
}

// Lowering keys emitted frames by NAME, so a duplicate is suppressed while its signals are
// still emitted — the signal then rides no frame and only the generated gate notices.
fn test_two_frames_with_one_generated_name_are_refused() {
	mut sys := tel_system()
	sys.frames << sysmodel.SysFrame{
		name:    'Bench_Telem' // snake()s to the same identifier as BenchTelem
		bus:     'tel'
		id:      0x8002
		id_raw:  0x8002
		has_id:  true
		signals: ['LampCmd']
	}
	assert seg_errs(sys).any(it.contains('same generated name')), seg_errs(sys).str()
}

// ROUND 5. Each of these is a rule the NODE build already enforces (ecumodel.validate_someip) or
// a shape the lowering cannot express — caught here so syscheck cannot report OK on a system
// that sysgen or the node build then refuses.

// .i64() coerces a non-integer to 0, and 0 is a legal E2E identity: the type error would survive
// lowering as an explicit `data_id = 0` that reads exactly like a declared one.
fn test_a_non_integer_e2e_data_id_is_refused() {
	mut sys := tel_system()
	sys.frames[0].e2e_data_id_int = false
	assert seg_errs(sys).any(it.contains('data_id must be an integer')), seg_errs(sys).str()
}

// A node that keeps its authored [someip] through the migration gets TWO of them: the lowering
// emits one and appends the authored file verbatim after it. syscheck must say so, because
// sysgen only discovers it while writing the output.
fn test_a_node_that_kept_its_authored_someip_table_is_refused() {
	mut sys := tel_system()
	sys.nodes[0].view.has_someip = true
	errs := sysmodel.validate_system_gen(sys).filter(it.severity == .error).map(it.msg)
	assert errs.any(it.contains('[someip]')), errs.str()
}

// A segment member MAY also sit on one CAN bus: it is a LEAF on both and the lowering carries
// both halves in one file (nodes/tester — an LED on compute, telem's peer on tel).
fn test_a_someip_member_may_be_a_leaf_on_one_can_bus() {
	mut sys := tel_system()
	sys.buses << sysmodel.Bus{
		name:      'pt'
		kind:      'can'
		interface: 'can0'
	}
	sys.nodes[0].buses << 'pt'
	assert sys.is_someip_leaf(sys.nodes[0])
	assert seg_errs(sys).len == 0, seg_errs(sys).str()
}

// A CAN<->CAN route GATEWAY may be a member too (system_full's h735_node): its routes stay on CAN,
// and its own events on the segment are lowered beside them. What stays refused is a route that
// TOUCHES the segment — translating between CAN and SOME/IP is its own rung.
fn gateway_member_system() sysmodel.System {
	mut sys := tel_system_of_three()
	for nm in ['pt', 'body'] {
		sys.buses << sysmodel.Bus{
			name:      nm
			kind:      'can'
			interface: if nm == 'pt' { 'can0' } else { 'can1' }
		}
		sys.nodes[2].buses << nm
	}
	sys.routes << sysmodel.Route{
		gateway: 'gw'
		frame:   'Fwd'
		from:    'pt'
		to:      'body'
	}
	return sys
}

fn test_a_can_route_gateway_may_be_a_someip_member() {
	sys := gateway_member_system()
	assert !sys.is_someip_leaf(sys.nodes[2])
	// the segment's own rules are satisfied; the CAN routes are not this test's subject
	e := seg_errs(sys).filter(it.contains('someip') || it.contains('segment') || it.contains('tel'))
	assert e.len == 0, e.str()
}

fn test_a_gateway_member_is_lowered_with_both_halves() {
	sys := gateway_member_system()
	g := sys.nodes[2]
	out := generate_gateway_node(sys, g, '[target]\nkind = "threadx"', g.view, both({
		'GwUptime': 'gateway'
	})) or { panic(err) }
	// its CAN buses, and no CAN-shaped table for the segment
	assert out.contains('[bus.can0]') && out.contains('[bus.can1]'), out
	assert !out.contains('[bus.]'), out
	// the route, and the SOME/IP half
	assert out.contains('from = { bus = "can0", frame = "Fwd" }'), out
	assert out.contains('[bus.eth0]') && out.contains('interface = "192.168.0.50"'), out
	assert out.contains('peer    = "192.168.0.190:30491"'), out
	assert out.contains('name    = "GwStatus"'), out
	assert out.contains('to     = "eth0"'), out
}

// ...and its FB may read or write a CAN system signal only on its primary bus, with its comm
// thread there: this gateway has no telemetry, so not even there.
fn test_a_gateway_member_fb_on_a_can_signal_is_still_refused() {
	mut sys := gateway_member_system()
	sys.signals << sysmodel.SysSignal{
		name:     'Speed'
		producer: 'gw'
		bus:      'pt'
		fields:   {
			'kph': 'u32'
		}
	}
	sys.nodes[2].view.fb_writes << 'Speed'
	assert seg_errs(sys).any(it.contains('reads/writes system signal "Speed"')), seg_errs(sys).str()
}

fn test_a_route_across_the_segment_is_refused() {
	mut sys := tel_system()
	sys.buses << sysmodel.Bus{
		name:      'pt'
		kind:      'can'
		interface: 'can0'
	}
	sys.nodes[0].buses << 'pt'
	sys.routes << sysmodel.Route{
		gateway: 'telem'
		signal:  'BenchLoad'
		from:    'pt'
		to:      'tel'
	}
	assert !sys.is_someip_leaf(sys.nodes[0])
	assert seg_errs(sys).any(it.contains('routing across a SOME/IP bus is not generated yet')), seg_errs(sys).str()
}

// ...and so is a member carrying SEVERAL CAN buses that routes nothing between them.
fn test_a_someip_member_on_two_can_buses_is_refused() {
	mut sys := tel_system()
	for nm in ['pt', 'body'] {
		sys.buses << sysmodel.Bus{
			name:      nm
			kind:      'can'
			interface: 'can0'
		}
		sys.nodes[0].buses << nm
	}
	assert seg_errs(sys).any(it.contains('sits on 2 CAN buses but routes nothing')), seg_errs(sys).str()
}

// The service and the version are the segment's IDENTITY, and .i64() coerces a non-integer to
// 0 — a legal id and a legal version. Lowering would write an explicit numeric 0 that the node
// gate cannot tell from a declared one, so the type has to be caught while the evidence exists
// (codex on #245 round 6, in the review BODY rather than inline).
fn test_a_non_integer_service_is_refused() {
	mut sys := tel_system()
	sys.buses[0].service_int = false
	assert seg_errs(sys).any(it.contains('`service` must be an integer')), seg_errs(sys).str()
}

fn test_a_non_integer_version_is_refused() {
	mut sys := tel_system()
	sys.buses[0].version_int = false
	assert seg_errs(sys).any(it.contains('`version` must be an integer')), seg_errs(sys).str()
}

// A cadence is an INTEGER. .i64() drops the type and the fraction together, so 300.5 would
// lower as a perfectly legal 300 — and ecumodel's own `!is i64` check sees only the lowered
// integer, so nothing downstream could tell the wire contract from the authored one.
fn test_a_non_integer_cadence_is_refused() {
	mut sys := tel_system()
	sys.frames[0].cycle_ms_int = false
	assert seg_errs(sys).any(it.contains('cycle_ms must be an integer')), seg_errs(sys).str()
}

fn test_a_non_integer_min_delay_is_refused() {
	mut sys := tel_system()
	sys.frames[1].has_min_delay_ms = true
	sys.frames[1].min_delay_ms_int = false
	assert seg_errs(sys).any(it.contains('min_delay_ms must be an integer')), seg_errs(sys).str()
}

// --out stages a self-contained tree, so a DBC path that CLIMBS out of it must be refused
// rather than copied: `../shared.dbc` joined to the scratch dir resolves outside it, and the
// copy would then overwrite whatever sits at that name (codex on #279).
fn test_a_dbc_path_escaping_the_output_dir_is_refused() {
	// the system dir is a SUBDIRECTORY of temp, so "../escape.dbc" resolves to a real file
	// one level up — otherwise copy_dbcs skips it as missing and never reaches the check
	// ONE unique root per run, everything beneath it. Shared /tmp names would collide between
	// overlapping runs and — worse — the cleanup would delete another process's files.
	root := os.join_path(os.temp_dir(), 'syscheck_trav_${os.getpid()}_${rand.u32()}')
	sysdir := os.join_path(root, 'sys')
	dst := os.join_path(root, 'out')
	src := os.join_path(root, 'escape.dbc') // what "../escape.dbc" resolves to from sysdir
	os.mkdir_all(sysdir) or { panic('mkdir: ${err}') }
	os.mkdir_all(dst) or { panic('mkdir: ${err}') }
	os.write_file(src, '') or { panic('seed: ${err}') }
	defer {
		os.rmdir_all(root) or {}
	}
	mut sys := tel_system()
	sys.dir = sysdir
	sys.buses << sysmodel.Bus{
		name:      'pt'
		kind:      'can'
		interface: 'can0'
		dbc:       '../escape.dbc'
	}
	copy_dbcs(sys, dst) or {
		assert err.msg().contains('resolves outside the output directory'), err.msg()
		return
	}
	assert false, 'a DBC path climbing out of the output directory must be refused'
}

// THE GUARD FOR THE WHOLE CLASS. Three review rounds found the same defect in nine separate
// numeric fields, one at a time: a narrowing conversion (.int()/.i64()) turns a float or a
// string into a LEGAL value of that field, the lowering re-serialises it as an integer, and the
// node gate's own type check then sees nothing wrong — the evidence exists only in the parser.
//
// So rather than wait for round four to name the tenth field: every `*_raw` field on SysFrame
// keeps a pre-narrowing value, and every one of them must have an `*_int` sibling recording
// whether the author actually wrote an integer. Adding a raw field without one fails HERE, at
// compile time, instead of on the wire.
fn test_every_raw_field_has_an_integer_type_flag() {
	mut raws := []string{}
	mut ints := []string{}
	$for f in sysmodel.SysFrame.fields {
		if f.name.ends_with('_raw') {
			raws << f.name#[..-4]
		}
		if f.name.ends_with('_int') {
			ints << f.name#[..-4]
		}
	}
	mut missing := []string{}
	for r in raws {
		if r !in ints {
			missing << r + '_raw'
		}
	}
	assert missing.len == 0, 'SysFrame fields with no *_int sibling: ${missing} — a narrowed value is always a LEGAL value, so the authored type must be recorded beside it'
	assert raws.len >= 5, 'the guard found only ${raws.len} raw fields — comptime field iteration is not doing what this test assumes'
}

// An endpoint port is narrowed too: 30490.5 truncates to a valid, DIFFERENT port.
fn test_a_non_integer_port_is_refused() {
	mut sys := tel_system()
	sys.nodes[0].port_int = false
	assert seg_errs(sys).any(it.contains('`port` must be an integer')), seg_errs(sys).str()
}

// ...and so is an event id: 32769.5 truncates to the perfectly valid 0x8001.
fn test_a_non_integer_event_id_is_refused() {
	mut sys := tel_system()
	sys.frames[0].id_int = false
	assert seg_errs(sys).any(it.contains('`id` must be an integer')), seg_errs(sys).str()
}

// ...and the trailer offsets: 1.5 truncates to the valid offset 1.
fn test_non_integer_trailer_offsets_are_refused() {
	mut sys := tel_system()
	sys.frames[0].e2e_counter_int = false
	assert seg_errs(sys).any(it.contains('counter_pos/crc_pos must be integers')), seg_errs(sys).str()
}

// A node name becomes gen-<name>.toml, so it must be an identifier — otherwise the write escapes
// the output directory entirely.
fn test_a_node_name_that_is_a_path_is_refused() {
	mut sys := tel_system()
	sys.nodes[0].name = '../../../victim'
	assert seg_errs(sys).any(it.contains('is not an identifier')), seg_errs(sys).str()
}

// A LEAF on one CAN bus and one segment MAY allocate nm: its CAN traffic must observe
// coordinated sleep like any other member's, and the lowering emits the [nm] against that bus.
fn test_a_someip_leaf_may_allocate_nm_for_its_can_bus() {
	mut sys := tel_system()
	sys.buses << sysmodel.Bus{
		name:      'pt'
		kind:      'can'
		interface: 'can0'
	}
	sys.nodes[0].buses << 'pt'
	sys.nodes[0].has_nm_alloc = true
	sys.nodes[0].nm = 0x11
	assert seg_errs(sys).len == 0, seg_errs(sys).str()
}

// ...but a segment-ONLY member still may not: there is no SOME/IP network management.
fn test_a_segment_only_member_may_not_allocate_nm() {
	mut sys := tel_system()
	sys.nodes[0].has_nm_alloc = true
	sys.nodes[0].nm = 0x11
	assert seg_errs(sys).any(it.contains('has no NM')), seg_errs(sys).str()
}

// `tx` as a scalar reads as an EMPTY table, which lowers to `tx = { }` and the node gate then
// applies its own default cyclic 100ms — a cadence nobody authored.
fn test_a_tx_that_is_not_a_table_is_refused() {
	mut sys := tel_system()
	sys.frames[0].tx_is_table = false
	assert seg_errs(sys).any(it.contains('`tx` must be a table')), seg_errs(sys).str()
}

// A generated ThreadX member of an NM-managed CAN bus must allocate `nm`, and being a someip
// LEAF must not exempt it: the leaf exemption is for the GATEWAY-only rules. It was a bare
// `continue` for one round, which skipped every CAN-side check for the node.
fn test_a_someip_leaf_on_an_nm_bus_must_still_allocate_nm() {
	mut sys := tel_system()
	sys.buses << sysmodel.Bus{
		name:           'pt'
		kind:           'can'
		interface:      'can0'
		has_nm_cluster: true
		nm_peers_lo:    0x500
		nm_peers_hi:    0x53f
	}
	sys.nodes[0].buses << 'pt'
	sys.nodes[0].view.is_threadx = true
	assert sys.is_someip_leaf(sys.nodes[0])
	assert seg_errs(sys).any(it.contains('must allocate `nm`')), seg_errs(sys).str()
}

// ...and the CAN-side rules are judged against the CAN bus whatever order the buses came in.
fn test_the_can_side_rules_find_the_can_bus_in_either_order() {
	mut sys := tel_system()
	sys.buses << sysmodel.Bus{
		name:           'pt'
		kind:           'can'
		interface:      'can0'
		has_nm_cluster: true
		nm_peers_lo:    0x500
		nm_peers_hi:    0x53f
	}
	// the segment FIRST, so buses[0] is the someip bus and a naive primary-bus lookup misses
	sys.nodes[0].buses = ['tel', 'pt']
	sys.nodes[0].view.is_threadx = true
	assert seg_errs(sys).any(it.contains('must allocate `nm`')), seg_errs(sys).str()
}

// The containment check must not reject the ORDINARY case. Invoked from the system directory,
// sys.dir is "." — normalising alone leaves the root as "." and the target as a bare filename,
// so a prefix test on "./" refuses the in-directory output that has always worked.
fn test_a_relative_output_directory_is_inside_itself() {
	assert inside('.', 'gen-node.toml')
	assert inside('.', './gen-node.toml')
	assert inside('out', 'out/gen-node.toml')
	assert inside('out', 'out')
	assert inside('/', '/gen-node.toml')
	assert !inside('.', '../gen-node.toml')
	assert !inside('out', 'gen-node.toml')
	assert !inside('/tmp/a', '/tmp/ab/gen-node.toml')
}

// --out INTO the system directory: src and target are the same file, so the copy must be
// skipped rather than attempted (os.cp onto itself either fails or truncates the authored
// contract). Containment still runs first, so this cannot become a way past it.
fn test_out_into_the_system_dir_skips_the_self_copy() {
	root := os.join_path(os.temp_dir(), 'syscheck_selfcopy_${os.getpid()}_${rand.u32()}')
	os.mkdir_all(root) or { panic('mkdir: ${err}') }
	defer {
		os.rmdir_all(root) or {}
	}
	dbc := os.join_path(root, 'bus.dbc')
	os.write_file(dbc, 'BO_ 1 X: 8 Y\n') or { panic('seed: ${err}') }
	mut sys := tel_system()
	sys.dir = root
	sys.buses << sysmodel.Bus{
		name:      'pt'
		kind:      'can'
		interface: 'can0'
		dbc:       'bus.dbc'
	}
	copy_dbcs(sys, root) or { assert false, 'a self-copy must be skipped, not attempted: ${err}' }
	// the authored contract is intact, not truncated
	assert os.read_file(dbc) or { '' } == 'BO_ 1 X: 8 Y\n'
}

// A scratch directory must be created ATOMICALLY and privately: a predictable name can be
// pre-staged by another process with symlinks that write_file/cp then follow out of the tree.
fn test_a_private_temp_dir_is_unique_exclusive_and_0700() {
	a := sysmodel.private_temp_dir('syscheck_probe') or { panic(err) }
	b := sysmodel.private_temp_dir('syscheck_probe') or { panic(err) }
	defer {
		os.rmdir_all(a) or {}
		os.rmdir_all(b) or {}
	}
	assert a != b, 'two calls must not collide'
	assert os.is_dir(a) && os.is_dir(b)
	// creating it IS the exclusivity check: mkdir(2) fails with EEXIST, so the same path
	// cannot be handed out twice or adopted from a pre-staged directory
	mut exclusive := false
	os.mkdir(a, os.MkdirParams{ mode: 0o700 }) or { exclusive = true }
	assert exclusive, 'mkdir on an existing scratch directory must fail — that is what makes creation the check'
	perms := os.exec(['stat', '-c', '%a', a]).output.trim_space()
	assert perms == '700', 'scratch dir must be private (700), got ${perms}'
}

// E2E's own sender-loss timeout (REQ-E2E-002) is required on a someip E2E frame, as loom2v
// requires it on the receiving node, and must outlast the sender's cycle or it fires between
// healthy frames
fn test_a_someip_e2e_frame_needs_a_timeout_longer_than_its_cycle() {
	mut sys := tel_system()
	sys.frames[0].has_e2e_timeout = false
	assert seg_errs(sys).any(it.contains('has no timeout_ms')), seg_errs(sys).str()
	sys.frames[0].has_e2e_timeout = true
	sys.frames[0].e2e_timeout_raw = 300 // the fixture's cycle_ms
	assert seg_errs(sys).any(it.contains('is not longer than its cycle (300 ms)')), seg_errs(sys).str()
	// a frame with no cycle_ms sends at loom2v's 100 ms default: that is the cycle to beat
	sys.frames[0].has_cycle_ms = false
	sys.frames[0].e2e_timeout_raw = 50
	assert seg_errs(sys).any(it.contains('is not longer than its cycle (100 ms)')), seg_errs(sys).str()
	sys.frames[0].has_cycle_ms = true
	sys.frames[0].e2e_timeout_raw = 0
	assert seg_errs(sys).any(it.contains('is not a timeout in ms')), seg_errs(sys).str()
	// and an event-only producer has no heartbeat for the timeout to watch
	sys.frames[0].e2e_timeout_raw = 1000
	sys.frames[0].tx_mode = 'event'
	assert seg_errs(sys).any(it.contains('needs a heartbeat')), seg_errs(sys).str()
}

// ---- doip on a [[node]] (rung 6) ----

// A node's DoIP server is declared on its [[node]] — `doip = { logical = 0x07A0 }` — and its
// address is the node's endpoint, so a node has ONE network identity, declared once in
// system.toml and lowered into [doip] (rung 6). What the node gate would refuse only once the node
// is BUILT is refused at the system, and what no single node can see — two entities at one
// logical address — is refused only there.

// doip_system: tel_system with telem serving DoIP — a ThreadX node with one [isotp] connection
// and a diag allocation, which is what DoIP carries.
fn doip_system() sysmodel.System {
	mut sys := tel_system()
	sys.nodes[0].has_doip = true
	sys.nodes[0].has_doip_logical = true
	sys.nodes[0].doip_logical = 0x07A0
	sys.nodes[0].doip_logical_raw = 0x07A0
	sys.nodes[0].diag = sysmodel.Diag{
		req: 0x7A0
		rsp: 0x7A8
	}
	sys.nodes[0].view.is_threadx = true
	sys.nodes[0].view.isotp_conns = [sysmodel.IsotpConn{
		iface: 'can0'
		rx_id: 0x7A0
		tx_id: 0x7A8
	}]
	// the service table a [doip] node must declare (REQ-NET-012): 0x11 behind a level
	sys.nodes[0].view.uds_table = true
	sys.nodes[0].view.uds_rows = [doipcfg.ServiceRow{
		sid: 0x10
	}, doipcfg.ServiceRow{
		sid:      0x11
		security: 1
	}, doipcfg.ServiceRow{
		sid: 0x22
	}, doipcfg.ServiceRow{
		sid: 0x27
	}, doipcfg.ServiceRow{
		sid: 0x3E
	}]
	return sys
}

// REQ-NET-012 at the system, by the rule the node gate applies (doipcfg): a node serving `doip`
// declares a [uds] services table, every row that changes ECU state carries a security level, and
// the public bench key is used over the network only by name
fn test_a_doip_node_gates_every_state_change_and_names_a_bench_key() {
	mut sys := doip_system()
	sys.nodes[0].view.uds_table = false
	assert doip_errs(sys).any(it.contains('has no [uds] services table')), doip_errs(sys).str()
	sys = doip_system()
	sys.nodes[0].view.uds_rows[1] = doipcfg.ServiceRow{
		sid: 0x11
	}
	assert doip_errs(sys).any(it.contains('[uds] services 0x11 changes ECU state')), doip_errs(sys).str()
	// a read, a session, the authentication itself: open
	sys = doip_system()
	sys.nodes[0].view.uds_rows << doipcfg.ServiceRow{
		sid: 0x19
	}
	assert doip_errs(sys).len == 0, doip_errs(sys).str()
	// the bench key: refused unless allowed, and the allowance means nothing without it
	sys = doip_system()
	sys.nodes[0].view.uds_security_key = 'reference'
	assert doip_errs(sys).any(it.contains('PUBLIC bench key')), doip_errs(sys).str()
	sys.nodes[0].doip_policy.allow_bench_key = true
	sys.nodes[0].doip_policy.has_allow_bench_key = true
	assert doip_errs(sys).len == 0, doip_errs(sys).str()
	assert doip_section(sys.nodes[0]).contains('allow_bench_key = true')
	sys.nodes[0].view.uds_security_key = ''
	assert doip_errs(sys).any(it.contains('it would mean nothing')), doip_errs(sys).str()
}

// a [boot] node the network reaches gates its handoff behind a level, by the node gate's rule
fn test_a_doip_node_gates_its_programming_handoff() {
	mut sys := doip_system()
	sys.nodes[0].view.boot = true
	assert doip_errs(sys).any(it.contains('the programming handoff (0x10 02)')), doip_errs(sys).str()
	sys.nodes[0].view.uds_handoff_security = 1
	assert doip_errs(sys).len == 0, doip_errs(sys).str()
}

fn doip_errs(sys sysmodel.System) []string {
	return seg_errs(sys).filter(it.contains('doip') || it.contains('DoIP'))
}

fn test_the_doip_fixture_is_valid() {
	assert doip_errs(doip_system()).len == 0, doip_errs(doip_system()).str()
}

fn test_doip_is_lowered_at_the_endpoint_address() {
	sys := doip_system()
	out := generate_someip_node(sys, sys.nodes[0], sys.buses[0], sysmodel.NodeView{}, both({
		'BenchLoad': 'app'
	}), '') or { panic(err) }
	assert out.contains('[doip]\naddress         = "192.168.0.51"\nlogical_address = 0x7A0\n'), out
	assert !out.contains('functional_address'), out
	// and only where it is declared
	b := sys.nodes[1]
	bout := generate_someip_node(sys, b, sys.buses[0], b.view, both({
		'LampCmd':   'bench'
		'BenchLoad': 'bench'
	}), '') or { panic(err) }
	assert !bout.contains('[doip]'), bout
}

// the endpoint's subnet rides beside its address, into [doip] and the eth bus alike — only what
// system.toml configures, so a node without it generates exactly as before
fn test_the_subnet_is_lowered_beside_the_address() {
	mut sys := doip_system()
	views := {
		'BenchLoad': 'app'
	}
	plain := generate_someip_node(sys, sys.nodes[0], sys.buses[0], sysmodel.NodeView{}, both(views),
		'') or { panic(err) }
	assert !plain.contains('netmask') && !plain.contains('gateway'), plain
	sys.nodes[0].endpoint_netmask = '255.255.0.0'
	sys.nodes[0].endpoint_gateway = '192.168.0.254'
	assert seg_errs(sys).len == 0, seg_errs(sys).str()
	out := generate_someip_node(sys, sys.nodes[0], sys.buses[0], sysmodel.NodeView{}, both(views),
		'') or { panic(err) }
	assert out.contains('[bus.eth0]\nkind      = "eth"\ninterface = "192.168.0.51"\nnetmask   = "255.255.0.0"\ngateway   = "192.168.0.254"\ncore      = 0\n'), out
	assert out.contains('[doip]\naddress         = "192.168.0.51"\nnetmask         = "255.255.0.0"\ngateway         = "192.168.0.254"\nlogical_address = 0x7A0\n'), out
	// one key alone is carried alone (the other keeps its default)
	sys.nodes[0].endpoint_gateway = none
	one := doip_section(sys.nodes[0]).join('\n')
	assert one.contains('netmask         = "255.255.0.0"') && !one.contains('gateway'), one
}

// syscheck refuses a subnet driver/eth cannot bring up, by tools/netcfg's rule (the node gate's)
fn test_a_subnet_the_node_cannot_bring_up_is_refused() {
	for c in [
		['255.0.255.0', '', 'not a contiguous mask'],
		['255.255.255.x', '', 'netmask "255.255.255.x" is not a dotted IPv4 address'],
		['255.255.255.0', '192.168.1.1',
			'gateway "192.168.1.1" is not on the subnet 192.168.0.0/255.255.255.0'],
		['', '192.168.0.0', 'gateway "192.168.0.0" is the network address'],
		['255.255.0.0', '192.168.255.255', 'gateway "192.168.255.255" is the broadcast address'],
	] {
		mut sys := doip_system()
		if c[0] != '' {
			sys.nodes[0].endpoint_netmask = c[0]
		}
		if c[1] != '' {
			sys.nodes[0].endpoint_gateway = c[1]
		}
		assert seg_errs(sys).any(it.contains(c[2])), '${c}: ${seg_errs(sys)}'
	}
	// a DoIP node's address is judged on its subnet: .255 is a host of a /16, its own gateway is not
	mut sys := doip_system()
	sys.nodes[0].endpoint = '192.168.0.255'
	sys.nodes[0].endpoint_netmask = '255.255.0.0'
	assert doip_errs(sys).len == 0, doip_errs(sys).str()
	sys.nodes[0].endpoint_gateway = '192.168.0.255'
	assert doip_errs(sys).any(it.contains('is its own gateway')), doip_errs(sys).str()
	// ...and so is a SOME/IP-only node's, once it configures one
	sys = tel_system()
	sys.nodes[1].endpoint_gateway = '192.168.0.190'
	assert seg_errs(sys).any(it.contains('endpoint address "192.168.0.190" is its own gateway')), seg_errs(sys).str()
	sys.nodes[1].endpoint_gateway = none
	sys.nodes[1].endpoint_netmask = '255.255.255.192'
	sys.nodes[1].endpoint = '192.168.0.191'
	assert seg_errs(sys).any(it.contains('address "192.168.0.191" is the broadcast address of 192.168.0.128/255.255.255.192')), seg_errs(sys).str()
	// and only where NetX brings it up: a host member binds on the host's own network
	sys = tel_system()
	sys.nodes[1].view.is_threadx = false
	sys.nodes[1].endpoint_netmask = '255.255.0.0'
	assert seg_errs(sys).any(it.contains('configures a netmask or gateway, but it is not a threadx target')), seg_errs(sys).str()
	sys = tel_system()
	sys.nodes[1].endpoint_not_str = ['netmask']
	assert seg_errs(sys).any(it.contains('endpoint `netmask` must be a string')), seg_errs(sys).str()
}

fn test_a_functional_address_is_carried_through() {
	mut sys := doip_system()
	sys.nodes[0].has_doip_functional = true
	sys.nodes[0].doip_functional = 0xE400
	sys.nodes[0].doip_functional_raw = 0xE400
	assert doip_errs(sys).len == 0, doip_errs(sys).str()
	assert doip_section(sys.nodes[0]).contains('functional_address = 0xE400')
}

fn test_doip_needs_a_logical_address_in_the_entity_ranges() {
	mut sys := doip_system()
	sys.nodes[0].has_doip_logical = false
	assert doip_errs(sys).any(it.contains('doip needs `logical`')), doip_errs(sys).str()
	for bad in [i64(0), 0x0E00, 0x0FFF, 0x8000, 0xE400] {
		sys = doip_system()
		sys.nodes[0].doip_logical_raw = bad
		sys.nodes[0].doip_logical = u32(bad)
		assert doip_errs(sys).any(it.contains('is not an entity address')), '0x${bad.hex()}: ${doip_errs(sys)}'
	}
	sys = doip_system()
	sys.nodes[0].doip_logical_int = false
	assert doip_errs(sys).any(it.contains('`logical` must be an integer')), doip_errs(sys).str()
}

// the entity's ISO 13400-2 transport policy is the system's too: lowered one-to-one into [doip]
// under the same names, absent keys left to comm/doip's defaults
fn test_the_doip_transport_policy_is_lowered() {
	mut sys := doip_system()
	sys.nodes[0].doip_policy = doipcfg.Policy{
		testers:     [i64(0x0E00), 0x0E80]
		has_testers: true
		types:       [i64(0x00), 0xE1]
		has_types:   true
		ints:        {
			'general_inactivity_ms': i64(60000)
			'announce_count':        0
		}
	}
	assert doip_errs(sys).len == 0, doip_errs(sys).str()
	sec := doip_section(sys.nodes[0]).join('\n')
	for want in ['testers = [0x0E00, 0x0E80]', 'activation_types = [0x00, 0xE1]',
		'general_inactivity_ms = 60000', 'announce_count = 0'] {
		assert sec.contains(want), sec
	}
	assert !sec.contains('initial_inactivity_ms') && !sec.contains('announce_interval_ms'), sec
	// and nothing of it where nothing is declared
	plain := doip_section(doip_system().nodes[0]).join('\n')
	assert !plain.contains('testers') && !plain.contains('_ms'), plain
}

fn test_a_doip_policy_the_entity_cannot_serve_is_refused() {
	cases := {
		'0x0001 is not a tester address':  doipcfg.Policy{
			testers: [i64(0x0001)]
		}
		'lists 0x0E00 twice':              doipcfg.Policy{
			testers: [i64(0x0E00), 0x0E00]
		}
		'lists 9 addresses':               doipcfg.Policy{
			testers: []i64{len: 9, init: 0x0E00 + index}
		}
		'`testers` is empty':              doipcfg.Policy{
			has_testers: true
		}
		'`activation_types` is empty':     doipcfg.Policy{
			has_types: true
		}
		'activation type 0xE0 is not one': doipcfg.Policy{
			types: [i64(0xE0)]
		}
		'activation type 0x02 is not one': doipcfg.Policy{
			types: [i64(0x02)]
		}
		'initial <= general':              doipcfg.Policy{
			ints: {
				'initial_inactivity_ms': i64(20000)
				'general_inactivity_ms': 10000
			}
		}
		'`announce_count` 11':             doipcfg.Policy{
			ints: {
				'announce_count': i64(11)
			}
		}
		'at most 10000 ms in all':         doipcfg.Policy{
			ints: {
				'announce_count':       i64(4)
				'announce_interval_ms': 3000
			}
		}
	}
	for want, pol in cases {
		mut sys := doip_system()
		sys.nodes[0].doip_policy = pol
		assert doip_errs(sys).any(it.contains(want)), '${want}: ${doip_errs(sys)}'
	}
	for k, want in {
		'announce_interval_ms': '`announce_interval_ms` must be an integer'
		'testers':              '`testers` must be a list of integers'
	} {
		mut sys := doip_system()
		sys.nodes[0].doip_not_int = [k]
		assert doip_errs(sys).any(it.contains(want)), '${want}: ${doip_errs(sys)}'
	}
}

// parse: the keys land where the lowering reads them, a non-integer is named, a typo is unknown
fn test_the_doip_policy_keys_are_parsed() {
	dir := os.join_path(os.temp_dir(), 'sysgen_doip_policy_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'system.toml'), '
[[node]]
name = "a"
ecu  = "a.toml"
doip = { logical = 0x07A0, testers = [0x0E00], activation_types = [0x00, 0xE1], initial_inactivity_ms = 1000, announce_interval_ms = 2.5, tester = 1 }
') or {
		panic(err)
	}
	sys := sysmodel.parse_system(os.join_path(dir, 'system.toml')) or { panic(err) }
	n := sys.nodes[0]
	assert n.doip_policy.has_testers && n.doip_policy.testers == [i64(0x0E00)]
	assert n.doip_policy.has_types && n.doip_policy.types == [i64(0x00), 0xE1]
	assert n.doip_policy.int_of('initial_inactivity_ms') == 1000
	assert n.doip_policy.int_of('general_inactivity_ms') == 300000 // the default
	assert n.doip_not_int == ['announce_interval_ms']
	assert n.doip_unknown == ['tester']
	// and lowered back as written
	assert doip_section(n).join('\n').contains('testers = [0x0E00]\nactivation_types = [0x00, 0xE1]\ninitial_inactivity_ms = 1000')
}

fn test_two_entities_at_one_logical_address_are_refused() {
	mut sys := doip_system()
	sys.nodes[1].has_doip = true
	sys.nodes[1].has_doip_logical = true
	sys.nodes[1].doip_logical = 0x07A0
	sys.nodes[1].doip_logical_raw = 0x07A0
	assert seg_errs(sys).any(it.contains('doip logical address 0x7a0 shared by "telem" and "bench"')), seg_errs(sys).str()
}

fn test_a_functional_address_outside_its_range_is_refused() {
	mut sys := doip_system()
	sys.nodes[0].has_doip_functional = true
	sys.nodes[0].doip_functional_raw = 0x07DF
	assert doip_errs(sys).any(it.contains('outside the functional range')), doip_errs(sys).str()
}

fn test_an_unknown_doip_key_is_refused() {
	mut sys := doip_system()
	sys.nodes[0].doip_unknown = ['address']
	assert doip_errs(sys).any(it.contains('doip has unknown key "address"')), doip_errs(sys).str()
}

fn test_doip_needs_the_endpoint_it_answers_at() {
	mut sys := doip_system()
	sys.nodes[0].has_endpoint = false
	sys.nodes[0].endpoint = ''
	assert doip_errs(sys).any(it.contains('declares `doip` but no `endpoint`')), doip_errs(sys).str()
}

// UDP 13400 is DoIP's announcement socket on the node: SOME/IP cannot listen there too.
fn test_a_someip_port_of_13400_beside_doip_is_refused() {
	mut sys := doip_system()
	sys.nodes[0].port = 13400
	sys.nodes[0].port_raw = 13400
	assert doip_errs(sys).any(it.contains('endpoint port 13400 is DoIP')), doip_errs(sys).str()
}

fn test_doip_needs_the_diagnostic_server_it_carries() {
	mut sys := doip_system()
	sys.nodes[0].diag = sysmodel.Diag{}
	assert doip_errs(sys).any(it.contains('has no `diag` allocation')), doip_errs(sys).str()
	sys = doip_system()
	sys.nodes[0].view.isotp_conns = []
	assert doip_errs(sys).any(it.contains('0 [isotp] connection(s)')), doip_errs(sys).str()
	sys = doip_system()
	sys.nodes[0].view.is_threadx = false
	assert doip_errs(sys).any(it.contains('is not a threadx target')), doip_errs(sys).str()
}

// The node's [doip] is the SYSTEM's now: a hand-written one beside the lowered one is a second
// network identity (and two tables of one name).
fn test_an_authored_doip_table_is_refused() {
	mut sys := doip_system()
	sys.nodes[0].view.has_doip = true
	assert seg_errs(sys).any(it.contains('authors bus wiring (a [doip])')), seg_errs(sys).str()
}

// A DoIP-only node — on CAN alone, no segment — may declare an endpoint for it; a SOME/IP port on
// it would be dead configuration.
fn test_a_doip_only_node_may_carry_an_endpoint_without_a_port() {
	mut sys := doip_system()
	sys.buses << sysmodel.Bus{
		name:      'pt'
		kind:      'can'
		interface: 'can0'
	}
	mut n := sys.nodes[0]
	n.name = 'ecu'
	n.buses = ['pt']
	n.has_port = false
	n.port = 0
	n.port_raw = 0
	n.endpoint = '192.168.0.52'
	sys.nodes << n
	sys.nodes[0].has_doip = false
	e := seg_errs(sys).filter(it.contains('"ecu"'))
	assert !e.any(it.contains('endpoint')), e.str()
	assert doip_section(n).len > 0
	sys.nodes[sys.nodes.len - 1].has_port = true
	sys.nodes[sys.nodes.len - 1].port_raw = 30490
	assert seg_errs(sys).any(it.contains('"ecu"') && it.contains('has a `port` but it is on no someip bus')), seg_errs(sys).str()
}

// In a COMPOSED system nothing lowers a [[node]]'s `doip`, so it would look effective and do
// nothing — refused there.
fn test_doip_on_a_composed_node_is_refused() {
	mut sys := doip_system()
	e := sysmodel.validate_system(sys).filter(it.severity == .error).map(it.msg)
	assert e.any(it.contains('`doip` on a [[node]] is lowered by sysgen')), e.str()
}

// One endpoint, one [someip]: a second segment would be lowered into nothing (the gateway path
// kept only the last one it saw).
fn test_a_node_on_two_segments_is_refused() {
	mut sys := gateway_member_system()
	sys.buses << sysmodel.Bus{
		name:        'tel2'
		kind:        'someip'
		service:     0x0200
		has_service: true
		version:     1
		has_version: true
	}
	sys.nodes[2].buses << 'tel2'
	assert seg_errs(sys).any(it.contains('is a member of 2 someip buses')), seg_errs(sys).str()
}

// An RPC is answered to the DEFAULT peer — with several partners that is only the first event's,
// which says nothing about who the client is.
fn test_an_rpc_shell_on_a_member_with_two_partners_is_refused() {
	mut sys := tel_system_of_three()
	sys.nodes[1].view.shell_on = true
	sys.nodes[1].view.shell_bus = 'eth0'
	assert seg_errs(sys).any(it.contains('serves its [shell] over SOME/IP')), seg_errs(sys).str()
	// ...one partner is fine (telem's shell on the bench tool)
	mut two := tel_system_of_three()
	two.nodes[0].view.shell_on = true
	two.nodes[0].view.shell_bus = 'eth0'
	assert !seg_errs(two).any(it.contains('serves its [shell]')), seg_errs(two).str()
}

// A frame none of whose signals is declared has no producer: that is reported once, as what it
// is, not also as a unicast violation between members that do not read it.
fn test_an_undeclared_event_is_not_also_a_unicast_violation() {
	mut sys := tel_system()
	sys.frames[1].signals = ['Nope']
	assert !seg_errs(sys).any(it.contains('is read by')), seg_errs(sys).str()
}

fn test_a_doip_address_doip_cannot_bring_up_is_refused() {
	for bad in ['192.168.0.1', '192.168.0.255', '192.168.0', '192.168.0.300'] {
		mut sys := doip_system()
		sys.nodes[0].endpoint = bad
		assert doip_errs(sys).any(it.contains('is not a host address DoIP can bring up')), '${bad}: ${doip_errs(sys)}'
	}
}

// A DoIP-only node is on no segment, so the segment's own address check never sees it.
fn test_a_doip_address_another_node_answers_at_is_refused() {
	mut sys := doip_system()
	sys.buses << sysmodel.Bus{
		name:      'pt'
		kind:      'can'
		interface: 'can0'
	}
	mut n := sys.nodes[0]
	n.name = 'ecu'
	n.buses = ['pt']
	n.has_port = false
	n.doip_logical = 0x07B0
	n.doip_logical_raw = 0x07B0
	n.endpoint = '192.168.0.190' // the bench tool's
	sys.nodes << n
	e := seg_errs(sys).filter(it.contains('both answer at'))
	assert e.len == 1 && e[0].contains('"ecu" and "bench"'), e.str()
}

// A composed node authoring a per-event peer: the composed checks see only [someip].peer.
fn test_an_authored_frame_peer_in_a_composed_system_is_refused() {
	mut sys := tel_system()
	sys.nodes[0].view.frame_peer = true
	e := sysmodel.validate_system(sys).filter(it.severity == .error).map(it.msg)
	assert e.any(it.contains('names its own `peer` or `group`')), e.str()
}

// The shell's bus is resolved as loom2v resolves it: a [shell] naming no bus rides
// [telemetry].bus, so a node whose telemetry is on eth0 serves RPC there all the same — and the
// multi-partner refusal must see it (codex on #343).
fn test_an_inherited_eth_shell_counts_as_rpc_on_the_segment() {
	doc := toml.parse_text('[telemetry]\nenabled = true\nbus = "eth0"\nid = 0x8100\n\n[shell]\nmethod = 0x0001\n') or {
		panic(err)
	}
	view := sysmodel.parse_node_view(doc)
	assert view.shell_on
	assert view.shell_bus == 'eth0', view.shell_bus
	assert view.shell_bus == ecumodel.module_bus(doc, 'shell')
	mut sys := tel_system_of_three()
	sys.nodes[1].view.shell_on = view.shell_on
	sys.nodes[1].view.shell_bus = view.shell_bus
	assert seg_errs(sys).any(it.contains('serves its [shell] over SOME/IP')), seg_errs(sys).str()
	// ...and an explicit bus still wins over the inherited one
	own := toml.parse_text('[telemetry]\nbus = "eth0"\n\n[shell]\nbus = "can0"\n') or { panic(err) }
	assert ecumodel.module_bus(own, 'shell') == 'can0'
	assert sysmodel.parse_node_view(own).shell_bus == 'can0'
}

// codex on #347 r3: the system view refuses an ungated writable DID on a DoIP node itself, with
// the same doipcfg.did_refusals rule the node build applies (and, since #351, loom2v as well)
fn test_an_ungated_writable_did_is_refused_at_the_system() {
	mut sys := doip_system()
	sys.nodes[0].view.did_writes = [doipcfg.DidWrite{
		id:       0x0102
		writable: true
	}]
	assert doip_errs(sys).any(it.contains('DID 0x102 writable from the network')), doip_errs(sys).str()
	sys.nodes[0].view.did_writes[0] = doipcfg.DidWrite{
		id:       0x0102
		writable: true
		security: 1
	}
	assert !doip_errs(sys).any(it.contains('writable from the network')), doip_errs(sys).str()
}

// A DoIP gateway's routes (REQ-NET-019): a CAN node behind it, addressed by its diag `logical`,
// lowered into the gateway's [[doip.route]] — and every route the system could not serve refused.
// @verifies REQ-NET-019
fn route_system() sysmodel.System {
	mut sys := doip_system()
	sys.buses << sysmodel.Bus{
		name:      'edge'
		interface: 'can1'
		kind:      'can'
		fd:        true
	}
	sys.nodes[0].buses << 'edge'
	sys.nodes[0].doip_routes = ['zone']
	sys.nodes << sysmodel.Node{
		name:  'zone'
		ecu:   'zone.toml'
		buses: ['edge']
		diag:  sysmodel.Diag{
			req:         0x7C0
			rsp:         0x7C8
			logical:     0x07C0
			logical_raw: 0x07C0
			has_logical: true
		}
		view:  sysmodel.NodeView{
			isotp_conns: [sysmodel.IsotpConn{
				iface: 'can0'
				rx_id: 0x7C0
				tx_id: 0x7C8
			}]
		}
	}
	return sys
}

fn route_errs(sys sysmodel.System) []string {
	return seg_errs(sys).filter(it.contains('route') || it.contains('logical'))
}

fn test_a_route_is_lowered_into_the_gateways_doip() {
	sys := route_system()
	assert route_errs(sys).len == 0, route_errs(sys).str()
	sec := doip_route_section(sys, sys.nodes[0]).join('\n')
	assert sec.contains('[[doip.route]]')
	assert sec.contains('node    = "zone"')
	assert sec.contains('logical = 0x7C0')
	assert sec.contains('bus     = "can1"') // the gateway's interface on the shared bus
	assert sec.contains('tx_id   = 0x7C0') && sec.contains('rx_id   = 0x7C8')
	assert !sec.contains('max_message') // the node at the default: the key's own
	// a node with a larger maximum: the route carries it, so the gateway refuses a longer request
	// at once (REQ-CAN-TP-023)
	mut big := route_system()
	big.nodes[big.nodes.len - 1].view.isotp_conns[0].max_message = 4095
	assert doip_route_section(big, big.nodes[0]).join('\n').contains('max_message = 4095')
	// a gateway with no routes, and a node that is no gateway, lower nothing
	assert doip_route_section(sys, sys.nodes.last()).len == 0
	assert doip_route_section(doip_system(), doip_system().nodes[0]).len == 0
}

// @verifies REQ-CAN-TP-026
// the route carries the node's [isotp] tx_dl, written only when it is not 8 (the key's own), so the
// gateway sends to a node on a CAN-FD bus at the frame length the node sends at
fn test_a_route_carries_its_nodes_tx_dl() {
	sys := route_system()
	assert !doip_route_section(sys, sys.nodes[0]).join('\n').contains('tx_dl') // 0: none read
	mut eight := route_system()
	eight.nodes[eight.nodes.len - 1].view.isotp_conns[0].tx_dl = 8
	assert !doip_route_section(eight, eight.nodes[0]).join('\n').contains('tx_dl')
	mut fd := route_system()
	fd.nodes[fd.nodes.len - 1].view.isotp_conns[0].tx_dl = 64
	assert doip_route_section(fd, fd.nodes[0]).join('\n').contains('tx_dl = 64')
}

// @verifies REQ-NET-021
// a node on normal fixed addressing: the route carries its derived 29-bit ids and the format, and
// is judged by them like any other (its [isotp] serving on the allocation)
fn test_a_29_bit_node_is_routed_in_its_format() {
	mut sys := route_system()
	zone := sys.nodes.len - 1
	sys.nodes[zone].diag.req = 0x18DA10F1
	sys.nodes[zone].diag.rsp = 0x18DAF110
	sys.nodes[zone].diag.ext = true
	sys.nodes[zone].diag.fixed = true
	sys.nodes[zone].view.isotp_conns[0].rx_id = 0x18DA10F1
	sys.nodes[zone].view.isotp_conns[0].tx_id = 0x18DAF110
	sys.nodes[zone].view.isotp_conns[0].ext = true
	assert route_errs(sys).len == 0, route_errs(sys).str()
	sec := doip_route_section(sys, sys.nodes[0]).join('\n')
	assert sec.contains('tx_id   = 0x18DA10F1') && sec.contains('rx_id   = 0x18DAF110')
	assert sec.contains('ext     = true')
	// the 11-bit node's route states no format
	assert !doip_route_section(route_system(), route_system().nodes[0]).join('\n').contains('ext')
	// a server on the same numbers as 11-bit ids does not serve the allocation
	sys.nodes[zone].view.isotp_conns[0].ext = false
	assert route_errs(sys).any(it.contains('the gateway forwards to the allocation')), route_errs(sys).str()
}

fn test_a_route_the_system_cannot_serve_is_refused() {
	cases := {
		'no such node':                           fn (mut s sysmodel.System) {
			s.nodes[0].doip_routes = ['ghost']
		}
		'answers its own address itself':         fn (mut s sysmodel.System) {
			s.nodes[0].doip_routes = ['zone', s.nodes[0].name]
		}
		'is listed twice':                        fn (mut s sysmodel.System) {
			s.nodes[0].doip_routes = ['zone', 'zone']
		}
		'is a DoIP entity itself':                fn (mut s sysmodel.System) {
			s.nodes[s.nodes.len - 1].has_doip = true
		}
		'and the gateway is not':                 fn (mut s sysmodel.System) {
			s.nodes[0].buses = s.nodes[0].buses.filter(it != 'edge')
		}
		'has no `diag` allocation':               fn (mut s sysmodel.System) {
			s.nodes[s.nodes.len - 1].diag = sysmodel.Diag{}
		}
		'has no `logical`':                       fn (mut s sysmodel.System) {
			s.nodes[s.nodes.len - 1].diag.has_logical = false
		}
		'must be an integer':                     fn (mut s sysmodel.System) {
			s.nodes[s.nodes.len - 1].diag.logical_int = false
		}
		'is not an entity address':               fn (mut s sysmodel.System) {
			s.nodes[s.nodes.len - 1].diag.logical_raw = 0x0E10
		}
		'shared by':                              fn (mut s sysmodel.System) {
			s.nodes[s.nodes.len - 1].diag.logical = 0x07A0
			s.nodes[s.nodes.len - 1].diag.logical_raw = 0x07A0
		}
		'the gateway forwards to the allocation': fn (mut s sysmodel.System) {
			s.nodes[s.nodes.len - 1].view.isotp_conns[0].rx_id = 0x7C1
		}
		'names an address no gateway routes to':  fn (mut s sysmodel.System) {
			s.nodes[0].doip_routes = []
		}
		'must be a list of node names':           fn (mut s sysmodel.System) {
			s.nodes[0].doip_routes_bad = true
		}
		'at most 8':                              fn (mut s sysmodel.System) {
			s.nodes[0].doip_routes = ['zone', 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h']
		}
	}
	for want, mutate in cases {
		mut sys := route_system()
		assert sys.nodes.last().name == 'zone'
		mutate(mut sys)
		errs := route_errs(sys)
		assert errs.any(it.contains(want)), 'expected "${want}": ${errs}'
	}
}

fn test_a_diagnostic_only_gateway_is_a_gateway() {
	// a DoIP gateway on two CAN buses with no [[route]]: it routes diagnostics, which is routing
	mut sys := route_system()
	sys.buses << sysmodel.Bus{
		name:      'compute'
		interface: 'can0'
		kind:      'can'
	}
	sys.nodes[0].buses << 'compute'
	assert !seg_errs(sys).any(it.contains('gateways no route')), seg_errs(sys).str()
}

fn test_a_route_follows_the_bus_the_nodes_server_is_on() {
	// zone on two CAN buses, its [isotp] on the one the gateway is not on
	mut sys := route_system()
	sys.buses << sysmodel.Bus{
		name:      'body'
		interface: 'can0'
		kind:      'can'
	}
	sys.nodes[sys.nodes.len - 1].buses = ['body', 'edge']
	sys.nodes[sys.nodes.len - 1].view.isotp_conns[0].iface = 'can0' // on several buses: by interface
	// (a node on two CAN buses is a gateway of its own — refused here for routing nothing, which is
	// not this test's: the route's own verdict is)
	routed := fn (s sysmodel.System) []string {
		return seg_errs(s).filter(it.contains('doip route to'))
	}
	errs := routed(sys)
	assert errs.any(it.contains('is on bus "body", and the gateway is not')), errs.str()
	// on the shared one, it routes
	sys.nodes[sys.nodes.len - 1].view.isotp_conns[0].iface = 'can1'
	assert routed(sys).len == 0, routed(sys).str()
}

// codex local r7: the route sends the routed node's requests on its request id, and another node
// listening on that id on the same bus — its functional id here — would take them as its own (a
// routed 10 03 would change its session too). The routed node itself, and a listener on another
// bus, are not refused.
fn test_a_route_request_id_another_node_listens_on_is_refused() {
	mut sys := route_system()
	sys.buses << sysmodel.Bus{
		name:      'body'
		interface: 'can2'
		kind:      'can'
	}
	sys.nodes << sysmodel.Node{
		name:  'chassis'
		ecu:   'chassis.toml'
		buses: ['edge']
		view:  sysmodel.NodeView{
			isotp_conns: [sysmodel.IsotpConn{
				iface:         'can0' // its only bus: edge
				rx_id:         0x700
				tx_id:         0x708
				functional_id: 0x7DF
			}]
		}
	}
	sys.nodes << sysmodel.Node{
		name:  'seat'
		ecu:   'seat.toml'
		buses: ['body']
		view:  sysmodel.NodeView{
			isotp_conns: [sysmodel.IsotpConn{
				iface: 'can0'
				rx_id: 0x7C0 // the same id on another bus
				tx_id: 0x7C8
			}]
		}
	}
	listens := fn (s sysmodel.System) []string {
		return seg_errs(s).filter(it.contains('would take the routed requests'))
	}
	assert listens(sys).len == 0, listens(sys).str()
	sys.nodes[sys.nodes.len - 2].view.isotp_conns[0].functional_id = 0x7C0
	errs := listens(sys)
	assert errs.len == 1 && errs[0].contains('isotp functional (rx) id of "chassis"'), errs.str()
	sys.nodes[sys.nodes.len - 2].view.isotp_conns[0].functional_id = 0x7DF
	sys.nodes[sys.nodes.len - 2].view.isotp_conns[0].rx_id = 0x7C0
	assert listens(sys).any(it.contains('isotp rx (rx) id of "chassis"')), listens(sys).str()
	// CAN id 0 is an id like any other (codex local r8)
	sys.nodes[sys.nodes.len - 2].view.isotp_conns[0].rx_id = 0
	sys.nodes[sys.nodes.len - 3].diag.req = 0
	sys.nodes[sys.nodes.len - 3].view.isotp_conns[0].rx_id = 0
	assert sys.nodes[sys.nodes.len - 3].name == 'zone'
	assert listens(sys).any(it.contains('sends its requests on 0x0')), listens(sys).str()
}

// codex local r9: a composed system's gateway authors its own [[doip.route]]; the system reads it
// (node, bus, tx_id) and refuses another node listening on its request id just the same — and a
// route naming no node of the system, since the routed node is told from the others by its name
fn test_an_authored_route_in_a_composed_system_is_checked_for_other_listeners() {
	doc := toml.parse_text('[doip]\nlogical_address = 0x07A0\n\n[[doip.route]]\nnode = "zone"\nlogical = 0x07C0\nbus = "can1"\ntx_id = 0x7C0\nrx_id = 0x7C8\n') or {
		panic(err)
	}
	view := sysmodel.parse_node_view(doc)
	assert view.doip_routes.len == 1
	assert view.doip_routes[0].node == 'zone' && view.doip_routes[0].bus == 'can1'
		&& view.doip_routes[0].tx_id == 0x7C0 && view.doip_routes[0].rx_id == 0x7C8
	mut sys := route_system()
	sys.nodes[0].doip_routes = [] // not the system's: authored by the gateway
	sys.nodes[0].view.doip_routes = view.doip_routes
	sys.nodes.last().diag.has_logical = false // the authored route carries the address itself
	sys.nodes << sysmodel.Node{
		name:  'chassis'
		ecu:   'chassis.toml'
		buses: ['edge']
		view:  sysmodel.NodeView{
			isotp_conns: [sysmodel.IsotpConn{
				iface:         'can0'
				rx_id:         0x700
				tx_id:         0x708
				functional_id: 0x7C0
			}]
		}
	}
	listens := fn (s sysmodel.System) []string {
		return sysmodel.validate_system(s).filter(it.severity == .error).map(it.msg).filter(it.contains('[[doip.route]]')
			|| it.contains('would take the routed requests'))
	}
	errs := listens(sys)
	assert errs.len == 1 && errs[0].contains('isotp functional (rx) id of "chassis"'), errs.str()
	sys.nodes.last().view.isotp_conns[0].functional_id = 0x7DF
	assert listens(sys).len == 0, listens(sys).str()
	sys.nodes[0].view.doip_routes = [sysmodel.AuthoredRoute{
		node:  'ghost'
		bus:   'can1'
		tx_id: 0x7C0
	}]
	assert listens(sys).any(it.contains('names no node of this system')), listens(sys).str()
	// the node it names must listen and answer where the route sends and listens (codex #405 r1)
	unanswered := fn (s sysmodel.System) []string {
		return sysmodel.validate_system(s).filter(it.severity == .error).map(it.msg).filter(it.contains('would go unanswered'))
	}
	sys.nodes[0].view.doip_routes = view.doip_routes
	assert unanswered(sys).len == 0, unanswered(sys).str()
	for bad in [
		sysmodel.AuthoredRoute{ node: 'zone', bus: 'can1', tx_id: 0x7C1, rx_id: 0x7C8 }, // another request id
		sysmodel.AuthoredRoute{ node: 'zone', bus: 'can1', tx_id: 0x7C0, rx_id: 0x7C9 }, // another response id
		sysmodel.AuthoredRoute{ node: 'chassis', bus: 'can1', tx_id: 0x7C0, rx_id: 0x7C8 }, // a node that does not serve there
	] {
		sys.nodes[0].view.doip_routes = [bad]
		assert unanswered(sys).len == 1, '${bad}: ${unanswered(sys)}'
	}
	// one gateway per routed node: a second route to it, from this gateway or another, is refused
	twice := fn (s sysmodel.System) []string {
		return sysmodel.validate_system(s).filter(it.severity == .error).map(it.msg).filter(it.contains('routes to it already'))
	}
	sys.nodes[0].view.doip_routes = view.doip_routes
	assert twice(sys).len == 0, twice(sys).str()
	sys.nodes[0].view.doip_routes = [view.doip_routes[0], view.doip_routes[0]]
	assert listens(sys).any(it.contains('is listed twice')), listens(sys).str()
	assert twice(sys).len == 0, twice(sys).str()
	sys.nodes[0].doip_routes = ['zone'] // the system's route, lowered into the same gateway's table
	sys.nodes[0].view.doip_routes = view.doip_routes
	assert twice(sys).len == 0, twice(sys).str()
	sys.nodes[0].doip_routes = []
	sys.nodes[0].view.doip_routes = view.doip_routes
	mut gw2 := sys.nodes[0]
	gw2.name = 'gw2'
	sys.nodes << gw2
	assert twice(sys).len == 1 && twice(sys)[0].contains('"gw2"'), twice(sys).str()
}

// @verifies REQ-CAN-TP-023
// an authored route carries its node's maximum message: the gateway refuses a longer routed request
// by it, so a route whose max_message is not the node's [isotp] max_message is refused — absent, it
// is the default
fn test_an_authored_routes_maximum_is_its_nodes() {
	doc := toml.parse_text('[doip]\nlogical_address = 0x07A0\n\n[[doip.route]]\nnode = "zone"\nlogical = 0x07C0\nbus = "can1"\ntx_id = 0x7C0\nrx_id = 0x7C8\n') or {
		panic(err)
	}
	view := sysmodel.parse_node_view(doc)
	assert view.doip_routes[0].max_message == 520
	mut sys := route_system()
	sys.nodes[0].doip_routes = []
	sys.nodes[0].view.doip_routes = view.doip_routes
	sys.nodes.last().diag.has_logical = false
	sized := fn (s sysmodel.System) []string {
		return sysmodel.validate_system(s).filter(it.severity == .error && it.req == 'REQ-CAN-TP-023').map(it.msg)
	}
	assert sized(sys).len == 0, sized(sys).str()
	sys.nodes.last().view.isotp_conns[0].max_message = 4095
	errs := sized(sys)
	assert errs.len == 1 && errs[0].contains('its max_message is 520')
		&& errs[0].contains('[isotp] max_message is 4095'), errs.str()
	big := toml.parse_text('[doip]\nlogical_address = 0x07A0\n\n[[doip.route]]\nnode = "zone"\nlogical = 0x07C0\nbus = "can1"\ntx_id = 0x7C0\nrx_id = 0x7C8\nmax_message = 4095\n') or {
		panic(err)
	}
	sys.nodes[0].view.doip_routes = sysmodel.parse_node_view(big).doip_routes
	assert sized(sys).len == 0, sized(sys).str()
}

// @verifies REQ-CAN-TP-026
// an authored route carries its node's frame length: the gateway sends to the node at the route's
// tx_dl, so a route whose tx_dl is not the node's [isotp] tx_dl is refused — absent, either is 8
fn test_an_authored_routes_tx_dl_is_its_nodes() {
	doc := toml.parse_text('[doip]\nlogical_address = 0x07A0\n\n[[doip.route]]\nnode = "zone"\nlogical = 0x07C0\nbus = "can1"\ntx_id = 0x7C0\nrx_id = 0x7C8\n') or {
		panic(err)
	}
	view := sysmodel.parse_node_view(doc)
	assert view.doip_routes[0].tx_dl == 8 && view.doip_routes[0].dl() == 8
	mut sys := route_system()
	sys.nodes[0].doip_routes = []
	sys.nodes[0].view.doip_routes = view.doip_routes
	sys.nodes.last().diag.has_logical = false
	framed := fn (s sysmodel.System) []string {
		return sysmodel.validate_system(s).filter(it.severity == .error && it.req == 'REQ-CAN-TP-026').map(it.msg)
	}
	assert framed(sys).len == 0, framed(sys).str()
	sys.nodes.last().view.isotp_conns[0].tx_dl = 64
	errs := framed(sys)
	assert errs.len == 1 && errs[0].contains('its tx_dl is 8')
		&& errs[0].contains('[isotp] tx_dl is 64'), errs.str()
	fd := toml.parse_text('[doip]\nlogical_address = 0x07A0\n\n[[doip.route]]\nnode = "zone"\nlogical = 0x07C0\nbus = "can1"\ntx_id = 0x7C0\nrx_id = 0x7C8\ntx_dl = 64\n') or {
		panic(err)
	}
	sys.nodes[0].view.doip_routes = sysmodel.parse_node_view(fd).doip_routes
	assert sys.nodes[0].view.doip_routes[0].tx_dl == 64
	assert framed(sys).len == 0, framed(sys).str()
	sys.nodes.last().view.isotp_conns[0].tx_dl = 0 // a node at the default: the route's 64 is wrong
	assert framed(sys).len == 1, framed(sys).str()
}

// an authored route is held to what a system's route is: its node no DoIP entity of its own, its
// address no other node's, and its request id transmitted by the gateway alone (codex #405 r4)
fn test_an_authored_route_is_held_to_the_system_routes_rules() {
	doc := toml.parse_text('[doip]\nlogical_address = 0x07A0\n\n[[doip.route]]\nnode = "zone"\nlogical = 0x07C0\nbus = "can1"\ntx_id = 0x7C0\nrx_id = 0x7C8\n') or {
		panic(err)
	}
	view := sysmodel.parse_node_view(doc)
	assert view.has_doip_logical && view.doip_logical == 0x07A0
	assert view.doip_routes[0].has_logical && view.doip_routes[0].logical == 0x07C0
	mut sys := route_system()
	sys.nodes[0].doip_routes = []
	sys.nodes[0].view.has_doip = true
	sys.nodes[0].view.has_doip_logical = true
	sys.nodes[0].view.doip_logical = 0x07A0
	sys.nodes[0].view.doip_routes = view.doip_routes
	sys.nodes.last().diag.has_logical = false
	errs := fn (s sysmodel.System) []string {
		return sysmodel.validate_system(s).filter(it.severity == .error).map(it.msg).filter(it.contains('[[doip.route]]')
			|| it.contains('doip route to'))
	}
	assert errs(sys).len == 0, errs(sys).str()
	// the routed node is a DoIP entity itself
	sys.nodes.last().view.has_doip = true
	assert errs(sys).any(it.contains('is a DoIP entity itself')), errs(sys).str()
	sys.nodes.last().view.has_doip = false
	// its address is the gateway's own
	sys.nodes[0].view.doip_routes = [sysmodel.AuthoredRoute{
		node:        'zone'
		bus:         'can1'
		tx_id:       0x7C0
		rx_id:       0x7C8
		logical:     0x07A0
		has_logical: true
	}]
	assert errs(sys).any(it.contains('logical address 0x7a0 is "')), errs(sys).str()
	sys.nodes[0].view.doip_routes = view.doip_routes
	// a route with no `logical` names no address, and claims none
	no_logical := toml.parse_text('[doip]\n[[doip.route]]\nnode = "zone"\nbus = "can1"\ntx_id = 0x7C0\nrx_id = 0x7C8\n') or {
		panic(err)
	}
	bare := sysmodel.parse_node_view(no_logical)
	assert !bare.has_doip_logical && !bare.doip_routes[0].has_logical
	// the request id is an application frame of the bus's DBC
	root := os.join_path(os.temp_dir(), 'route_dbc_${os.getpid()}_${rand.u32()}')
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'edge.dbc'), 'BO_ 1984 Diag: 8 Vector__XXX\n') or { panic(err) }
	sys.dir = root
	sys.buses.last().dbc = 'edge.dbc'
	assert errs(sys).any(it.contains('which is DBC application frame "Diag" there')), errs(sys).str()
}

fn test_a_single_bus_gateway_routes_on_its_can0() {
	mut sys := route_system()
	sys.nodes[0].buses = ['edge'] // the gateway's only bus: it sees it as can0, as its config names it
	sec := doip_route_section(sys, sys.nodes[0]).join('\n')
	assert sec.contains('bus     = "can0"'), sec
}

// diag `logical` is lowered by sysgen alone: in a composed system it would look effective and do
// nothing, so it is refused there like `doip`
fn test_a_routed_logical_address_in_a_composed_system_is_refused() {
	sys := route_system()
	e := sysmodel.validate_system(sys).filter(it.severity == .error).map(it.msg)
	assert e.any(it.contains('diag `logical` is lowered into a DoIP gateway')), e.str()
}

// gen-net.env: every endpoint as the system resolved it, for the bench scripts to read
fn test_net_env_lists_each_endpoint_as_resolved() {
	mut s := tel_system()
	assert net_env(s)! == '# generated by sysgen from system.toml — the addresses of this generation\nTELEM_ADDR=192.168.0.51\nTELEM_PORT=30490\nBENCH_ADDR=192.168.0.190\nBENCH_PORT=30491\n'
	s.subnet_override = '10.20.0.0/16'
	assert !net_env(s)!.contains('BLOB_NET_SUBNET'), 'an override no segment took is not recorded'
	s.subnet_applied = true
	assert net_env(s)!.contains('\n# BLOB_NET_SUBNET=10.20.0.0/16\n')
	s.nodes = s.nodes.map(sysmodel.Node{
		...it
		has_endpoint: false
	})
	assert net_env(s)! == ''
	s.nodes = s.nodes.map(sysmodel.Node{
		...it
		has_endpoint: true
	})
	s.nodes[1].name = 'TELEM'
	net_env(s) or {
		assert err.msg().contains('differ only in case')
		return
	}
	assert false, 'telem and TELEM share one key'
}

// A plain IP host on the segment (`someip = false`): system_full's OTA gateway, an address on the
// bench network that speaks no SOME/IP. It needs no port and no event, gets no SOME/IP half, and
// its address reaches gen-net.env like a member's.
fn ip_host() sysmodel.Node {
	return sysmodel.Node{
		name:         'tcu'
		ecu:          'nodes/tcu/ecu.toml'
		buses:        ['tel']
		endpoint:     '192.168.0.52'
		has_endpoint: true
		someip:       false
	}
}

fn test_an_ip_host_needs_no_port_and_no_event() {
	mut sys := tel_system()
	sys.nodes << ip_host()
	assert seg_errs(sys) == [], seg_errs(sys).str()
	// not a member of the service: the segment is still the two members, each the other's peer
	assert sys.someip_members('tel').map(it.name) == ['telem', 'bench']
	out := generate_someip_node(sys, sys.nodes[0], sys.buses[0], sysmodel.NodeView{}, both({
		'BenchLoad': 'app'
	}), '') or { panic(err) }
	assert out.contains('peer    = "192.168.0.190:30491"'), out
}

fn test_an_ip_host_is_lowered_without_a_someip_half() {
	mut sys := tel_system()
	sys.nodes << ip_host()
	out := generate_someip_node(sys, sys.nodes[2], sys.buses[0], sysmodel.NodeView{}, both(map[string]string{}),
		'[[partition]]\nname = "ota"') or { panic(err) }
	assert !out.contains('[bus.eth0]') && !out.contains('[someip]') && !out.contains('[[frame]]'), out
	assert out.contains('[[partition]]'), out
}

fn test_net_env_lists_an_ip_host_without_a_port() {
	mut sys := tel_system()
	sys.nodes << ip_host()
	env := net_env(sys)!
	assert env.ends_with('BENCH_PORT=30491\nTCU_ADDR=192.168.0.52\n'), env
	assert !env.contains('TCU_PORT'), env
}

// The explicit marker is what lets a port be optional: a member that forgot its port AND its
// events is still refused for both, never read as an IP host.
fn test_a_member_without_port_or_event_is_still_refused() {
	mut sys := tel_system()
	mut n := ip_host()
	n.someip = none
	sys.nodes << n
	e := seg_errs(sys).filter(it.contains('"tcu"'))
	assert e.any(it.contains('has no `port`')), e.str()
	assert e.any(it.contains('exchanges no event')), e.str()
}

fn test_an_ip_host_that_claims_more_is_refused() {
	// a port: where a SOME/IP member listens
	mut port := tel_system()
	port.nodes << sysmodel.Node{
		...ip_host()
		port:     30492
		port_raw: 30492
		has_port: true
	}
	assert seg_errs(port).any(it.contains('"tcu"') && it.contains('has a `port` but says `someip = false`')), seg_errs(port).str()
	// an event it sends or reads: only a member exchanges them
	mut reads := tel_system()
	reads.nodes << sysmodel.Node{
		...ip_host()
		view: sysmodel.NodeView{
			fb_reads: ['BenchLoad']
		}
	}
	assert seg_errs(reads).any(it.contains('"tcu": reads signal "BenchLoad" on someip bus "tel"')), seg_errs(reads).str()
	mut sends := tel_system()
	sends.nodes << ip_host()
	sends.signals[1].producer = 'tcu'
	assert seg_errs(sends).any(it.contains('"tcu": produces signal "LampCmd"')), seg_errs(sends).str()
	// the key on a node on no segment says nothing
	mut off := tel_system()
	off.buses << sysmodel.Bus{
		name:      'pt'
		kind:      'can'
		interface: 'can0'
	}
	off.nodes << sysmodel.Node{
		...ip_host()
		buses: ['pt']
	}
	assert seg_errs(off).any(it.contains('"tcu": its endpoint sets `someip` but it is on no someip bus')), seg_errs(off).str()
	// and an IP host still answers at an address of its own
	mut dup := tel_system()
	dup.nodes << sysmodel.Node{
		...ip_host()
		endpoint: '192.168.0.51'
	}
	assert seg_errs(dup).any(it.contains('nodes "telem" and "tcu" both answer at')), seg_errs(dup).str()
}

// an IP host's address reaches no node gate (nothing is lowered for it), so syscheck judges it as
// a host of its subnet — the rule a `host` number already meets
fn test_an_ip_host_address_is_judged_as_a_host_of_its_subnet() {
	for addr, want in {
		'192.168.0.520': 'address "192.168.0.520"'
		'192.168.0.0':   'is the network address of'
		'192.168.0.255': 'is the broadcast address of'
		'192.168.0.1':   'is its own gateway'
	} {
		mut sys := tel_system()
		sys.nodes << sysmodel.Node{
			...ip_host()
			endpoint:    addr
			has_address: true
		}
		assert seg_errs(sys).any(it.contains('"tcu"') && it.contains(want)), '${addr}: ${seg_errs(sys)}'
	}
}

// a netmask or gateway on an IP host reaches nothing: refused as dead configuration, once
fn test_an_ip_host_subnet_keys_are_refused() {
	for key in ['netmask', 'gateway'] {
		mut sys := tel_system()
		mut n := ip_host()
		if key == 'netmask' {
			n.endpoint_netmask = '255.255.0.0'
		} else {
			n.endpoint_gateway = '192.168.0.254'
		}
		sys.nodes << n
		e := seg_errs(sys).filter(it.contains('"tcu"'))
		assert e.len == 1 && e[0].contains('configures a netmask or gateway but says `someip = false`'), '${key}: ${e}'
	}
}

// the node checks run whatever the segment's member count: a lone member beside an IP host still
// hears about the IP host's duplicate address and its nm
fn test_a_lone_member_segment_still_reports_its_nodes() {
	mut sys := tel_system()
	sys.nodes = [sys.nodes[0]]
	sys.nodes << sysmodel.Node{
		...ip_host()
		endpoint:     '192.168.0.51'
		nm:           0x14
		has_nm_alloc: true
	}
	e := seg_errs(sys)
	assert e.any(it.contains('has 1 member(s)')), e.str()
	assert e.any(it.contains('nodes "telem" and "tcu" both answer at')), e.str()
	assert e.any(it.contains('"tcu": is on someip bus "tel" only, and declares `nm`')), e.str()
}

// a composed system lowers nothing, so `someip` there would look effective and do nothing
fn test_someip_on_a_composed_node_is_refused() {
	mut sys := tel_system()
	sys.nodes << ip_host()
	e := sysmodel.validate_system(sys).filter(it.severity == .error).map(it.msg)
	assert e.any(it.contains('"tcu": endpoint `someip` is read by sysgen')), e.str()
}

// both: the same partition map for writers and readers, as these fixtures name one partition per signal.
fn both(m map[string]string) SigParts {
	return SigParts{
		writer: m
		reader: m
	}
}

// A gateway whose comm thread runs on its primary bus ([telemetry].bus) owns signals there and on
// the buses it routes on: its FB's are lowered beside the routes, each on its own bus.
fn test_a_gateway_owns_signals_on_its_primary_and_route_buses() {
	mut sys := gateway_member_system()
	sys.nodes[2].view.has_telemetry = true
	sys.nodes[2].view.telem_bus = 'can0'
	for name, bus in {
		'Mode':  'pt'
		'Other': 'body'
	} {
		sys.signals << sysmodel.SysSignal{
			name:     name
			producer: 'gw'
			bus:      bus
			frame:    '${name}Frame'
			cycle_ms: 100
			fields:   {
				'v': 'u32'
			}
		}
	}
	sys.signals << sysmodel.SysSignal{
		name:     'Press'
		producer: 'pt_node'
		bus:      'pt'
		fields:   {
			'n': 'u32'
		}
	}
	sys.nodes[2].view.fb_writes << 'Mode'
	sys.nodes[2].view.fb_writes << 'Other'
	sys.nodes[2].view.fb_reads << 'Press'
	assert !seg_errs(sys).any(it.contains('reads/writes system signal')), seg_errs(sys).str()
	g := sys.nodes[2]
	out := generate_gateway_node(sys, g, '[target]\nkind = "threadx"', g.view, both({
		'Mode':     'gateway'
		'Other':    'gateway'
		'Press':    'gateway'
		'GwUptime': 'gateway'
	})) or { panic(err) }
	assert out.contains('name   = "Mode"\nfields = { v = "u32" }\nfrom   = "gateway"\nto     = "can0"'), out
	assert out.contains('name = "ModeFrame"\n  bus  = "can0"'), out
	assert out.contains('name   = "Press"\nfields = { n = "u32" }\nfrom   = "can0"\nto     = "gateway"'), out
	// on the bus it routes on, its own channel there
	assert out.contains('name   = "Other"\nfields = { v = "u32" }\nfrom   = "gateway"\nto     = "can1"'), out
	assert out.contains('name = "OtherFrame"\n  bus  = "can1"'), out
	// its own frame is not routed: the forwarder hears only what the gateway receives
	sys.routes << sysmodel.Route{
		gateway: 'gw'
		frame:   'ModeFrame'
		from:    'pt'
		to:      'body'
	}
	assert seg_errs(sys).any(it.contains('"Mode" on "pt" is the gateway\'s own signal')), seg_errs(sys).str()
}
