// loom2v's NM codegen — thin wiring for comm/nm_can's NmModule (docs/com-modules.md): parse
// the [nm] endpoint bindings, emit the router range arm + produce drain into the comm thread,
// and advertise the frames in the manifest. The third module through the endpoint-binding
// pattern (after trace and shell) and the first with a RANGE rx endpoint — the cluster's NM
// traffic is an id range, not one frame. The protocol lives entirely in comm/nm + comm/nm_can.
module main

import toml
import comm.nm_can

const nm_config_keys = ['enabled', 'bus', 'node', 'pn', 'request', 'demand', 'requesters', 'wakes', 'msg_cycle_ms',
	'timeout_ms', 'repeat_ms', 'wait_sleep_ms']

const nm_bus_keys = ['bus', 'pn', 'request', 'requesters', 'wakes', 'msg_cycle_ms', 'timeout_ms', 'repeat_ms',
	'wait_sleep_ms', 'alive', 'peers']

struct NmCfg {
mut:
	on       bool
	bus      string
	node     u8
	pn       u64
	request  bool = true // request the bus at boot (this ECU's COM needs it up)
	// a signal an FB of this node sends: every NM instance is requested while it is not 0
	// (or before its first publish), in place of the boot request
	demand   string
	// a node-internal signal the comm thread writes and FBs read: the nodes requesting [nm]'s
	// network, this node included while it requests it, a bit per node id (nm_can requesters), ids
	// 0..31 in its first field and 32..63 in its second
	requesters string
	// a node-internal signal the comm thread writes and FBs read: [nm]'s network's wakes since
	// start in its first field, the latest one's active waker in its second (comm/nm)
	wakes    string
	alive_id u32
	peers_lo u32 = 0x500
	peers_hi u32 = 0x53F
	// timings, ms in config (docs/nm.md) — µs on the wire types
	cycle_ms   u32 = 100
	timeout_ms u32 = 300
	repeat_ms  u32 = 200
	wait_ms    u32 = 150
	// a gateway's instances on its other NM clusters ([[nm_bus]])
	buses []NmBusCfg
}

// NmBusCfg is a gateway's NM instance on another of its CAN buses ([[nm_bus]]): [nm]'s node id in
// that bus's cluster, its frames read in that bus's drain and sent on that bus's channel.
struct NmBusCfg {
mut:
	bus        string
	pn         u64
	request    bool = true
	// a node-internal signal the comm thread writes and FBs read: the nodes requesting this
	// instance's network, as [nm] requesters
	requesters string
	wakes      string // as [nm] wakes, for this instance's network
	alive_id   u32
	peers_lo   u32 = 0x500
	peers_hi   u32 = 0x53F
	cycle_ms   u32 = 100
	timeout_ms u32 = 300
	repeat_ms  u32 = 200
	wait_ms    u32 = 150
}

fn parse_nm(doc toml.Doc, dbc string) NmCfg {
	mut t := parse_nm_primary(doc, dbc)
	t.buses = parse_nm_buses(doc, t)
	return t
}

