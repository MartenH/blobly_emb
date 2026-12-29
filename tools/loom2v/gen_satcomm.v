module main

import toml
import tools.ecumodel

// A CAN bus the second core drives (REQ-PLACE-012, docs/multi-image.md "A bus on the second core"). On
// a ThreadX node a bus whose `core` is a generated satellite's belongs to that satellite: its image gets
// a comm thread of its own, from the same templates as the owner's (gen_rx.v, gen_tx.v), which opens the
// controller. The node stays one ECU: the diagnostic server, the network management, the fault memory
// and every counter that proves who sent a frame are the owner's.
//
//   received  each core decodes, checks and times the frames ITS function blocks read. A frame the
//             owner needs crosses whole, in a queue, and goes through the owner's receive path as one of
//             its own bus does: E2E, SecOC and the deadlines are judged there, by the owner's clock.
//   sent      a plain frame whose signals are all written on the satellite is built and sent there. Any
//             other (a signal of the owner's, E2E, SecOC, a live DID) is built by the owner and crosses
//             whole; the satellite only puts it on the wire.
//   gate      0x28 and the network's sleep reach the satellite in one word, published every pass.

// satellite_buses: each CAN bus a generated satellite's core drives, with that satellite's partition; or
// why a bus is on a core that cannot drive it.
fn satellite_buses(bus_core map[string]int, bus_kind map[string]string, p PartMap, t TargetCfg) !map[string]string {
	mut out := map[string]string{}
	if !t.threadx {
		return out
	}
	mut own := []int{}
	for part, core in p.core_of {
		if !(p.external[part] or { false }) {
			own << core
		}
	}
	if own.len == 0 {
		own << 0
	}
	mut names := bus_core.keys()
	names.sort()
	for bus in names {
		core := bus_core[bus]
		if core in own {
			continue
		}
		mut there := p.core_of.keys().filter(p.core_of[it] == core)
		there.sort()
		where := 'bus "${bus}" is on core ${core}'
		if there.len == 0 {
			return error('${where}, which runs no partition of this node — name the core of one')
		}
		images := there.filter((p.image[it] or { '' }) != '')
		if images.len == 0 {
			return error('${where}, whose partition "${there[0]}" is a hand-written satellite ' +
				'(external = true) — the comm thread of a second core is generated for image = ' +
				'partitions only (docs/multi-image.md)')
		}
		if (bus_kind[bus] or { 'can' }) != 'can' {
			return error("${where}, a satellite's: only a CAN bus may be there, the Ethernet thread " +
				"is the owner image's (docs/multi-image.md)")
		}
		// the comm thread opens the controller of the name's digit, and any other name is 0's
		if bus.len != 4 || !bus.starts_with('can') || !bus[3].is_digit() {
			return error('${where}, a satellite\'s: its name says which CAN controller it is, "can0", "can1", ...')
		}
		for other in names {
			if other != bus && (bus_kind[other] or { 'can' }) == 'can'
				&& fdcan_index_of(other) == fdcan_index_of(bus) {
				return error('${where}, and bus "${other}" is the same CAN controller, ${fdcan_index_of(bus)}, which one core drives')
			}
		}
		out[bus] = images[0]
	}
	return out
}

// bus_here: this Model's image drives `bus`.
fn (m Model) bus_here(bus string) bool {
	return (m.part.bus_part[bus] or { '' }) == m.view
}

// part_here: `part` runs in this Model's image.
fn (m Model) part_here(part string) bool {
	return if m.view == '' { !(m.part.external[part] or { false }) } else { part == m.view }
}

// sat_buses: the buses satellite partition `part` drives, by name; its comm thread's first is `ch`.
fn sat_buses(m Model, part string) []string {
	mut out := m.part.bus_part.keys().filter(m.part.bus_part[it] == part)
	out.sort()
	return out
}

