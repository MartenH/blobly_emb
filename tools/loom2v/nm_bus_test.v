module main

import toml
import tools.candb

// A gateway's NM instance on another of its route buses ([[nm_bus]]): read and sent on that bus's
// channel, gating what the node forwards onto that bus, held up by a routed DoIP exchange there.

fn two_cluster_gateway() Model {
	return Model{
		telem:  TelemetryCfg{
			bus: 'can0'
		}
		nm:     NmCfg{
			on:       true
			node:     0x11
			alive_id: 0x511
			buses:    [
				NmBusCfg{
					bus:      'can1'
					alive_id: 0x611
					peers_lo: 0x600
					peers_hi: 0x63F
					cycle_ms: 1000
				},
			]
		}
		routes: [
			Route{
				from_bus:  'can0'
				from_id:   0x120
				from_dlc:  8
				to_bus:    'can1'
				to_id:     0x130
				signal:    'VehicleSpeed'
				raw_ident: true
				dst_sg:    candb.Signal{
					name:   'VehicleSpeed'
					length: 32
				}
			},
			Route{
				from_bus:  'can0'
				from_id:   0x121
				from_dlc:  8
				to_bus:    'can2'
				to_id:     0x140
				raw_ident: true
			},
		]
	}
}

fn test_a_route_onto_the_instance_bus_waits_for_it() {
	m := two_cluster_gateway()
	a := gateway_forward_arms(m, 'can0').join('\n')
	assert a.contains('if g_nm_can1.awake() && ch_can1.tx_ready() {')
	// a bus in no cluster of this node is not gated
	assert a.contains('if ch_can2.tx_ready() {')
	assert !a.contains('awake() && ch_can2')
}

fn test_the_instance_reads_and_sends_on_its_bus() {
	m := two_cluster_gateway()
	rx := nm_bus_rx_arm(m, 'can1').join('\n')
	assert rx.contains('rx.id >= u32(0x600) && rx.id <= u32(0x63f) && !rx.ext')
	assert rx.contains('g_nm_can1.on_peers(C.board_now_us(), *rx)')
	assert nm_bus_rx_arm(m, 'can2') == []
	assert nm_bus_rx_arm(m, 'can0') == [] // [nm]'s own arm is in the telemetry bus's drain
	tx := nm_produce_drain(m, -1, map[string]int{}).join('\n')
	assert tx.contains('for ch.tx_ready() && g_nm.produce(t1, mut nm_txf) {')
	assert tx.contains('for ch_can1.tx_ready() && g_nm_can1.produce(t1, mut nm_txf) {')
	assert !tx.contains('g_nm_can1.hold') // no routed exchange on can1
	assert !tx.contains('demand')
	assert nm_module_globals(m).join('\n').contains('g_nm_can1 nm_can.NmModule')
	init := nm_module_init(m).join('\n')
	assert init.contains('g_nm_can1.init(u8(0x11), u32(0x611), u64(0), nm.Timings{')
	assert init.contains('msg_cycle_us:  1000000')
	assert init.contains('g_nm_can1.request(C.board_now_us())')
	man := nm_manifest_frames(m)
	assert 'alive,0x611,can1' in man && 'peers_lo,0x600,can1' in man && 'alive,0x511,can0' in man
}

fn test_the_shell_answers_for_every_cluster() {
	mut m := two_cluster_gateway()
	m.shell = ShellCfg{
		on: true
	}
	sh := nm_shell_fns(m).join('\n')
	assert sh.contains('g_nm_can1.request(now)') && sh.contains('g_nm_can1.release()')
	assert sh.contains("rsp.write('can1 ')") && sh.contains('rsp.write(g_nm_can1.state_str())')
}

fn test_a_routed_exchange_holds_the_instance_up() {
	mut m := two_cluster_gateway()
	m.doip = DoipCfg{
		on:     true
		routes: [DoipRoute{
			node:  'zone'
			bus:   'can1'
			tx_id: 0x7C0
			rx_id: 0x7C8
		}]
	}
	tx := nm_produce_drain(m, -1, map[string]int{}).join('\n')
	hold := tx.index('g_nm_can1.hold(t1, g_droute.active_bus() == 1)') or { -1 }
	produce := tx.index('g_nm_can1.produce(') or { -1 }
	assert hold >= 0 && hold < produce // held before the tick that announces the wake
	pump := doip_route_produce(m).join('\n')
	assert pump.contains('if g_nm_can1.awake() {')
	assert pump.contains('g_droute.pump(t1, mut ch_can1)')
}