// parse_nm_buses reads [[nm_bus]]: an instance per further cluster, [nm] required and on.
fn parse_nm_buses(doc toml.Doc, prim NmCfg) []NmBusCfg {
	arr := (doc.value_opt('nm_bus') or { return []NmBusCfg{} }).array()
	if arr.len > 0 && !prim.on {
		panic('loom2v: [[nm_bus]] needs [nm] — an instance on another bus takes [nm].node')
	}
	mut out := []NmBusCfg{}
	for v in arr {
		sm := v.as_map()
		for k, _ in sm {
			if k !in nm_bus_keys {
				panic('loom2v: [[nm_bus]] unknown key "${k}" — keys: ${nm_bus_keys}')
			}
		}
		mut b := NmBusCfg{
			bus:        (sm['bus'] or { panic('loom2v: [[nm_bus]] needs bus = <a [bus.*] name>') }).string()
			pn:         u64((sm['pn'] or { toml.Any(0) }).int())
			request:    (sm['request'] or { toml.Any(true) }).bool()
			requesters: (sm['requesters'] or { toml.Any('') }).string()
			wakes:      (sm['wakes'] or { toml.Any('') }).string()
			cycle_ms:   u32((sm['msg_cycle_ms'] or { toml.Any(100) }).int())
			timeout_ms: u32((sm['timeout_ms'] or { toml.Any(300) }).int())
			repeat_ms:  u32((sm['repeat_ms'] or { toml.Any(200) }).int())
			wait_ms:    u32((sm['wait_sleep_ms'] or { toml.Any(150) }).int())
		}
		if pv := sm['peers'] {
			pa := pv.array()
			if pa.len != 2 {
				panic('loom2v: [[nm_bus]] "${b.bus}": peers must be an inclusive range [lo, hi]')
			}
			b.peers_lo = u32(pa[0].int())
			b.peers_hi = u32(pa[1].int())
			if b.peers_hi < b.peers_lo {
				panic('loom2v: [[nm_bus]] "${b.bus}": peers range is inverted (hi < lo)')
			}
		}
		// an id: a DBC name would be looked up in the DBC loom2v reads, the primary bus's
		b.alive_id = b.peers_lo + u32(prim.node)
		if av := sm['alive'] {
			if av is string {
				panic('loom2v: [[nm_bus]] "${b.bus}": alive is an id — "${av}" would be looked up in the primary bus\'s DBC, not that bus\'s')
			}
			b.alive_id = u32(av.int())
		}
		if out.any(it.bus == b.bus) {
			panic('loom2v: [[nm_bus]] bus "${b.bus}" is listed more than once')
		}
		out << b
	}
	return out
}

// validate_nm_buses: each [[nm_bus]] is on a bus the comm thread drives besides its own — a route
// or DoIP-route bus of this gateway — and never on [nm]'s; its ids are 11-bit, its alive id is in
// its range, and no forward onto that bus, and no signal of the node's on it, lands in the range,
// where every receiver reads NM
fn validate_nm_buses(m Model) {
	why := nm_buses_refusal(m)
	if why != '' {
		panic('loom2v: ${why}')
	}
}

// nm_buses_refusal: the first [[nm_bus]] validate_nm_buses refuses, '' for none
fn nm_buses_refusal(m Model) string {
	extra := gateway_extra_buses(m)
	for b in m.nm.buses {
		if b.bus == m.telem.bus {
			return '[[nm_bus]] bus "${b.bus}" is the telemetry bus, where [nm] runs'
		}
		if b.bus !in extra {
			return '[[nm_bus]] bus "${b.bus}" is not a bus this gateway routes on — the comm thread opens a channel only for its route buses (${extra})'
		}
		if b.peers_hi > 0x7FF {
			return '[[nm_bus]] "${b.bus}": peers [0x${b.peers_lo.hex()}, 0x${b.peers_hi.hex()}] exceed 0x7ff — NM frames are 11-bit'
		}
		if b.alive_id < b.peers_lo || b.alive_id > b.peers_hi {
			return '[[nm_bus]] "${b.bus}": alive 0x${b.alive_id.hex()} is outside its peers [0x${b.peers_lo.hex()}, 0x${b.peers_hi.hex()}]'
		}
		for r in m.routes {
			if r.to_bus == b.bus && !r.to_ext && u32(r.to_id) >= b.peers_lo
				&& u32(r.to_id) <= b.peers_hi {
				return 'route ${r.from_bus} 0x${r.from_id.hex()} -> ${r.to_bus} 0x${r.to_id.hex()} lands in [[nm_bus]] "${b.bus}"\'s peer range [0x${b.peers_lo.hex()}, 0x${b.peers_hi.hex()}] — every NM receiver there would read it as an alive frame'
			}
		}
		// the node's own signals on that bus: one sent there is read as an alive frame, one received
		// there is taken by the instance first
		for sn in m.sig_names {
			si := m.sig_of[sn] or { continue }
			if si.external && si.bus == b.bus && !si.dbc_ext && u32(si.dbc_id) >= b.peers_lo
				&& u32(si.dbc_id) <= b.peers_hi {
				return 'signal "${sn}" (frame 0x${si.dbc_id.hex()}) is in [[nm_bus]] "${b.bus}"\'s peer range [0x${b.peers_lo.hex()}, 0x${b.peers_hi.hex()}] — every NM node there reads that id as an alive frame'
			}
		}
	}
	return ''
}