// sat_built_frames: the sent frames a satellite builds itself, each with its partition — on a bus it
// drives, every signal written there, and nothing in it that is the owner's to keep: a protection's
// counter and key (one freshness per frame, whichever core restarts), a value the diagnostic server
// reads or controls, the count of saturated values a DID reports, the networks' `demand`.
fn sat_built_frames(sig_names []string, sig_of map[string]SigInfo, p PartMap, frames FrameCfg, dids []DidCfg, demand string) map[string]string {
	mut out := map[string]string{}
	mut not := []string{}
	counted := dids.any(it.tx_saturations)
	for sname in sig_names {
		si := sig_of[sname] or { continue }
		if !si.external || si.rx {
			continue
		}
		part := p.bus_part[si.bus] or { continue }
		if counted || ep_part(p, si.from) != part || frames.e2e_here(si.dbc_msg, si.bus)
			|| frames.secoc_here(si.dbc_msg, si.bus) || dids.any(it.signal == sname) || sname == demand {
			not << si.dbc_msg
			continue
		}
		out[si.dbc_msg] = part
	}
	for msg in not {
		out.delete(msg)
	}
	return out
}

// validate_satellite_buses: what the owner's comm thread does on a bus of its own and nothing carries to
// a satellite's, refused by name; and what the satellite's comm thread needs.
fn validate_satellite_buses(m Model) {
	if m.part.bus_part.len == 0 {
		return
	}
	mut used := [][]string{} // [bus, who]
	used << [m.telem.bus, '[telemetry]']
	if m.trace.on {
		used << [m.trace.bus, '[trace]']
	}
	if m.shell.on {
		used << [m.shell.bus, '[shell]']
	}
	used << m.isotp_conns.map([it.bus, '[isotp]'])
	if m.nm.on {
		used << [m.nm.bus, '[nm]']
		used << m.nm.buses.map([it.bus, '[[nm_bus]]'])
	}
	used << m.doip.routes.map([it.bus, '[[doip.route]]'])
	for r in m.routes {
		used << [r.from_bus, '[[route]]']
		used << [r.to_bus, '[[route]]']
	}
	for u in used {
		if part := m.part.bus_part[u[0]] {
			panic('loom2v: ${u[1]} is on bus "${u[0]}", which partition "${part}"\'s core drives — it is served on a bus of the owner image\'s core (docs/multi-image.md "A bus on the second core")')
		}
	}
	mut parts := m.part.bus_part.values()
	parts.sort()
	if parts[0] != parts.last() {
		panic('loom2v: partitions "${parts[0]}" and "${parts.last()}" each drive a bus — the frames cross behind ONE satellite\'s layout handshake today')
	}
	validate_rx_target(sat_comm_view(sat_view(m, parts[0])))
	if 'comm' in m.part.threads_of[parts[0]] or { []string{} } {
		panic('loom2v: partition "${parts[0]}" drives a bus, so its image has a comm thread of the platform\'s — its own thread "comm" needs another name')
	}
	for sname in m.sig_names {
		si := m.sig_of[sname] or { continue }
		if !si.external || si.bus !in m.part.bus_part {
			continue
		}
		part := m.part.bus_part[si.bus]
		for fb in m.fbs {
			if si.rx && sname in fb.reads && fb.part != part && (m.part.external[fb.part] or { false }) {
				panic('loom2v: signal "${sname}" comes from bus "${si.bus}" on partition "${part}"\'s core and is read by fb "${fb.name}" in partition "${fb.part}" — a frame crosses to the owner image, not from one satellite to another')
			}
		}
	}
	if raw_queues(m).len > 0 && m.telem.bus == '' {
		panic('loom2v: frames cross between bus "${m.part.bus_part.keys()[0]}" and the owner image, whose comm thread takes them — give the owner a [telemetry] bus of its own')
	}
}

// --- frames between the cores ---

// raw_up_depth: received frames that may wait for the owner's comm thread, which the doorbell wakes or
// its own tick; raw_down_depth: built frames that may wait for the satellite's to have room to send.
const raw_up_depth = 32
const raw_down_depth = 16

// raw_head_bytes: a crossing frame's id, length and format, before its data
const raw_head_bytes = 8

fn raw_type(bus string) string {
	return 'Raw_${bus}'
}