fn test_nm_bus_is_parsed_beside_nm() {
	doc := toml.parse_text('[nm]\nnode = 0x11\npeers = [0x500, 0x53F]\n\n[[nm_bus]]\nbus = "can1"\npeers = [0x600, 0x63F]\nmsg_cycle_ms = 1000\n') or {
		panic(err)
	}
	t := parse_nm(doc, '')
	assert t.on && t.alive_id == 0x511
	assert t.buses.len == 1
	b := t.buses[0]
	assert b.bus == 'can1' && b.peers_lo == 0x600 && b.peers_hi == 0x63F
	assert b.alive_id == 0x611 // peers lo + [nm].node
	assert b.cycle_ms == 1000 && b.timeout_ms == 300 && b.request
}

fn test_an_instance_is_refused_what_its_receivers_would_misread() {
	mut m := two_cluster_gateway()
	assert nm_buses_refusal(m) == ''
	m.routes[0].to_id = 0x620 // a forward onto can1 inside its peer range
	assert nm_buses_refusal(m).contains("lands in [[nm_bus]] \"can1\"'s peer range")
	m = two_cluster_gateway()
	m.nm.buses[0].alive_id = 0x511 // [nm]'s, not inside can1's range
	assert nm_buses_refusal(m).contains('alive 0x511 is outside its peers')
	m = two_cluster_gateway()
	m.nm.buses[0].peers_hi = 0x83F
	assert nm_buses_refusal(m).contains('exceed 0x7ff')
	m = two_cluster_gateway()
	m.nm.buses[0].bus = 'can0'
	assert nm_buses_refusal(m).contains('is the telemetry bus')
	// the node's own signal on can1, inside its peer range; outside it, or on can0, it is not
	m = two_cluster_gateway()
	m.sig_names = ['ModeE']
	m.sig_of['ModeE'] = SigInfo{
		name:     'ModeE'
		external: true
		bus:      'can1'
		dbc_id:   0x612
	}
	assert nm_buses_refusal(m).contains('signal "ModeE" (frame 0x612) is in [[nm_bus]] "can1"\'s peer range')
	m.sig_of['ModeE'] = SigInfo{
		...m.sig_of['ModeE']
		dbc_id: 0x112
	}
	assert nm_buses_refusal(m) == ''
}

// [nm] demand: each instance is requested while its bit of the signal is set, in place of the boot
// request
fn test_a_demand_requests_each_instance_by_its_bit() {
	mut m := two_cluster_gateway()
	m.nm.demand = 'PowerMode'
	m.sig_of['PowerMode'] = SigInfo{
		name:     'PowerMode'
		dbc_init: [u8(3), 0, 0, 0] // its start value: both instances
	}
	m.doip = DoipCfg{
		on:     true
		routes: [DoipRoute{
			node:  'zone'
			bus:   'can1'
			tx_id: 0x7C0
			rx_id: 0x7C8
		}]
	}
	tx := nm_produce_drain(m, 3, map[string]int{}).join('\n')
	assert tx.contains('if C.ioc_get_ever(3, &nd_a, &nd_b) == 0 {') && tx.contains('nd_a = u32(3)')
	assert !tx.contains('.keep(')
	for v, bit in {
		'g_nm':      1
		'g_nm_can1': 2
	} {
		d := tx.index('${v}.demand(t1, nd_a & ${bit} != 0)') or { -1 }
		p := tx.index('${v}.produce(') or { -1 }
		assert d >= 0 && d < p, v
	}
	assert tx.contains('g_nm_can1.hold(t1, g_droute.active_bus() == 1)')
	init := nm_module_init(m).join('\n')
	assert !init.contains('.request(')
	assert init.contains('g_nm.demand(C.board_now_us(), true)') && init.contains('g_nm_can1.demand(C.board_now_us(), true)')
	assert nm_demand_refusal(m, true, {
		'PowerMode': true
	}) == ''
	assert nm_demand_refusal(m, true, {
		'Other': true
	}).contains('[nm] demand "PowerMode" is neither a CAN signal an FB on the comm thread\'s core sends nor a node-internal signal')
	assert nm_demand_refusal(m, false, {
		'PowerMode': true
	}).contains('needs the comm thread')
}