// nm_var: the instance's global
fn nm_var(b NmBusCfg) string {
	return 'g_nm_${snake(b.bus)}'
}

// nm_bus_on: the instance on `bus`, none for a bus without one ([nm]'s own bus included)
fn nm_bus_on(m Model, bus string) ?NmBusCfg {
	if !m.nm.on {
		return none
	}
	for b in m.nm.buses {
		if b.bus == bus {
			return b
		}
	}
	return none
}

// nm_route_gate: the guard of a frame this node sends onto `bus` (a route, a routed exchange):
// the committed state of the NM instance on that bus, none where the bus has none
fn nm_route_gate(m Model, bus string) string {
	if m.nm.on && bus == m.telem.bus {
		return 'g_nm.awake() && '
	}
	if b := nm_bus_on(m, bus) {
		return '${nm_var(b)}.awake() && '
	}
	return ''
}

fn parse_nm_primary(doc toml.Doc, dbc string) NmCfg {
	mut t := NmCfg{}
	ncfg := doc.value_opt('nm') or { return t }
	full := ncfg.as_map()
	// [nm] carries both worlds: scalar keys are the module bindings (this parser); a
	// TABLE-valued key is a legacy cfg2v per-network block ([nm.can0] -> gen.nm_can0_*
	// constants), consumed by cfg2v and skipped here. Legacy-only = no module.
	mut sm := map[string]toml.Any{}
	for k, v in full {
		if v !is map[string]toml.Any {
			sm[k] = v
		}
	}
	if sm.len == 0 {
		return t
	}
	t.on = (sm['enabled'] or { toml.Any(true) }).bool()
	t.requesters = (sm['requesters'] or { toml.Any('') }).string()
	t.wakes = (sm['wakes'] or { toml.Any('') }).string()
	if !t.on {
		return t
	}
	mut endpoint_names := []string{}
	for e in nm_can.endpoints {
		endpoint_names << e.name
	}
	for k, _ in sm {
		if k !in nm_config_keys && k !in endpoint_names {
			panic('loom2v: [nm] unknown key "${k}" — endpoints: ${endpoint_names}, ' +
				'config: ${nm_config_keys}')
		}
	}
	t.bus = (sm['bus'] or { toml.Any('') }).string()
	node := (sm['node'] or { panic('loom2v: [nm] needs node = <this ECU source node id, 0..255>') }).int()
	nk := schema_key('nm', 'node')
	if !nk.in_range(node) {
		panic('loom2v: [nm] node must be ${nk.min}..${nk.max}, got ${node}')
	}
	t.node = u8(node)
	t.pn = u64((sm['pn'] or { toml.Any(0) }).int())
	t.request = (sm['request'] or { toml.Any(true) }).bool()
	t.demand = (sm['demand'] or { toml.Any('') }).string()
	t.cycle_ms = u32((sm['msg_cycle_ms'] or { toml.Any(100) }).int())
	t.timeout_ms = u32((sm['timeout_ms'] or { toml.Any(300) }).int())
	t.repeat_ms = u32((sm['repeat_ms'] or { toml.Any(200) }).int())
	t.wait_ms = u32((sm['wait_sleep_ms'] or { toml.Any(150) }).int())
	for e in nm_can.endpoints {
		match e.name {
			'peers' {
				// a RANGE endpoint binds an inclusive [lo, hi] TOML array, not one id
				if v := sm['peers'] {
					arr := v.array()
					if arr.len != 2 {
						panic('loom2v: [nm] peers must be an inclusive range [lo, hi]')
					}
					t.peers_lo = u32(arr[0].int())
					t.peers_hi = u32(arr[1].int())
					if t.peers_hi < t.peers_lo {
						panic('loom2v: [nm] peers range is inverted (hi < lo)')
					}
				}
			}
			'alive' {
				// conventionally base + node; an explicit binding overrides
				t.alive_id = trace_binding(sm, e.name, e.dlc, t.peers_lo + u32(t.node), dbc)
			}
			else {
				panic('loom2v: comm.nm_can endpoint "${e.name}" has no NmCfg field — teach parse_nm about it')
			}
		}
	}
	return t
}