fn raw_name(bus string, up bool) string {
	return 'raw_${bus}_' + if up { 'up' } else { 'down' }
}

// raw_frames: the frames of a satellite's `bus` that cross to the owner (`up`: the owner uses a signal
// of them) or from it (the owner builds them), each by its first signal. `m` is the owner's view.
fn raw_frames(m Model, bus string, up bool) []SigInfo {
	mut out := []SigInfo{}
	for _, list in if up { rx_target_sigs(m) } else { tx_target_sigs(m) } {
		si := m.sig_of[list[0]] or { continue }
		if si.bus == bus {
			out << si
		}
	}
	return out
}

// raw_data_bytes: the data a frame crossing for `bus` may have, in whole words
fn raw_data_bytes(m Model, bus string) int {
	mut n := 0
	mut all := raw_frames(m, bus, true)
	all << raw_frames(m, bus, false)
	for si in all {
		if si.dbc_dlc > n {
			n = si.dbc_dlc
		}
	}
	return (n + 3) / 4 * 4
}

// raw_queues: a queue each way for each bus of a satellite's that has frames to cross (gen_xqueue.v lays
// them behind the queued signals')
fn raw_queues(m Model) []XQueue {
	mut out := []XQueue{}
	mut buses := m.part.bus_part.keys()
	buses.sort()
	for bus in buses {
		n := raw_data_bytes(m, bus)
		for up in [true, false] {
			if raw_frames(m, bus, up).len == 0 {
				continue
			}
			out << XQueue{
				name:  raw_name(bus, up)
				up:    up
				sat:   m.part.bus_part[bus]
				depth: if up { raw_up_depth } else { raw_down_depth }
				size:  raw_head_bytes + n
				items: 'frame,'
				raw:   true
				bus:   bus
			}
		}
	}
	return out
}

// raw_types: the crossing frame of each bus, as both images hold it, and its two copies
fn raw_types(m Model) []string {
	mut g := []string{}
	mut buses := m.part.bus_part.keys()
	buses.sort()
	for bus in buses {
		q := m.xqueues.filter(it.name in [raw_name(bus, true), raw_name(bus, false)])
		if q.len == 0 {
			continue
		}
		t := raw_type(bus)
		n := q[0].size - raw_head_bytes
		g << ''
		g << '// ${t}: a frame of bus "${bus}" between the cores, whole'
		g << 'struct ${t} {'
		g << 'mut:'
		g << '\tid    u32'
		g << '\tlen   u8'
		g << '\text   u8'
		g << '\tspare u16'
		g << '\tdata  [${n}]u8'
		g << '}'
	}
	return g
}

// --- the owner's side ---

// sat_rx_drain: the owner's drain of the frames that crossed from a satellite's buses, each through the
// receive arm a frame of the owner's own bus takes. Nothing of the item is trusted: an arm asks for the
// id, the format and the exact length of its frame before it reads the data, which is copied whole.
fn sat_rx_drain(m Model) []string {
	mut g := []string{}
	for q in m.xqueues {
		if !q.raw || !q.up {
			continue
		}
		t := raw_type(q.bus)
		g << '\t\t// bus "${q.bus}", which partition "${q.sat}" drives: its frames for this core'
		g << '\t\tmut ${q.name} := ${t}{}'
		g << '\t\tmut ${q.name}_lost := u32(0)'
		g << '\t\tfor _ in 0 .. ${q.depth} { // a queue full at most: the other core cannot hold this thread'
		g << '\t\t\tif ${q.fns()}_pop(${q.ring_name()}, ${q.end_name()}, u32(${q.depth}), u32(sizeof(${t})), &${q.name}, &${q.name}_lost) == 0 {'
		g << '\t\t\t\tbreak'
		g << '\t\t\t}'
		g << '\t\t\tg_${q.name}_lost += ${q.name}_lost'
		g << '\t\t\trx.id = ${q.name}.id'
		g << '\t\t\trx.len = ${q.name}.len'
		g << '\t\t\trx.ext = ${q.name}.ext != 0'
		g << '\t\t\tfor i in 0 .. ${q.size - raw_head_bytes} {'
		g << '\t\t\t\trx.data[i] = ${q.name}.data[i]'
		g << '\t\t\t}'
		g << rx_target_arms(m, q.bus)
		g << '\t\t}'
	}
	return g
}