// a node-internal demand signal's `keep` field: each instance kept by its bit, after its demand
fn test_a_demand_with_a_keep_field_keeps_each_instance_by_its_bit() {
	mut m := two_cluster_gateway()
	m.nm.demand = 'NmDemand'
	si := SigInfo{
		name:      'NmDemand'
		local:     true
		val_field: 'request'
		val_type:  'u32'
		fields:    [SigField{'request', 'u32'}, SigField{'keep', 'u32'}]
	}
	m.sig_of['NmDemand'] = si
	tx := nm_produce_drain(m, 5, map[string]int{}).join('\n')
	assert tx.contains('nd_a = u32(0)')
	for v, bit in {
		'g_nm':      1
		'g_nm_can1': 2
	} {
		d := tx.index('${v}.demand(t1, nd_a & ${bit} != 0)') or { -1 }
		k := tx.index('${v}.keep(t1, nd_b & ${bit} != 0)') or { -1 }
		p := tx.index('${v}.produce(') or { -1 }
		assert d >= 0 && d < k && k < p, v
	}
	assert !nm_module_init(m).join('\n').contains('.demand(')
	assert nm_demand_word(si, 'NmDemand', 'request') == 'u32(outp.nm_demand.request)'
	assert nm_demand_word(si, 'NmDemand', nm_keep_field(si)) == 'u32(outp.nm_demand.keep)'
	// a signal with no `keep` field, and a flag for a value: the second word is 0
	one := SigInfo{
		...si
		val_field: 'need'
		val_type:  'bool'
		fields:    [SigField{'need', 'bool'}]
	}
	// `keep` as the first field would be read as the requests: refused
	m.sig_of['NmDemand'] = SigInfo{
		...si
		val_field: 'keep'
	}
	assert nm_demand_refusal(m, true, {
		'NmDemand': true
	}).contains('its first field is named `keep`')
	assert nm_keep_field(one) == ''
	assert nm_demand_word(one, 'NmDemand', 'need') == 'if outp.nm_demand.need { u32(1) } else { u32(0) }'
	assert nm_demand_word(one, 'NmDemand', '') == 'u32(0)'
}

// [nm] requesters: the comm thread publishes [nm]'s requesting nodes after its frames, and an FB
// reads the signal's two fields from the cell's two words
fn test_requesters_are_published_and_read() {
	mut m := two_cluster_gateway()
	m.nm.requesters = 'NmHeard'
	si := SigInfo{
		name:   'NmHeard'
		local:  true
		fields: [SigField{'lo', 'u32'}, SigField{'hi', 'u32'}]
	}
	m.sig_of['NmHeard'] = si
	tx := nm_produce_drain(m, -1, {
		'NmHeard': 7
	}).join('\n')
	p := tx.index('g_nm.produce(') or { -1 }
	r := tx.index('nm_req := g_nm.requesters(t1)') or { -1 }
	assert p >= 0 && p < r, tx
	assert tx.contains('C.ioc_pub(7, u32(nm_req), u32(nm_req >> 32))')
	assert !nm_produce_drain(m, -1, map[string]int{}).join('\n').contains('requesters')
	pb := comm_pubs(m)[0]
	rd := comm_pub_read(si, pb, 7).join('\n')
	assert rd.contains('C.ioc_get(7, &nm_heard_a, &nm_heard_b)')
	assert rd.contains('inp.nm_heard.lo = nm_heard_a') && rd.contains('inp.nm_heard.hi = nm_heard_b')
	// read by an FB of this core, written by none: accepted
	reader := FbRW{
		name:  'Master'
		part:  'app'
		reads: ['NmHeard']
	}
	part := PartMap{}
	assert comm_pub_refusal(m, pb, [reader], part) == none
	assert comm_pub_refusal(m, pb, [], part) or { '' }.contains('is read by no FB')
	assert comm_pub_refusal(m, pb, [reader, FbRW{
		name:   'Other'
		writes: ['NmHeard']
	}], part) or { '' }.contains('is written by FB "Other"')
	mut sat := PartMap{}
	sat.external['app'] = true
	assert comm_pub_refusal(m, pb, [reader], sat) or { '' }.contains('on another core')
	assert comm_pub_refusal(m, pb, [reader, FbRW{
		name:   'Aux'
		part:   'app'
		reads:  ['NmHeard']
		thread: 'aux'
	}], part) or { '' }.contains('one reader context')
	off := parse_nm(toml.parse_text('[nm]\nenabled = false\nrequesters = "NmHeard"\n') or {
		panic(err)
	}, '')
	assert !off.on && off.requesters == 'NmHeard' // read, so its refusal below is reached
	m.nm.on = false
	assert comm_pub_refusal(m, pb, [reader], part) or { '' }.contains('needs NM on')
	m.nm.on = true
	m.sig_of['NmHeard'] = SigInfo{
		...si
		fields: [SigField{'lo', 'u32'}]
	}
	assert comm_pub_refusal(m, pb, [reader], part) or { '' }.contains('two u32 fields')
	m.nm.requesters = 'Nothing'
	assert comm_pub_refusal(m, comm_pubs(m)[0], [reader], part) or { '' }.contains('is not a signal of this node')
}