fn nm_module_globals(m Model) []string {
	if !m.nm.on {
		return []string{}
	}
	mut g := ['\tg_nm nm_can.NmModule']
	for b in m.nm.buses {
		g << '\t${nm_var(b)} nm_can.NmModule // [[nm_bus]] ${b.bus}'
	}
	if m.nm.demand in m.comm_ups {
		g << comm_up_state(m, m.nm.demand, '[nm] demand')
	}
	return g
}

fn nm_module_init(m Model) []string {
	if !m.nm.on {
		return []string{}
	}
	mut g := []string{}
	g << '\tg_nm.init(u8(0x${m.nm.node.hex()}), u32(0x${m.nm.alive_id.hex()}), u64(${m.nm.pn}), nm.Timings{'
	g << '\t\tmsg_cycle_us:  ${u64(m.nm.cycle_ms) * 1000}'
	g << '\t\ttimeout_us:    ${u64(m.nm.timeout_ms) * 1000}'
	g << '\t\trepeat_us:     ${u64(m.nm.repeat_ms) * 1000}'
	g << '\t\twait_sleep_us: ${u64(m.nm.wait_ms) * 1000}'
	g << '\t})'
	start := nm_demand_at_start(m)
	if start & 1 != 0 {
		g << '\tg_nm.demand(C.board_now_us(), true) // [nm] demand: ${m.nm.demand} starts with its bit set'
	} else if m.nm.demand == '' && m.nm.request {
		g << "\tg_nm.request(C.board_now_us()) // this ECU's COM needs the bus from boot ([nm] request)"
	}
	for i, b in m.nm.buses {
		v := nm_var(b)
		g << '\t${v}.init(u8(0x${m.nm.node.hex()}), u32(0x${b.alive_id.hex()}), u64(${b.pn}), nm.Timings{ // [[nm_bus]] ${b.bus}'
		g << '\t\tmsg_cycle_us:  ${u64(b.cycle_ms) * 1000}'
		g << '\t\ttimeout_us:    ${u64(b.timeout_ms) * 1000}'
		g << '\t\trepeat_us:     ${u64(b.repeat_ms) * 1000}'
		g << '\t\twait_sleep_us: ${u64(b.wait_ms) * 1000}'
		g << '\t})'
		if start & nm_demand_bit(i + 1) != 0 {
			g << '\t${v}.demand(C.board_now_us(), true)'
		} else if m.nm.demand == '' && b.request {
			g << '\t${v}.request(C.board_now_us())'
		}
	}
	g << '\tmut nm_txf := can.Frame{}'
	g << display_nm_decls(m)
	return g
}

// nm_rx_arms: the router arm — the first RANGE arm (the cluster's NM ids). Emitted after the
// single-id modules so an overlapping single-id binding still wins its frame.
fn nm_rx_arms(m Model) []string {
	if !m.nm.on {
		return []string{}
	}
	return [
		'\t\t\tif rx.id >= u32(0x${m.nm.peers_lo.hex()}) && rx.id <= u32(0x${m.nm.peers_hi.hex()}) && !rx.ext { // nm.peers -> cluster NM',
		'\t\t\t\tg_nm.on_peers(C.board_now_us(), *rx)',
		'\t\t\t}',
	]
}

// nm_bus_rx_arm: in the drain of route bus `bus`, the cluster arm of the instance there
fn nm_bus_rx_arm(m Model, bus string) []string {
	b := nm_bus_on(m, bus) or { return []string{} }
	return [
		'\t\t\tif rx.id >= u32(0x${b.peers_lo.hex()}) && rx.id <= u32(0x${b.peers_hi.hex()}) && !rx.ext { // [[nm_bus]] ${bus} cluster NM',
		'\t\t\t\t${nm_var(b)}.on_peers(C.board_now_us(), *rx)',
		'\t\t\t}',
	]
}

// nm_gate: the producer-side guard expression for REQ-COM-007 (empty without [nm]).
// NM's own drain never uses it — the state machine owns its wire behaviour.
fn nm_gate(m Model) string {
	if m.nm.on {
		return 'nm_up && '
	}
	return ''
}