// sat_rx_globals: the frames that found the queue to the owner full, for an SWD reader
fn sat_rx_globals(m Model) []string {
	mut g := []string{}
	for q in m.xqueues {
		if q.raw && q.up {
			g << exported_global('g_${q.name}_lost', 'u32')
		}
	}
	return g
}

fn sat_tx_type(bus string) string {
	return 'SatTx_${bus}'
}

fn sat_tx_var(bus string) string {
	return 'sat_tx_${snake(bus)}'
}

// sat_tx_types: what the owner's send functions take for a channel where the bus is a satellite's: the
// queue to it. One not taken from now (sat_raw_taking), or full, is a controller with no room: the frame
// waits, its counters unmoved.
fn sat_tx_types(m Model) []string {
	mut g := []string{}
	for q in m.xqueues {
		if !q.raw || q.up {
			continue
		}
		t := raw_type(q.bus)
		n := sat_tx_type(q.bus)
		g << ''
		g << '// ${n}: bus "${q.bus}" as this core sends on it: a frame built here crosses whole to "${q.sat}"'
		g << 'struct ${n} {'
		g << 'mut:'
		g << '\tout ${t}'
		g << '}'
		g << ''
		g << 'fn (t &${n}) tx_ready() bool {'
		g << '\treturn C.xcore_oq_room(${q.ring_name()}, ${q.end_name()}, u32(${q.depth})) != 0'
		g << '}'
		g << ''
		g << 'fn (mut t ${n}) send(fr can.Frame) bool {'
		g << '\tt.out.id = fr.id'
		g << '\tt.out.len = fr.len'
		g << '\tt.out.ext = if fr.ext { u8(1) } else { u8(0) }'
		g << '\tfor i in 0 .. ${q.size - raw_head_bytes} {'
		g << '\t\tt.out.data[i] = fr.data[i]'
		g << '\t}'
		g << '\treturn ${q.fns()}_push(${q.ring_name()}, ${q.end_name()}, u32(${q.depth}), u32(sizeof(${t})), &t.out) != 0'
		g << '}'
	}
	return g
}

// sat_tx_globals: the comm thread's instance of each, in bss as g_comm_rx is: its frame's address
// reaches the queue, and V3 moves such a local to the heap.
fn sat_tx_globals(m Model) []string {
	return m.xqueues.filter(it.raw && !it.up).map('\tg_${sat_tx_var(it.bus)}  ${sat_tx_type(it.bus)}')
}

// sat_tx_locals: the thread's name for it
fn sat_tx_locals(m Model) []string {
	return m.xqueues.filter(it.raw && !it.up).map('\tmut ${sat_tx_var(it.bus)} := &g_${sat_tx_var(it.bus)} // bss: see the __global block')
}

// --- the gate word ---

// sat_gate_name: the owner->satellite channel that carries what silences the satellite's buses with the
// node: 0x28 and the network's sleep. One u32, published every pass of the owner's comm thread.
const sat_gate_name = 'sat_bus_gate'
const sat_gate_rx = 1 // 0x28 leaves reception on
const sat_gate_tx = 2 // ... and transmission
const sat_gate_awake = 4 // the network is awake

// sat_gate_on: the node has something that silences a bus, and a bus on a satellite.
fn sat_gate_on(m Model) bool {
	return m.part.bus_part.len > 0 && (m.isotp_conns.len > 0 || m.nm.on)
}

fn sat_gate_sig() SigInfo {
	return SigInfo{
		name:   sat_gate_name
		fields: [SigField{'bits', 'u32'}]
	}
}