// a [[nm_bus]]'s requesters: published after that instance's frames, from that instance, to
// their own cell; one signal for two instances is refused
fn test_a_bus_instance_publishes_its_own_requesters() {
	b := parse_nm(toml.parse_text('[nm]\nnode = 0x11\nrequesters = "NmHeard"\n\n[[nm_bus]]\nbus = "can1"\nrequesters = "NmHeardE"\n') or {
		panic(err)
	}, '')
	assert b.buses[0].requesters == 'NmHeardE'
	mut m := two_cluster_gateway()
	m.nm.requesters = 'NmHeard'
	m.nm.buses[0].requesters = 'NmHeardE'
	tx := nm_produce_drain(m, -1, {
		'NmHeard':  7
		'NmHeardE': 8
	}).join('\n')
	p := tx.index('g_nm_can1.produce(') or { -1 }
	r := tx.index('nm_can1_req := g_nm_can1.requesters(t1)') or { -1 }
	assert p >= 0 && p < r, tx
	assert tx.contains('C.ioc_pub(8, u32(nm_can1_req), u32(nm_can1_req >> 32))')
	assert tx.contains('C.ioc_pub(7, u32(nm_req), u32(nm_req >> 32))')
	pubs := comm_pubs(m)
	assert pubs.len == 2 && pubs[1].name == 'NmHeardE' && pubs[1].section == 'nm_bus "can1"'
	for n in ['NmHeard', 'NmHeardE'] {
		m.sig_of[n] = SigInfo{
			name:   n
			local:  true
			fields: [SigField{'lo', 'u32'}, SigField{'hi', 'u32'}]
		}
	}
	reader := FbRW{
		name:  'Master'
		part:  'app'
		reads: ['NmHeard', 'NmHeardE']
	}
	assert comm_pub_refusal(m, pubs[1], [reader], PartMap{}) == none
	m.nm.buses[0].requesters = 'NmHeard'
	assert comm_pub_refusal(m, comm_pubs(m)[1], [reader], PartMap{}) or { '' }.contains('is also [nm] requesters')
}

// each instance publishes its wakes and their waker after its frames, into a signal of its own
fn test_each_instance_publishes_its_wakes() {
	b := parse_nm(toml.parse_text('[nm]\nnode = 0x11\nwakes = "NmWoke"\n\n[[nm_bus]]\nbus = "can1"\nwakes = "NmWokeE"\n') or {
		panic(err)
	}, '')
	assert b.wakes == 'NmWoke' && b.buses[0].wakes == 'NmWokeE'
	mut m := two_cluster_gateway()
	m.nm.wakes = 'NmWoke'
	m.nm.buses[0].wakes = 'NmWokeE'
	tx := nm_produce_drain(m, -1, {
		'NmWoke':  3
		'NmWokeE': 4
	}).join('\n')
	p := tx.index('g_nm_can1.produce(') or { -1 }
	w := tx.index('nm_can1_wk, nm_can1_wk_by := g_nm_can1.wakes()') or { -1 }
	assert p >= 0 && p < w, tx
	assert tx.contains('C.ioc_pub(3, nm_wk, nm_wk_by)')
	assert tx.contains('C.ioc_pub(4, nm_can1_wk, nm_can1_wk_by)')
	pubs := comm_pubs(m)
	assert pubs.len == 2 && pubs.all(it.key == 'wakes') && pubs[1].section == 'nm_bus "can1"'
	m.nm.requesters = 'NmWoke'
	assert comm_pub_refusal(m, comm_pubs(m)[0], [], PartMap{}) or { '' }.contains('is also [nm] wakes')
}