// nm_produce_drain: each instance's demand and holds, then its frames out, and its requesters and
// wakes to their signals' cells in `cells` (none without one). `demand_cell` is the IOC cell of [nm]
// demand's signal, unless an FB on the satellite writes it (comm_ups): its value requests an instance by that instance's bit (bit 0
// [nm]'s, bit n the n-th [[nm_bus]]'s), and its `keep` field, when it has one, keeps one that is up.
fn nm_produce_drain(m Model, demand_cell int, cells map[string]int) []string {
	if !m.nm.on {
		return []string{}
	}
	mut g := []string{}
	keep := nm_keep_field(m.sig_of[m.nm.demand] or { SigInfo{} }) != ''
	if m.nm.demand in m.comm_ups {
		r := comm_up_var(m.nm.demand)
		si := m.sig_of[m.nm.demand] or { SigInfo{} }
		g << xup_state_lines(m, m.nm.demand, r, '\t\t')
		g << '\t\tmut nd_a := u32(${nm_demand_at_start(m)}) // [nm] demand: ${m.nm.demand}, its start value until published'
		if keep {
			g << '\t\tmut nd_b := u32(0)'
		}
		g << '\t\tif ${r}[0] != 0 {'
		g << '\t\t\tnd_a = ${lanes_to_cell(si, si.val_field, r, 1)}'
		if keep {
			g << '\t\t\tnd_b = ${lanes_to_cell(si, 'keep', r, 1)}'
		}
		g << '\t\t}'
	} else if m.nm.demand != '' {
		g << '\t\tmut nd_a := u32(0)'
		g << '\t\tmut nd_b := u32(0)'
		g << '\t\tif C.ioc_get_ever(${demand_cell}, &nd_a, &nd_b) == 0 { // [nm] demand: ${m.nm.demand}, its start value until published'
		g << '\t\t\tnd_a = u32(${nm_demand_at_start(m)})'
		g << '\t\t\tnd_b = 0'
		g << '\t\t}'
	}
	if m.nm.demand != '' {
		g << '\t\tg_nm.demand(t1, nd_a & 1 != 0)'
		if keep {
			g << '\t\tg_nm.keep(t1, nd_b & 1 != 0)'
		}
	}
	// every pass, room or not: NM's timers are in produce (REQ-NM-014)
	g << '\t\tfor g_nm.produce(t1, ch.tx_ready(), mut nm_txf) {'
	g << '\t\t\tch.send(nm_txf)'
	g << '\t\t}'
	g << nm_requesters_pub('g_nm', m.nm.requesters, cells, '[nm]')
	g << nm_wakes_pub('g_nm', m.nm.wakes, cells, '[nm]')
	g << display_nm_pub(m, 0, 'g_nm', 'ch', nm_requesters_var('g_nm', m.nm.requesters, cells), cells)
	for i, b in m.nm.buses {
		v := nm_var(b)
		ch := gw_var(b.bus, m.telem.bus)
		if m.nm.demand != '' {
			g << '\t\t${v}.demand(t1, nd_a & ${nm_demand_bit(i + 1)} != 0)'
		}
		if keep {
			g << '\t\t${v}.keep(t1, nd_b & ${nm_demand_bit(i + 1)} != 0)'
		}
		if routes_on(m) && m.doip.routes.any(it.bus == b.bus) {
			// a routed exchange on this bus holds its network up, as a diagnostic one holds [nm]'s
			g << '\t\t${v}.hold(t1, g_droute.active_bus() == ${route_bus_index(b.bus)}) // routed exchange in flight'
		}
		g << '\t\tfor ${v}.produce(t1, ${ch}.tx_ready(), mut nm_txf) { // [[nm_bus]] ${b.bus}'
		g << '\t\t\t${ch}.send(nm_txf)'
		g << '\t\t}'
		g << nm_requesters_pub(v, b.requesters, cells, '[[nm_bus]] ${b.bus}')
		g << nm_wakes_pub(v, b.wakes, cells, '[[nm_bus]] ${b.bus}')
		g << display_nm_pub(m, i + 1, v, ch, nm_requesters_var(v, b.requesters, cells), cells)
	}
	return g
}