// sat_gate_publish: the owner's pass, after NM's tick
fn sat_gate_publish(m Model) []string {
	if !sat_gate_on(m) {
		return []string{}
	}
	mut g := ["\t\t// what silences this node's buses, for the one the other core drives"]
	g << '\t\tmut sat_gate := u32(0)'
	bits := [
		[if m.isotp_conns.len > 0 { 'g_diag.server.rx_enabled()' } else { '' }, '${sat_gate_rx}',
			'0x28: reception'],
		[if m.isotp_conns.len > 0 { 'g_diag.server.tx_enabled()' } else { '' }, '${sat_gate_tx}',
			'0x28: transmission'],
		[if m.nm.on { 'nm_up' } else { '' }, '${sat_gate_awake}', 'the network is awake'],
	]
	for b in bits {
		if b[0] == '' {
			g << '\t\tsat_gate |= ${b[1]} // ${b[2]}: nothing here turns it off'
			continue
		}
		g << '\t\tif ${b[0]} {'
		g << '\t\t\tsat_gate |= ${b[1]} // ${b[2]}'
		g << '\t\t}'
	}
	g << '\t\tC.xcore_opub_n(u32(${m.xdown_off[sat_gate_name] or { 0 }}), 1, &sat_gate)'
	return g
}

// --- the satellite's side ---

// sat_view: the node as satellite `part`'s image has it, for the emitters it shares with the owner's.
fn sat_view(m Model, part string) Model {
	if sat_buses(m, part).len == 0 {
		return m
	}
	mut only := m.part
	only.external = m.part.external.clone()
	for name, _ in m.part.core_of {
		only.external[name] = name != part
	}
	here := m.sig_names.filter((m.sig_of[it] or { SigInfo{} }).bus in sat_buses(m, part))
	mut groups := m.rx_groups.filter(it.down)
	groups << rx_groups_of(here, m.sig_of, only, m.fbs, '', m.target)
	return Model{
		...m
		view:           part
		fb_reads_owner: fb_reads_owner(m.fbs, only)
		rx_groups:      groups
	}
}

// sat_comm_view: ... and as its comm thread has it: nothing of what only the owner's does.
fn sat_comm_view(v Model) Model {
	mut telem := v.telem
	telem.bus = sat_buses(v, v.view)[0]
	return Model{
		...v
		telem:      telem
		eth:        ''
		eth_frames: []
		faults:     []
		routes:     []
	}
}

// sat_threads: a satellite image's threads, in the order they are created and numbered.
fn sat_threads(m Model, part string) []string {
	mut out := []string{}
	if sat_buses(m, part).len > 0 {
		out << 'comm'
	}
	out << m.part.threads_of[part] or { []string{} }
	return out
}

// sat_comm_prio: just above the application's threads, as on the owner.
fn sat_comm_prio(m Model, part string) int {
	mut least := 32
	for thr in m.part.threads_of[part] or { []string{} } {
		least = int_min(least, m.part.thread_prio[thr] or { 10 })
	}
	if least < 1 {
		panic('loom2v: partition "${part}" drives a bus: its comm thread runs one above its threads, so they need a priority >= 1 (one has ${least})')
	}
	return least - 1
}

fn sat_raw(v Model, bus string, up bool) ?XQueue {
	for q in v.xqueues {
		if q.raw && q.bus == bus && q.up == up {
			return q
		}
	}
	return none
}

// sat_comm_types: the types and send functions of the satellite's comm thread
fn sat_comm_types(c Model) []string {
	mut g := []string{}
	g << rx_group_types(Model{ ...c, rx_groups: c.rx_groups.filter(!it.down) })
	g << raw_types(c)
	g << comm_state_struct(c)
	g << tx_target_fns(c)
	return g
}

fn sat_comm_decls(c Model) []string {
	mut g := [
		'fn C.comm_rx_irq_enable_idx(int) // a frame received on this controller wakes the comm thread',
		'fn C.comm_rx_wait(u32) u32 // block up to N ticks; returns 0 if woken by rx',
	]
	if doorbell_raw(c) && !c.bulk.any(bulk_in_image(it, c.part, c.view) && bulk_rings(it, c.part)) { // the pools' glue declares it
		g << "fn C.xcore_doorbell_ring() // interrupt the owner, whose comm thread takes the frames (the board's doorbell)"
	}
	return g
}