fn test_a_demand_has_one_owner_writer_thread() {
	p := PartMap{
		external: {
			'sat': true
		}
	}
	one := [FbRW{
		name:   'A'
		thread: 't1'
		writes: ['D']
	}, FbRW{
		name:   'B'
		thread: 't1'
		writes: ['D']
	}]
	assert one_owner_thread_writes(one, p, 'D')
	assert !one_owner_thread_writes(one, p, 'E')
	mut two := one.clone()
	two << FbRW{
		name:   'C'
		thread: 't2'
		writes: ['D']
	}
	assert !one_owner_thread_writes(two, p, 'D')
	mut sat := one.clone()
	sat << FbRW{
		name:   'S'
		part:   'sat'
		thread: 'ts'
		writes: ['D']
	}
	assert !one_owner_thread_writes(sat, p, 'D')
}

// a node with a demand gets each instance's NM part of the sleep bound, in the demand's bit order
fn test_the_demand_gets_each_instance_s_nm_sleep() {
	mut m := two_cluster_gateway()
	assert nm_sig_consts(m) == [], 'no demand, no const'
	m.nm.demand = 'NmDemand'
	m.nm.timeout_ms = 3000
	m.nm.buses[0].timeout_ms = 2000
	m.nm.buses[0].wait_ms = 50
	assert nm_sig_consts(m).last() == 'pub const nm_sleep_ms = [u32(3350), 2250]!'
}

// [display] nm: each instance's requesters and its state with the frames its channel received since
// the pass it fell asleep go to the screen's two cells after the instance's own NM work, reusing a
// requesters word already read; the count it fell asleep at is kept across passes
fn test_the_screen_gets_each_instance_after_its_nm_work() {
	mut m := two_cluster_gateway()
	m.display = DisplayCfg{
		on: true
		ui: 'screen.c'
		nm: true
	}
	assert display_nm_buses(m) == ['can0', 'can1']
	m.nm.buses[0].requesters = 'NmHeardE'
	cells := {
		'NmHeardE':                    3
		display_nm_key(0, 'req'):   20
		display_nm_key(0, 'state'): 21
		display_nm_key(1, 'req'):   22
		display_nm_key(1, 'state'): 23
	}
	tx := nm_produce_drain(m, -1, cells).join('\n')
	// [nm]: no requesters signal, so the screen reads its own word
	assert tx.contains('dn0_req := g_nm.requesters(t1)'), tx
	assert tx.contains('C.ioc_pub(20, u32(dn0_req), u32(dn0_req >> 32))'), tx
	assert tx.contains('dn0_n, dn0_id := ch.rx_seen()'), tx
	assert tx.contains('dn0_asleep := g_nm.state() == .bus_sleep'), tx
	assert tx.contains('if dn0_asleep && !dn0_slept {\n\t\t\tdn0_base = dn0_n\n\t\t}\n\t\tdn0_slept = dn0_asleep'), tx
	assert tx.contains('C.ioc_pub(21, u32(g_nm.state()) | (if dn0_asleep { (dn0_n - dn0_base) << 8 } else { u32(0) }), dn0_id)'), tx
	p0 := tx.index('g_nm.produce(') or { -1 }
	assert p0 >= 0 && p0 < (tx.index('C.ioc_pub(21,') or { -1 }), tx
	// [[nm_bus]] can1: its requesters already read for NmHeardE, read once
	assert tx.count('g_nm_can1.requesters(t1)') == 1, tx
	assert tx.contains('C.ioc_pub(22, u32(nm_can1_req), u32(nm_can1_req >> 32))'), tx
	assert tx.contains('dn1_n, dn1_id := ch_can1.rx_seen()'), tx
	assert tx.contains('dn1_asleep := g_nm_can1.state() == .bus_sleep'), tx
	assert tx.contains('C.ioc_pub(23, u32(g_nm_can1.state()) | (if dn1_asleep { (dn1_n - dn1_base) << 8 } else { u32(0) }), dn1_id)'), tx
	init := nm_module_init(m).join('\n')
	for v in ['dn0_base := u32(0)', 'dn0_slept := false', 'dn1_base := u32(0)', 'dn1_slept := false'] {
		assert init.contains('mut ${v}'), init
	}
	p1 := tx.index('g_nm_can1.produce(') or { -1 }
	assert p1 >= 0 && p1 < (tx.index('C.ioc_pub(23,') or { -1 }), tx
	m.display = DisplayCfg{
		on: true
		ui: 'screen.c'
	}
	assert !nm_produce_drain(m, -1, cells).join('\n').contains('[display]')
	assert !nm_module_init(m).join('\n').contains('dn0_')
	assert display_nm_buses(m) == []
}