// nm_requesters_var: the variable nm_requesters_pub declares for instance `v`, '' when it declares none
fn nm_requesters_var(v string, name string, cells map[string]int) string {
	if name == '' || name !in cells {
		return ''
	}
	return '${v.all_after('g_')}_req'
}

// nm_requesters_pub: instance `v`'s requesting nodes into `name`'s cell, nothing without one.
fn nm_requesters_pub(v string, name string, cells map[string]int, what string) []string {
	r := nm_requesters_var(v, name, cells)
	if r == '' {
		return []string{}
	}
	return ['\t\t${r} := ${v}.requesters(t1)',
		'\t\tC.ioc_pub(${cells[name]}, u32(${r}), u32(${r} >> 32)) // ${what} requesters: ${name}']
}

// nm_demand_bit: the bit of [nm] demand's value that requests NM instance `i` (0 [nm]'s, n the
// n-th [[nm_bus]]'s).
fn nm_demand_bit(i int) u32 {
	return u32(1) << u32(i)
}

// nm_sig_consts: for a node with [nm] demand, `sig.nm_sleep_ms`, per NM instance in the demand's bit
// order, repeat_ms + timeout_ms + wait_sleep_ms as the instance runs: the NM part of the sleep
// bound an FB that asks for the networks judges them by (SYS-REQ-PWR-016). A fixed array, so the
// const is a static initializer and never needs _vinit.
fn nm_sig_consts(m Model) []string {
	if !m.nm.on || m.nm.demand == '' {
		return []string{}
	}
	mut v := ['u32(${m.nm.repeat_ms + m.nm.timeout_ms + m.nm.wait_ms})']
	for b in m.nm.buses {
		v << '${b.repeat_ms + b.timeout_ms + b.wait_ms}'
	}
	return ['', '// per NM instance, in [nm] demand\'s bit order: repeat_ms + timeout_ms + wait_sleep_ms (docs/nm.md)',
		'pub const nm_sleep_ms = [${v.join(', ')}]!']
}

// nm_keep_field: the demand signal's `keep` field ('' when it has none) — a node-internal
// signal's second word, a bit per instance as its value: an instance that is up as its bit rises
// is kept up while it is set, and none is woken.
fn nm_keep_field(si SigInfo) string {
	if !si.external && si.fields.any(it.name == 'keep') {
		return 'keep'
	}
	return ''
}

// nm_demand_word: one word of the demand's cell from the field `field` of the FB's output `wn`
// (0 for no field).
fn nm_demand_word(si SigInfo, wn string, field string) string {
	if field == '' {
		return 'u32(0)'
	}
	v := 'outp.${snake(wn)}.${snake(field)}'
	typ := si.fields.filter(it.name == field)[0] or { SigField{} }.typ
	if typ == 'bool' {
		return 'if ${v} { u32(1) } else { u32(0) }'
	}
	return 'u32(${v})'
}

// nm_demand_at_start: [nm] demand's value before its FB first publishes it — a CAN signal's start
// value is its DBC message's initial bytes 0..3 (the value field the comm thread's producer
// encodes there), a node-internal signal's is 0.
fn nm_demand_at_start(m Model) u32 {
	si := m.sig_of[m.nm.demand] or { return 0 }
	if si.local {
		return 0
	}
	mut v := u32(0)
	for i in 0 .. 4 {
		if i < si.dbc_init.len {
			v |= u32(si.dbc_init[i]) << (8 * i)
		}
	}
	return v
}