fn sat_comm_globals(c Model) []string {
	mut g := ['\tg_comm_tcb   [32]u64  // the thread that owns the buses']
	g << stack_global('comm', comm_stack_bytes(c, 4096))
	g << '\tg_comm_rx  can.Frame'
	if c.xqueues.any(it.raw && !it.up) {
		g << '\tg_comm_tx  can.Frame'
	}
	g << comm_state_global(c)
	return g
}

// sat_comm_swd: what an SWD reader finds of it, each on a line of its own
fn sat_comm_swd(c Model) []string {
	mut g := exported_global('g_rx_count', 'u32')
	g << exported_global('g_rx_last', 'u32')
	for q in c.xqueues.filter(it.raw && !it.up) {
		g << exported_global('g_${q.name}_unsent', 'u32')
	}
	return g
}

// sat_gate_read: the gate word, once a pass. Until this boot of the owner has written one, nothing is
// sent and no deadline runs.
fn sat_gate_read(c Model) []string {
	if !sat_gate_on(c) {
		return []string{}
	}
	mut g := ["\t\t// what silences the node's buses, from the owner; nothing is sent before its first word"]
	g << '\t\tmut gate := [3]u32{}'
	g << '\t\tgated := if C.xcore_down_read(u32(${c.xdown_off[sat_gate_name] or { 0 }}), u32(1), &gate[0]) != 0 { gate[2] } else { u32(0) }'
	owner := rx_target_owner(c)
	if rx_target_on(c) && owner.rx_on != '' {
		g << '\t\t${owner.rx_on} := gated & ${sat_gate_rx} != 0'
	}
	if rx_target_on(c) && owner.awake != '' {
		g << '\t\t${owner.awake} := gated & ${sat_gate_awake} != 0'
	}
	g << '\t\ttx_on := gated & ${sat_gate_tx | sat_gate_awake} == ${sat_gate_tx | sat_gate_awake}'
	return g
}

// sat_raw_push: the frames of `bus` the owner uses, handed over whole as they were received
fn sat_raw_push(m Model, bus string) []string {
	q := sat_raw(m, bus, true) or { return []string{} }
	mut g := []string{}
	match_of := raw_frames(m, bus, true).map('(rx.id == ${it.dbc_msg}_id && rx.len == ${it.dbc_msg}_dlc && rx.ext == ${it.dbc_ext})')
	g << '\t\t\tif ${match_of.join('\n\t\t\t\t|| ')} { // the owner uses it'
	g << '\t\t\t\t${q.name}.id = rx.id'
	g << '\t\t\t\t${q.name}.len = rx.len'
	g << '\t\t\t\t${q.name}.ext = if rx.ext { u8(1) } else { u8(0) }'
	g << '\t\t\t\tfor i in 0 .. ${q.size - raw_head_bytes} {'
	g << '\t\t\t\t\t${q.name}.data[i] = rx.data[i]'
	g << '\t\t\t\t}'
	g << '\t\t\t\t${q.fns()}_push(${q.ring_name()}, ${q.end_name()}, u32(${q.depth}), u32(sizeof(${raw_type(bus)})), &${q.name}) // a full queue counts it lost'
	if doorbell_raw(m) {
		g << '\t\t\t\tring = true'
	}
	g << '\t\t\t}'
	return g
}