// nm_demand_refusal: why [nm] demand cannot be read on this image ('' when it can) — the comm
// thread reads it from the IOC cell an FB on its own core writes: a CAN signal it transmits, or a
// node-internal signal published for the demand alone (`cells`); or from the up channel of one that an FB on a
// generated satellite writes (comm_ups).
fn nm_demand_refusal(m Model, comm_thread bool, cells map[string]bool) string {
	if m.nm.demand == '' {
		return ''
	}
	if !comm_thread {
		return 'loom2v: [nm] demand "${m.nm.demand}" needs the comm thread, which runs NM — this image has none'
	}
	field := (m.sig_of[m.nm.demand] or { SigInfo{} }).val_field
	if field == 'keep' {
		return 'loom2v: [nm] demand "${m.nm.demand}": its first field is named `keep` — the first field is the networks requested, and `keep` names the field after it, the networks kept while they are up'
	}
	if m.nm.demand !in cells && (m.nm.demand !in m.comm_ups || field == '') {
		return 'loom2v: [nm] demand "${m.nm.demand}" is neither a CAN signal an FB of this node sends nor a node-internal signal one thread writes — the demand is read where that FB writes it (not from a hand-written satellite, nor a persisted signal, nor one two threads write, nor one with no value field)'
	}
	return ''
}

// one_owner_thread_writes: the signal is written by FBs on exactly one owner thread and by no
// satellite FB, so an IOC cell of it ([nm] demand's, a [display] read's) has the one producer it allows.
fn one_owner_thread_writes(fbs []FbRW, p PartMap, sig string) bool {
	mut threads := []string{}
	for fb in fbs {
		if sig !in fb.writes {
			continue
		}
		if p.external[fb.part] or { false } {
			return false
		}
		if fb.thread !in threads {
			threads << fb.thread
		}
	}
	return threads.len == 1
}

fn nm_manifest_frames(m Model) []string {
	if !m.nm.on {
		return []string{}
	}
	nbus := if m.nm.bus != '' { m.nm.bus } else { m.telem.bus }
	mut out := [
		'# nm frames: frame,id,bus',
		'alive,0x${m.nm.alive_id.hex()},${nbus}',
		'peers_lo,0x${m.nm.peers_lo.hex()},${nbus}',
		'peers_hi,0x${m.nm.peers_hi.hex()},${nbus}',
	]
	for b in m.nm.buses {
		out << 'alive,0x${b.alive_id.hex()},${b.bus}'
		out << 'peers_lo,0x${b.peers_lo.hex()},${b.bus}'
		out << 'peers_hi,0x${b.peers_hi.hex()},${b.bus}'
	}
	return out
}

// nm_shell_fns / nm_shell_register: the `nm` shell command (state; nm req|rel) — shell and NM
// are both comm-thread modules, so this is the com-modules "same thread = direct call" rule.
fn nm_shell_fns(m Model) []string {
	if !m.nm.on || !m.shell.on {
		return []string{}
	}
	mut out := [
		'',
		'fn shell_nm_cmd(args &u8, args_len int, now u64, mut rsp shell.Rsp) {',
		'\tif args_len >= 3 && unsafe { args[0] } == `r` && unsafe { args[1] } == `e` {',
		'\t\tif unsafe { args[2] } == `q` {',
		'\t\t\tg_nm.request(now)',
	]
	for b in m.nm.buses {
		out << '\t\t\t${nm_var(b)}.request(now)'
	}
	out << '\t\t} else {'
	out << '\t\t\tg_nm.release()'
	for b in m.nm.buses {
		out << '\t\t\t${nm_var(b)}.release()'
	}
	out << '\t\t}'
	out << '\t}'
	out << '\trsp.write(g_nm.state_str())'
	out << '\trsp.nl()'
	// a gateway's other clusters, each on a line of its own naming its bus
	for b in m.nm.buses {
		out << "\trsp.write('${b.bus} ')"
		out << '\trsp.write(${nm_var(b)}.state_str())'
		out << '\trsp.nl()'
	}
	out << '}'
	return out
}

fn nm_shell_register(m Model) []string {
	if !m.nm.on || !m.shell.on {
		return []string{}
	}
	return ["\tg_sh.register('nm', 'NM state; nm req|rel', shell_nm_cmd)"]
}

// nm_wakes_pub: instance `v`'s wakes and their waker into `name`'s cell, nothing without one.
fn nm_wakes_pub(v string, name string, cells map[string]int, what string) []string {
	if name == '' {
		return []string{}
	}
	cell := cells[name] or { return []string{} }
	w := '${v.all_after('g_')}_wk'
	return ['\t\t${w}, ${w}_by := ${v}.wakes()',
		'\t\tC.ioc_pub(${cell}, ${w}, ${w}_by) // ${what} wakes: ${name}']
}