// sat_raw_send: the frames the owner built, onto the wire while the controller has room. One in the queue
// is one handed to the controller: it goes out though the gate has shut since. What keeps old ones from
// piling up is sat_raw_taking. The item is not trusted, as in sat_rx_drain: a length past the data is no
// frame of this build, and is counted with the lost.
fn sat_raw_send(m Model, bus string, ch string) []string {
	q := sat_raw(m, bus, false) or { return []string{} }
	mut lost := 'g_${q.name}_unsent++'
	mut g := []string{}
	pop := '${q.fns()}_pop(${q.ring_name()}, ${q.end_name()}, u32(${q.depth}), u32(sizeof(${raw_type(bus)})), &${q.name}, &raw_lost)'
	g << '\t\tfor _ in 0 .. ${q.depth} { // a queue full at most: the other core cannot hold this thread'
	g << '\t\t\tif !${ch}.tx_ready() || ${pop} == 0 {'
	g << '\t\t\t\tbreak'
	g << '\t\t\t}'
	g << '\t\t\tif ${q.name}.len > ${q.size - raw_head_bytes} {'
	g << '\t\t\t\t${lost}'
	g << '\t\t\t\tcontinue'
	g << '\t\t\t}'
	g << '\t\t\tg_comm_tx.id = ${q.name}.id'
	g << '\t\t\tg_comm_tx.len = ${q.name}.len'
	g << '\t\t\tg_comm_tx.ext = ${q.name}.ext != 0'
	g << '\t\t\tfor i in 0 .. ${q.size - raw_head_bytes} {'
	g << '\t\t\t\tg_comm_tx.data[i] = ${q.name}.data[i]'
	g << '\t\t\t}'
	g << '\t\t\tif !${ch}.send(g_comm_tx) { // refused after tx_ready (a bus race): a frame lost, as on the wire'
	g << '\t\t\t\t${lost}'
	g << '\t\t\t}'
	g << '\t\t}'
	return g
}

// sat_raw_taking: what the owner's send functions find when they ask for room: this bus's gate is open
// and its controller has room NOW. So a frame is built when it can go out, as on a bus of the owner's:
// not before this core runs, not while the bus is off, and not for a gate this core has yet to see open.
fn sat_raw_taking(m Model, bus string, ch string) []string {
	q := sat_raw(m, bus, false) or { return []string{} }
	now := if sat_gate_on(m) { 'tx_on && ' } else { '' } + '${ch}.tx_ready()'
	return ['\t\t${q.fns()}_taking(${q.ring_name()}, ${q.end_name()}, if ${now} { 1 } else { 0 })']
}

// sat_comm_entry: the comm thread of satellite partition `part`. `m` is the owner's view of the node,
// which says what crosses; `c` this image's.
fn sat_comm_entry(m Model, c Model, doc toml.Doc) []string {
	buses := sat_buses(m, c.view)
	mut g := ['', "// the comm thread: this core's buses, ${buses.join(', ')} (docs/multi-image.md)"]
	g << 'fn comm_thread_entry(_ u32) {'
	for b in buses {
		ch := gw_var(b, c.telem.bus)
		idx := fdcan_index_of(b)
		g << '\tmut ${ch} := can.Channel{} // bus ${b}'
		g << "\tif !${ch}.open('${idx}', ${ecumodel.bus_fd(doc, b)}) { // the owner core clocked it and set its pins"
		g << "\t\tfor { C._tx_thread_sleep(1000) } // dead channel — park: this core's startup is never acknowledged"
		g << '\t}'
		g << '\tC.comm_rx_irq_enable_idx(${idx})'
	}
	g << comm_state_init(c)
	g << '\tmut rx := &g_comm_rx // bss: see the __global block'
	mut polled := false
	for q in m.xqueues.filter(it.raw) {
		g << '\tmut ${q.name} := ${raw_type(q.bus)}{}'
	}
	if m.xqueues.any(it.raw && !it.up) {
		polled = true
		g << '\tmut raw_lost := u32(0)'
		for q in m.xqueues.filter(it.raw && !it.up) {
			g << '\t${q.fns()}_taking(${q.ring_name()}, ${q.end_name()}, 0)'
			g << '\tfor _ in 0 .. ${q.depth} {'
			g << '\t\tif ${q.fns()}_pop(${q.ring_name()}, ${q.end_name()}, u32(${q.depth}), u32(sizeof(${raw_type(q.bus)})), &${q.name}, &raw_lost) == 0 {'
			g << '\t\t\tbreak'
			g << '\t\t}'
			g << '\t\tg_${q.name}_unsent++ // left from before this core alone restarted: too old to send'
			g << '\t}'
		}
	}
	g << life_up_line('comm')
	g << '\tfor {'
	if polled {
		g << '\t\tC.comm_rx_wait(1) // a received frame wakes it at once, a frame from the owner within a tick'
	} else {
		g << '\t\tC.comm_rx_wait(10) // block up to 10 ticks; a received frame wakes it at once'
	}
	g << sat_gate_read(c)
	g << rx_target_top(c)
	if doorbell_raw(m) {
		g << '\t\tmut ring := false'
	}
	for b in buses {
		g << '\t\tfor ${gw_var(b, c.telem.bus)}.recv(mut rx) { // bus ${b}'
		g << sat_raw_push(m, b)
		g << rx_target_arms(c, b)
		g << '\t\t}'
	}
	if doorbell_raw(m) {
		g << '\t\tif ring {'
		g << '\t\t\tC.xcore_doorbell_ring()'
		g << '\t\t}'
	}
	g << rx_target_settle(c)
	for b in buses {
		g << sat_raw_send(m, b, gw_var(b, c.telem.bus))
	}
	if tx_target_sigs(c).len > 0 {
		g << '\t\tt1 := C.board_now_us()'
		g << tx_target_produce(c)
	}
	for b in buses {
		g << sat_raw_taking(m, b, gw_var(b, c.telem.bus))
	}
	g << watch_pass_lines(c, comm_tcb, '\t\t')
	g << '\t}'
	g << '}'
	return g
}

fn sat_comm_create(m Model, part string) []string {
	prio := sat_comm_prio(m, part)
	return ["\tC._tx_thread_create(&g_comm_tcb[0], c'comm', comm_thread_entry, u32(0),",
		'\t\t&g_comm_stack[0], u32(g_comm_stack.len), u32(${prio}), u32(${prio}), u32(0), u32(1))']
}

// doorbell_raw: a frame that crossed to the owner interrupts it
fn doorbell_raw(m Model) bool {
	return m.target.threadx && m.xqueues.any(it.raw && it.up)
}

// second_core_lines: what both images' builds say of the second core — the controllers it drives, bit n for
// controller n: the owner clocks them, sets their pins and routes their interrupts, and its driver leaves
// them alone; and whether the chip holds the cores apart, where the node says.
fn second_core_lines(m Model) []string {
	mut mask := 0
	for bus, part in m.part.bus_part {
		if part != '' {
			mask |= 1 << fdcan_index_of(bus).int()
		}
	}
	mut out := if mask == 0 { []string{} } else { ['LOOM_SAT_CANS := ${mask}'] }
	if on := m.target.core_protection {
		out << [
			'ifneq ($(BOARD_CORE_PROTECTION),1)',
			'$(error [target] core_protection is stated, but nothing on this board holds its cores apart (BOARD_CORE_PROTECTION in its board.mk): leave the key out)',
			'endif',
			'LOOM_CORE_PROTECTION := ${int(on)}',
		]
	}
	return out
}

// validate_core_protection: [target] core_protection is about a second core, and one that drives a bus
// reaches memory and controllers of the first unless the chip refuses it.
fn validate_core_protection(m Model) {
	on := m.target.core_protection or { return }
	if !m.part.external.values().any(it) {
		panic('loom2v: [target] core_protection is about a second core, and no [[partition]] has its own `image` or is `external` (docs/multi-image.md)')
	}
	if !on && m.part.bus_part.len > 0 {
		panic('loom2v: bus "${m.part.bus_part.keys()[0]}" is on the second core, and [target] core_protection = false leaves the first core\'s memory and controllers open to it (docs/memory-protection.md "Outside the cores")')
	}
}

// sat_bus_build_lines: whether a second core may drive a bus is its board's to say (board.mk), which
// the generator does not read.
fn sat_bus_build_lines(m Model, part string) []string {
	return [
		'ifneq ($(BOARD_SAT_CAN),1)',
		'$(error bus "${sat_buses(m, part).join('", "')}" is on the core of partition "${part}", but this board gives its second core no CAN controller (BOARD_SAT_CAN in its board.mk): put the bus on the owner image\'s core)',
		'endif',
	]
}
