// sysgen — the SYSTEM generator (multi-node P1b, docs/multi-node.md). The
// "dissolution": a cross-node signal is authored ONCE in system.toml (name,
// fields, producer, bus, DBC frame); each node authors only its INTERNALS
// (partitions/threads/FBs with reads/writes by signal name). sysgen merges them
// into a COMPLETE ecu.toml per node — the derived [bus]/[[signal]]/[[frame]] bus
// wiring + the generated [nm] identity, prepended to the authored internals —
// which then feeds the existing ecucheck/loom2v unchanged.
//
//   make tool-sysgen   # built once by tools/tools.mk, rebuilt when its sources change
//   bin/.tool-sysgen examples/system_full/system.toml
//
// Generated files land in <node-dir>/gen-ecu.toml. The generator NEVER edits the
// authored node or the DBC (the DBC is the hand-authored wire contract).
module main

import os
import time
import toml
import sysmodel
import tools.ecumodel
import tools.candb
import comm.isotp

fn main() {
	if os.args.len < 2 {
		eprintln('usage: sysgen <system.toml> [--out <dir>]')
		exit(2)
	}
	path := os.args[1]
	// --out lowers into a SCRATCH directory instead of beside system.toml, so a caller can
	// gate the lowered configs without writing into the source tree (syscheck does exactly
	// that -- see sysmodel.sysgen_errors). The generated [import] dbc path stays relative to
	// the system dir, so every referenced DBC is copied across and resolves unchanged.
	mut out_dir := ''
	for i := 2; i < os.args.len; i++ {
		if os.args[i] == '--out' && i + 1 < os.args.len {
			out_dir = os.args[i + 1]
			i++
		} else {
			eprintln('sysgen: unknown argument "${os.args[i]}"')
			exit(2)
		}
	}
	mut sys := sysmodel.parse_system(path) or {
		eprintln('sysgen: ${err}')
		exit(2)
	}
	// validate BEFORE generating — never emit wiring for an inconsistent system
	// (the same cross-node checks syscheck runs; a bad system is not buildable).
	load_errs := sys.load_nodes_partial()
	mut had_err := false
	for e in load_errs {
		eprintln('sysgen: ${e}')
		had_err = true
	}
	issues := sysmodel.validate_system_gen(sys)
	for iss in issues {
		if iss.severity == .error {
			eprintln('sysgen: ERROR [${iss.req}] ${iss.msg}')
			had_err = true
		}
	}
	if had_err {
		eprintln('sysgen: refusing to generate an inconsistent system')
		exit(1)
	}
	// the address manifest, decided before anything is written: a node it cannot name refuses all
	env := net_env(sys) or {
		eprintln('sysgen: ${err}')
		exit(1)
	}

	mut gen_dir := sys.dir
	if out_dir != '' {
		gen_dir = out_dir
		os.mkdir_all(gen_dir) or {
			eprintln('sysgen: mkdir ${gen_dir}: ${err}')
			exit(1)
		}
		copy_dbcs(sys, gen_dir) or {
			eprintln('sysgen: ${err}')
			exit(1)
		}
	}

	total := time.new_stopwatch()
	for n in sys.nodes {
		sw := time.new_stopwatch()
		out := generate_node(sys, n) or {
			eprintln('sysgen: node "${n.name}": ${err}')
			exit(1)
		}
		// generated files live beside system.toml, so [import] dbc resolves the
		// same as the bus's dbc path (relative to the system dir).
		gen_path := os.norm_path(os.join_path(gen_dir, 'gen-${n.name}.toml'))
		// Belt and braces behind check_node_name_is_an_identifier: a name is a FILE NAME here,
		// and `gen-` does not stop a traversal (`gen-..` is one component, then real `..`s
		// follow). The model check is the real fix; this refuses to WRITE outside the tree even
		// if some future path reaches here without it.
		if !inside(gen_dir, gen_path) {
			eprintln('sysgen: node "${n.name}": its generated file resolves to ${os.abs_path(gen_path)}, outside the output directory — a node name must be an identifier')
			exit(1)
		}
		// written aside and renamed into place: every node build runs sysgen over the whole
		// system, so under `make -j` another sysgen may be gating this file while this one writes
		// it, and a reader must see the old file or the new one, never a truncated one (#333).
		// os.mv: a rename where the platform replaces a file that way, a copy where it does not
		tmp_path := '${gen_path}.tmp.${os.getpid()}'
		os.write_file(tmp_path, out) or {
			eprintln('sysgen: write ${tmp_path}: ${err}')
			exit(1)
		}
		os.mv(tmp_path, gen_path) or {
			os.rm(tmp_path) or {}
			eprintln('sysgen: move ${tmp_path} -> ${gen_path}: ${err}')
			exit(1)
		}
		// gate the GENERATED node (partials never pass alone — the guarantee is
		// that what sysgen EMITS is buildable). ecucheck is the SCHEMA gate;
		// loom2v is the TARGET gate — it enforces the comm-thread bridge
		// constraints ecucheck can't see (a threadx external signal must be a
		// trivial u32 LE @ bit0, a standard id, cyclic, no E2E/SecOC), so a clean
		// verdict means the node actually generates, not just parses.
		gerrs := sysmodel.ecucheck_errors(gen_path)
		if gerrs.len > 0 {
			for e in gerrs {
				eprintln('sysgen: generated ${n.name}: ${e}')
			}
			exit(1)
		}
		// loom2v runs on EVERY node, with the DBC its node build hands it: the node gate's rules
		// ([uds] tables, DID gates, DoIP, ...) are loom2v's, so a node it is not run on is a node
		// the system gate cannot refuse (#351). A gateway gets the merged DBC its Makefile
		// builds (tools/dbcmerge, run here the same way); every other node its one CAN bus's.
		lerrs := loom2v_gate(sys, n, gen_path, gen_dir) or {
			eprintln('sysgen: node "${n.name}": ${err}')
			exit(1)
		}
		if lerrs.len > 0 {
			for e in lerrs {
				eprintln('sysgen: generated ${n.name}: ${e}')
			}
			exit(1)
		}
		println('sysgen: ${n.name} -> ${gen_path} (ok, ${sysmodel.secs(sw)})')
	}
	env_path := os.join_path(gen_dir, 'gen-net.env')
	if env == '' {
		os.rm(env_path) or {} // no endpoints now: a previous generation's addresses are not current
	} else {
		tmp_path := '${env_path}.tmp.${os.getpid()}'
		os.write_file(tmp_path, env) or {
			eprintln('sysgen: write ${tmp_path}: ${err}')
			exit(1)
		}
		os.mv(tmp_path, env_path) or {
			os.rm(tmp_path) or {}
			eprintln('sysgen: move ${tmp_path} -> ${env_path}: ${err}')
			exit(1)
		}
		println('sysgen: addresses -> ${env_path}')
	}
	println('sysgen: ${sys.nodes.len} node(s) generated + gated in ${sysmodel.secs(total)}')
}

// net_env: every node's endpoint as this generation resolved it — subnet and BLOB_NET_SUBNET
// applied — as KEY=value lines (<NODE>_ADDR, and <NODE>_PORT where it has one: a plain IP host
// has none), so a bench script, a Lua suite or a Python probe reads the generated addresses
// instead of keeping a copy of them. '': no endpoints.
fn net_env(sys sysmodel.System) !string {
	nodes := sys.nodes.filter(it.has_endpoint && it.endpoint != '')
	if nodes.len == 0 {
		return ''
	}
	mut keyed := map[string]string{}
	mut b := ['# generated by sysgen from system.toml — the addresses of this generation']
	if sys.subnet_applied {
		b << '# ${sysmodel.subnet_env}=${sys.subnet_override}'
	}
	for n in nodes {
		key := n.name.to_upper()
		if other := keyed[key] {
			return error('nodes "${other}" and "${n.name}" are both ${key}_ADDR in gen-net.env — names that differ only in case')
		}
		keyed[key] = n.name
		b << '${key}_ADDR=${n.endpoint}'
		if n.has_port {
			b << '${key}_PORT=${n.port}'
		}
	}
	return b.join('\n') + '\n'
}

// copy_dbcs mirrors every relative DBC a bus names into `dst`, keeping its sub-path. The
// lowered config writes `dbc = "<the authored relative path>"`, so a generated file only
// resolves it if the DBC sits at the same offset from the generated file as it does from
// system.toml. Absolute paths already resolve from anywhere and are left alone.
fn copy_dbcs(sys sysmodel.System, dst string) ! {
	mut done := map[string]bool{}
	for b in sys.buses {
		if b.dbc == '' || os.is_abs_path(b.dbc) || b.dbc in done {
			continue
		}
		done[b.dbc] = true
		src := os.join_path(sys.dir, b.dbc)
		if !os.exists(src) {
			continue // a missing DBC is the model checks' error to report, not this copy's
		}
		target := os.join_path(dst, b.dbc)
		// A relative path may still climb: `dbc = "../shared.dbc"` joined to the scratch dir
		// resolves OUTSIDE it, and this then mkdir -p's and copies there — overwriting whatever
		// sits at that name, and for a system under the temp root it can land back on the source
		// DBC itself. Refuse instead of writing: the caller asked for a self-contained tree.
		// Containment FIRST. The self-copy skip below must not run before this: an escaping
		// path whose target happens to BE its own source (--out into a subdirectory of the
		// system dir, with `dbc = "../x.dbc"`) would then be waved through, defeating the check
		// even though the staged tree is not self-contained.
		if !inside(dst, target) {
			return error('DBC "${b.dbc}" resolves outside the output directory (${os.abs_path(target)}) — a staged tree must be self-contained; use a path inside the system dir or an absolute one')
		}
		if os.norm_path(os.abs_path(src)) == os.norm_path(os.abs_path(target)) {
			// --out IS the system dir: the DBC is already where it needs to be, and copying a
			// file onto itself either fails its same-file check or truncates the authored
			// contract. Reached only after containment passed, so the tree is still valid.
			continue
		}
		os.mkdir_all(os.dir(target)) or { return error('mkdir ${os.dir(target)}: ${err}') }
		os.cp(src, target) or { return error('copy DBC ${b.dbc}: ${err}') }
	}
}

// generate_node emits the complete ecu.toml text for one node: the derived
// system-facing preamble, then the node's authored internals verbatim.
fn generate_node(sys sysmodel.System, node sysmodel.Node) !string {
	node_path := if os.is_abs_path(node.ecu) { node.ecu } else { os.join_path(sys.dir, node.ecu) }
	text := os.read_file(node_path) or { return error('read ${node_path}: ${err}') }
	// the authored internals, with the node's diag allocation lowered into an [isotp] that states
	// no ids (REQ-TOPO-014)
	authored := lower_isotp(node, text)!
	doc := toml.parse_file(node_path) or { return error('parse ${node_path}: ${err}') }
	view := sysmodel.parse_node_view(doc)

	// which local partition owns each signal (the FB that reads/writes it lives
	// in a thread that lives in a partition) — the [[signal]] from/to endpoint.
	sig_part := signal_partitions(doc)

	// A multi-bus node is a ROUTER — its [[route]]s are the whole point — UNLESS it is a plain
	// LEAF that happens to sit on a CAN bus and a someip segment at once. nodes/tester_node is
	// exactly that: it breathes an LED on can_net and hears h735_node's events on eth_net, routing
	// nothing between them. The router lowering emits every bus in the CAN/DBC shape and no
	// [someip] at all, so a leaf like that needs both halves in one file instead (#245 step 3).
	someip_leaf := sys.is_someip_leaf(node)
	mut someip_bus := sysmodel.Bus{}
	mut can_buses := []sysmodel.Bus{}
	for bn in node.buses {
		bb := sys.bus_by_name(bn) or { return error('bus "${bn}" not declared') }
		if bb.kind == 'someip' {
			someip_bus = bb
		} else {
			can_buses << bb
		}
	}
	if node.buses.len > 1 && !someip_leaf {
		return generate_gateway_node(sys, node, authored, view, sig_part)
	}

	// the bus carrying this node's CAN signals (for a someip leaf, its one CAN bus).
	bus := if someip_leaf { can_buses[0] } else { node_bus(sys, node) or { return err } }
	if bus.kind == 'someip' {
		return generate_someip_node(sys, node, bus, view, sig_part, authored)
	}

	mut b := []string{}
	b << '# GENERATED by tools/sysgen from system.toml — DO NOT EDIT.'
	b << '# Node "${node.name}": authored internals + system-owned wiring/identity.'
	b << ''
	if bus.dbc != '' {
		b << '[import]'
		b << 'dbc = "${bus.dbc}"'
		b << ''
	}
	iface := sysmodel.local_can_iface(node, bus)
	b << '[bus.${iface}]'
	b << 'interface = "${iface}"'
	b << 'fd        = ${bus.fd}'
	b << 'core      = 0'
	b << ''
	// identity, allocated by system.toml (REQ-TOPO-005): node id from [[node]],
	// A node without `nm` is not an NM node (a tester, a host-side node): no [nm] at all.
	// alive = the cluster's peers base + node, peers + timing from [bus.*.nm].
	if node.has_nm_alloc {
		b << '[nm]'
		b << 'node  = 0x${node.nm.hex()}'
		if node.nm_demand != '' {
			b << 'demand = "${node.nm_demand}"'
		}
		for key, l in {
			'requesters': node.nm_requesters
			'wakes':      node.nm_wakes
		} {
			if l.at(0) != '' {
				b << '${key} = "${l.at(0)}"'
			}
		}
		if bus.has_nm_cluster {
			b << 'alive = 0x${(bus.nm_peers_lo + node.nm).hex()}'
			b << 'peers = [0x${bus.nm_peers_lo.hex()}, 0x${bus.nm_peers_hi.hex()}]'
			if bus.nm_msg_cycle_ms > 0 {
				b << 'msg_cycle_ms = ${bus.nm_msg_cycle_ms}'
			}
			if bus.nm_timeout_ms > 0 {
				b << 'timeout_ms = ${bus.nm_timeout_ms}'
			}
			if bus.nm_repeat_ms > 0 {
				b << 'repeat_ms = ${bus.nm_repeat_ms}'
			}
			if bus.nm_wait_sleep_ms > 0 {
				b << 'wait_sleep_ms = ${bus.nm_wait_sleep_ms}'
			}
		} else {
			// no [bus.*.nm] cluster declared -> NM must NOT run. loom2v defaults an
			// [nm] with scalar keys (like `node`) to enabled = true with its default
			// peer range 0x500..0x53f, so without this the node would transmit
			// unvalidated default NM (syscheck skips NM checks when has_nm_cluster is
			// false). Disable it explicitly.
			b << 'enabled = false'
		}
	}
	b << ''

	// the CAN signals its FBs produce and consume; a someip leaf's segment traffic is lowered by
	// someip_sections below
	b << can_signal_sections(sys, node, bus, iface, view, sig_part, fn [someip_leaf, someip_bus] (sig sysmodel.SysSignal) bool {
		return !(someip_leaf && sig.bus == someip_bus.name)
	})!

	// the someip half of a leaf that is also a segment member (tester: can_net + eth_net).
	if someip_leaf {
		b << someip_sections(sys, node, someip_bus, view, sig_part)!
	}
	b << doip_section(node)
	b << doip_route_section(sys, node)

	// the authored internals, verbatim and LAST.
	b << '# --- authored internals (${os.file_name(node_path)}) ---'
	b << authored.trim_space()
	b << ''
	return b.join('\n')
}

// can_signal_sections lowers the CAN signals a node's FBs produce (tx on `bus`) and consume (rx),
// each kept only where `keep` says so.
fn can_signal_sections(sys sysmodel.System, node sysmodel.Node, bus sysmodel.Bus, iface string, view sysmodel.NodeView, sig_part SigParts, keep fn (sysmodel.SysSignal) bool) ![]string {
	// produced signals (this node is the SysSignal.producer): tx on the bus.
	mut b := []string{}
	mut emitted_frames := map[string]bool{}
	for sig in sys.signals {
		if sig.producer != node.name {
			continue
		}
		if !keep(sig) {
			continue
		}
		part := sig_part.writer[sig.name] or { return error('signal "${sig.name}" is produced here but no FB writes it') }
		b << '[[signal]]'
		b << 'name   = "${sig.name}"'
		b << 'fields = ${fields_inline(sig.fields)}'
		b << 'from   = "${part}"'
		b << 'to     = "${iface}"'
		b << ''
		// one [[frame]] per PDU: several signals may share a DBC message, but its
		// tx cadence is configured once (validated to agree in check_signals_dissolved).
		if sig.frame != '' && sig.frame !in emitted_frames {
			emitted_frames[sig.frame] = true
			cyc := sysmodel.effective_cycle_ms(sig.cycle_ms)
			b << '  [[frame]]'
			b << '  name = "${sig.frame}"'
			b << '  bus  = "${iface}"'
			b << '  tx   = { mode = "cyclic", cycle_ms = ${cyc} } # trailing comment terminates the nested [[frame]] parse (vlang/v#27684)'
			b << ''
		}
	}
	// consumed signals (an FB here reads a signal ANOTHER node produces): rx.
	// dedup repeated reads — two handlers reading one signal is a single rx port.
	protected := e2e_signals(sys, bus)
	mut rx_seen := map[string]bool{}
	for name in view.fb_reads {
		if name in rx_seen {
			continue
		}
		rx_seen[name] = true
		sig := sys.signal_by_name(name) or { continue }
		if sig.producer == node.name {
			continue // locally produced (or self-loop) — not a bus rx
		}
		if !keep(sig) {
			continue
		}
		// NOTE: no filter on sig.bus otherwise. A CONSUMER receives on ITS OWN bus, which for a
		// ROUTED signal is not the bus it was declared on — SteeringAngle originates on canfd_net and
		// reaches h755_node on can_net through h735_node. Filtering rx by origin dropped exactly
		// those three cross-bus reads (caught by diffing the regenerated tree).
		part := sig_part.reader[name] or { continue }
		// received through E2E (the frame on THIS node's bus says so in its DBC): the bridge's
		// receive status and lost count ride along, as on a someip E2E event — loom2v requires
		// both, so an E2E timeout never reaches the FB as a healthy-looking zero and a skipped
		// sequence reaches it at all (REQ-E2E-002)
		mut rx_fields := sig.fields.clone()
		if protected[sig.name] || sig.has_rx_timeout {
			rx_fields['status'] = 'RxStatus'
		}
		if protected[sig.name] {
			rx_fields['lost'] = 'u32'
		}
		b << '[[signal]]'
		b << 'name   = "${sig.name}"'
		b << 'fields = ${fields_inline(rx_fields)}'
		b << 'from   = "${iface}"'
		b << 'to     = "${part}"'
		b << ''
		// a receive deadline (`rx_timeout_ms`): the frame carrying it on THIS node's bus is judged
		// by it, once per frame (loom2v keys the deadline by frame name)
		if sig.has_rx_timeout {
			fname := frame_of_signal(sys, bus, sig.name) or { return error('signal "${sig.name}": ${err}') }
			if fname !in emitted_frames {
				emitted_frames[fname] = true
				b << '  [[frame]]'
				b << '  name = "${fname}"'
				b << '  bus  = "${iface}"'
				b << '  rx   = { timeout_ms = ${sig.rx_timeout_ms} } # trailing comment terminates the nested [[frame]] parse (vlang/v#27684)'
				b << ''
			}
		}
	}
	return b
}

// generate_gateway_node emits a multi-bus GATEWAY node (P2, docs/multi-node.md):
// one [bus.*] per bus (each carrying its own DBC — a gateway speaks >1 contract),
// the [nm] on the primary bus and a [[nm_bus]] per other bus with an NM cluster,
// any signals it itself produces/consumes, then the RESOLVED [[route]]s (source ->
// destination interface + the concrete src/dst DBC frames). Its authored internals
// come last, as always.
fn generate_gateway_node(sys sysmodel.System, node sysmodel.Node, authored string, view sysmodel.NodeView, sig_part SigParts) !string {
	mut b := []string{}
	b << '# GENERATED by tools/sysgen from system.toml — DO NOT EDIT.'
	b << '# Node "${node.name}": GATEWAY — multi-bus wiring + resolved routes + internals.'
	b << ''
	// one [bus.*] per CAN bus, each with its own dbc (loom2v P2c consumes per-bus DBCs). A someip
	// segment the gateway is a member of is not one of them: it has no DBC and no interface of its
	// own — the member joins it at its endpoint, and someip_sections below lowers that half.
	mut someip_bus := ?sysmodel.Bus(none)
	mut prim_name := ''
	for bn in node.buses {
		bus := sys.bus_by_name(bn) or { return error('bus "${bn}" not declared') }
		if bus.kind == 'someip' {
			someip_bus = bus
			continue
		}
		if prim_name == '' {
			prim_name = bn
		}
		b << '[bus.${bus.interface}]'
		b << 'interface = "${bus.interface}"'
		b << 'fd        = ${bus.fd}'
		b << 'core      = 0'
		if bus.dbc != '' {
			b << 'dbc       = "${bus.dbc}"'
		}
		b << ''
	}
	// identity: [nm] on the PRIMARY bus — the first CAN bus, since a segment carries no NM — and
	// an instance per other cluster ([[nm_bus]], docs/multi-node.md).
	prim := sys.bus_by_name(prim_name) or { return error('gateway has no CAN bus') }
	if node.has_nm_alloc {
		b << '[nm]'
		b << 'node  = 0x${node.nm.hex()}'
		if node.nm_demand != '' {
			b << 'demand = "${node.nm_demand}"'
		}
		for key, l in {
			'requesters': node.nm_requesters
			'wakes':      node.nm_wakes
		} {
			if l.at(0) != '' {
				b << '${key} = "${l.at(0)}"'
			}
		}
		if prim.has_nm_cluster {
			// NM runs INSIDE the comm thread, on the telemetry bus — [nm].bus only labels
			// the manifest, it does not move the tx (checks.v). So the gateway's telemetry
			// bus MUST equal its primary NM bus; that is enforced in check_dissolved_nodes,
			// and here we simply emit the cluster (no misleading [nm].bus).
			b << 'alive = 0x${(prim.nm_peers_lo + node.nm).hex()}'
			b << 'peers = [0x${prim.nm_peers_lo.hex()}, 0x${prim.nm_peers_hi.hex()}]'
			if prim.nm_msg_cycle_ms > 0 {
				b << 'msg_cycle_ms = ${prim.nm_msg_cycle_ms}'
			}
			if prim.nm_timeout_ms > 0 {
				b << 'timeout_ms = ${prim.nm_timeout_ms}'
			}
			if prim.nm_repeat_ms > 0 {
				b << 'repeat_ms = ${prim.nm_repeat_ms}'
			}
			if prim.nm_wait_sleep_ms > 0 {
				b << 'wait_sleep_ms = ${prim.nm_wait_sleep_ms}'
			}
		} else {
			b << 'enabled = false'
		}
		// each other CAN bus with a cluster: an instance of its own on that bus's channel
		for i, nm in sysmodel.gateway_nm_memberships(sys, node) {
			sb := sys.bus_by_name(nm.bus) or { continue }
			b << ''
			b << '[[nm_bus]]'
			b << 'bus   = "${sb.interface}"'
			b << 'alive = 0x${nm.alive.hex()}'
			b << 'peers = [0x${nm.lo.hex()}, 0x${nm.hi.hex()}]'
			for key, l in {
				'requesters': node.nm_requesters
				'wakes':      node.nm_wakes
			} {
				if l.at(i + 1) != '' {
					b << '${key} = "${l.at(i + 1)}"'
				}
			}
			if sb.nm_msg_cycle_ms > 0 {
				b << 'msg_cycle_ms = ${sb.nm_msg_cycle_ms}'
			}
			if sb.nm_timeout_ms > 0 {
				b << 'timeout_ms = ${sb.nm_timeout_ms}'
			}
			if sb.nm_repeat_ms > 0 {
				b << 'repeat_ms = ${sb.nm_repeat_ms}'
			}
			if sb.nm_wait_sleep_ms > 0 {
				b << 'wait_sleep_ms = ${sb.nm_wait_sleep_ms}'
			}
		}
	}
	b << ''
	// the signals its own FBs produce and consume, per CAN bus: its primary bus, where its comm
	// thread runs, and the buses it routes on, where that thread opens a channel (sysmodel refuses
	// one on any other bus)
	for bn in node.buses {
		bus := sys.bus_by_name(bn) or { continue }
		if bus.kind == 'someip' {
			continue
		}
		b << can_signal_sections(sys, node, bus, bus.interface, view, sig_part, fn [bus] (sig sysmodel.SysSignal) bool {
			return sig.bus == bus.name
		})!
	}
	// the resolved routes this gateway carries.
	for r in sys.routes {
		if r.gateway != node.name {
			continue
		}
		if r.signal == '' {
			b << lower_frame_route(sys, r)!
			continue
		}
		b << lower_signal_route(sys, r)!
	}
	// the gateway's own SOME/IP half: a member of a segment publishes / consumes events there
	// (h735_node's GwStatus on eth_net). Routes never touch it — check_routes refuses a route across a
	// someip bus, so nothing here translates between CAN and SOME/IP.
	if sb := someip_bus {
		b << someip_sections(sys, node, sb, view, sig_part)!
	}
	b << doip_section(node)
	b << doip_route_section(sys, node)
	b << '# --- authored internals (${os.file_name(node.ecu)}) ---'
	b << authored.trim_space()
	b << ''
	return b.join('\n')
}

// lower_signal_route resolves a SIGNAL [[route]] to concrete interfaces + the DBC
// frames that carry the signal on each bus (source per from.dbc, destination per
// to.dbc). A signal absent from either DBC is a generation error — the decode /
// re-encode has no frame (REQ-TOPO-008/-003).
fn lower_signal_route(sys sysmodel.System, r sysmodel.Route) ![]string {
	from := sys.bus_by_name(r.from) or { return error('route: bus "${r.from}" not declared') }
	to := sys.bus_by_name(r.to) or { return error('route: bus "${r.to}" not declared') }
	src_frame := frame_of_signal(sys, from, r.signal) or {
		return error('route signal "${r.signal}": ${err}')
	}
	dst_frame := frame_of_signal(sys, to, r.signal) or {
		return error('route signal "${r.signal}": ${err}')
	}
	// the nested-table [[route]] form loom2v/ecucheck already parse (from = { bus,
	// frame }, to = { bus, frame }), extended with the top-level `signal` that marks
	// it a translating route (decode `src_frame` on `from`, re-encode `dst_frame` on `to`).
	mut out := []string{}
	out << '[[route]] # GENERATED — resolved interfaces + src/dst DBC frames'
	out << 'signal = "${r.signal}"'
	out << 'from = { bus = "${from.interface}", frame = "${src_frame}" }'
	out << 'to   = { bus = "${to.interface}", frame = "${dst_frame}" }'
	out << ''
	return out
}

// lower_frame_route resolves a raw FRAME [[route]] to concrete interfaces. The PDU
// is forwarded unchanged, so it emits the raw shape loom2v parses (from = { bus,
// frame }, to = { bus }) with no `signal` and no id remap — the full-contract
// compare (syscheck REQ-TOPO-007) has already proven both buses define the frame
// identically, so the source id is also valid on the destination bus.
fn lower_frame_route(sys sysmodel.System, r sysmodel.Route) ![]string {
	from := sys.bus_by_name(r.from) or { return error('route: bus "${r.from}" not declared') }
	to := sys.bus_by_name(r.to) or { return error('route: bus "${r.to}" not declared') }
	if r.frame == '' {
		return error('frame route: empty frame')
	}
	mut out := []string{}
	out << '[[route]] # GENERATED — raw frame forward, contract-verified (REQ-TOPO-007)'
	out << 'from = { bus = "${from.interface}", frame = "${r.frame}" }'
	out << 'to   = { bus = "${to.interface}" }'
	out << ''
	return out
}

// frame_of_signal returns the DBC message name that carries `sig` on `bus` (the
// bus's DBC must define it as an SG_ in EXACTLY ONE message). Errors if the bus has
// no DBC, no such SG_, or the signal appears in more than one frame — an ambiguous
// mapping would silently lower the route to the wrong CAN id / cadence.
fn frame_of_signal(sys sysmodel.System, bus sysmodel.Bus, sig string) !string {
	if bus.dbc == '' {
		return error('bus "${bus.name}" has no DBC to resolve the frame')
	}
	path := if os.is_abs_path(bus.dbc) { bus.dbc } else { os.join_path(sys.dir, bus.dbc) }
	db := candb.load_dbc_file(path) or { return error('load DBC "${bus.dbc}": ${err}') }
	mut hits := []string{}
	for m in db.messages {
		for s in m.signals {
			if s.name == sig {
				hits << m.name
				break
			}
		}
	}
	if hits.len == 0 {
		return error('not defined in bus "${bus.name}" DBC "${bus.dbc}"')
	}
	if hits.len > 1 {
		return error('appears in ${hits.len} frames (${hits.join(', ')}) in bus "${bus.name}" DBC "${bus.dbc}" — the route mapping is ambiguous')
	}
	return hits[0]
}

// e2e_signals: the signals CAN bus `bus` carries in a frame its DBC declares E2E-protected
// (blobly_net's docs/dbc_attributes.md) — a receiver's bridge checks those and reports a status.
// One parse of the bus's DBC; a signal in several frames is frame_of_signal's to refuse, so it is
// marked only when every frame carrying it is protected. A DBC that does not load marks nothing:
// the lowering's own DBC reads report it.
fn e2e_signals(sys sysmodel.System, bus sysmodel.Bus) map[string]bool {
	mut out := map[string]bool{}
	if bus.dbc == '' {
		return out
	}
	path := if os.is_abs_path(bus.dbc) { bus.dbc } else { os.join_path(sys.dir, bus.dbc) }
	db := candb.load_dbc_file(path) or { return out }
	mut seen := map[string]bool{}
	for m in db.messages {
		for s in m.signals {
			if s.name in seen {
				out[s.name] = out[s.name] && m.e2e.declared()
			} else {
				seen[s.name] = true
				out[s.name] = m.e2e.declared()
			}
		}
	}
	return out
}

// SigParts: the partition owning each signal a node's FBs handle (fb -> thread -> partition).
struct SigParts {
mut:
	writer map[string]string // a produced signal: the partition of the FB writing it
	reader map[string]string // a consumed signal: the reader partition, owner image first
}

// signal_partitions maps each signal a node's FBs write to the WRITER's partition and each
// signal they read to a reader's partition. Neither depends on FB declaration order: the first
// writer is kept, and a reader on the owner image wins over one on a satellite image (a
// partition with `image =` or `external = true`), else the first reader is kept.
fn signal_partitions(doc toml.Doc) SigParts {
	own_image := ecumodel.image_partitions_of(doc)
	mut out := SigParts{}
	mut readers := map[string][]string{} // signal -> reader partitions, FB order
	for fb in ecumodel.fb_places(doc) {
		if fb.part == '' {
			continue
		}
		for name in fb.reads {
			readers[name] << fb.part
		}
		for name in fb.writes {
			if name !in out.writer {
				out.writer[name] = fb.part
			}
		}
	}
	// the one rule a lowered `to` and a node-internal derived one both take (ecumodel)
	for name, rs in readers {
		out.reader[name] = ecumodel.consumer_partition('', rs, own_image)
	}
	return out
}

// fields_inline renders a { name = "type", … } TOML inline table in SOURCE DECLARATION
// order — field order is the WIRE contract for remote signals (one lane per field, in
// order), so sorting here could silently swap two same-width fields' CAN lanes between
// regenerations while every validator still passes (codex #211 r15). V's toml maps
// preserve insertion order (the pair path has relied on it, bench-verified, since the
// multi-image emitter), so emitting in iteration order IS byte-stable.
fn fields_inline(fields map[string]string) string {
	mut parts := []string{}
	for k, v in fields {
		parts << '${k} = "${v}"'
	}
	return '{ ${parts.join(", ")} }'
}

// node_bus returns the single system bus a P1 node sits on (its signals ride it).
// inside: does `target` land within `root`?
//
// Both sides are made ABSOLUTE first. Normalising alone is not enough: invoked from the system
// directory as `sysgen system.toml`, sys.dir is "." — so the root normalises to "." while the
// target normalises to a bare "gen-node.toml", and a prefix test on "./" rejects the ordinary
// in-directory output. `--out .` has the same shape, and a root of "/" would compare against a
// doubled separator. Equality counts as inside so a root-relative target is not refused either.
fn inside(root string, target string) bool {
	r := os.norm_path(os.abs_path(root))
	t := os.norm_path(os.abs_path(target))
	if r == t {
		return true
	}
	sep := if r.ends_with(os.path_separator) { '' } else { os.path_separator }
	return t.starts_with(r + sep)
}

// loom2v_gate runs loom2v on a generated node with the DBC its node build uses, returning the
// node gate's refusals (each prefixed with the step that refused). A gateway's Makefile merges
// its CAN buses' DBCs with tools/dbcmerge and hands loom2v the merge, so this does the same, in
// a private scratch directory; a merge refusal is a node-build refusal too.
fn loom2v_gate(sys sysmodel.System, n sysmodel.Node, gen_path string, gen_dir string) ![]string {
	if n.buses.len > 1 && !sys.is_someip_leaf(n) {
		dbcs := gateway_dbcs(sys, n)!.map(dbc_in(gen_dir, it))
		if dbcs.len < 2 {
			dbc := if dbcs.len == 1 { dbcs[0] } else { '' }
			return prefixed('loom2v', sysmodel.loom2v_errors(gen_path, dbc))
		}
		tmp := sysmodel.private_temp_dir('sysgen_merge')!
		defer {
			os.rmdir_all(tmp) or {}
		}
		merged := os.join_path(tmp, 'merged.dbc')
		merrs := sysmodel.dbcmerge_errors(merged, dbcs)
		if merrs.len > 0 {
			return merrs
		}
		return prefixed('loom2v', sysmodel.loom2v_errors(gen_path, merged))
	}
	bus := can_bus_of(sys, n)!
	return prefixed('loom2v', sysmodel.loom2v_errors(gen_path, dbc_in(gen_dir, bus.dbc)))
}

// gateway_dbcs: the DBCs a gateway's node build merges, as system.toml names them — its CAN
// buses' in the order the node lists its buses, each file once. The gateway Makefiles restate
// this list for tools/dbcmerge; node_gate_test.v holds them to it.
fn gateway_dbcs(sys sysmodel.System, n sysmodel.Node) ![]string {
	mut dbcs := []string{}
	for bn in n.buses {
		b := sys.bus_by_name(bn) or { return error('bus "${bn}" not declared') }
		if b.kind == 'someip' || b.dbc == '' || b.dbc in dbcs {
			continue
		}
		dbcs << b.dbc
	}
	return dbcs
}

// dbc_in resolves a bus's `dbc` the way the generated file does: relative to the directory the
// generated configs live in (the system dir, or the --out tree copy_dbcs filled). '' stays ''.
fn dbc_in(gen_dir string, dbc string) string {
	if dbc == '' || os.is_abs_path(dbc) {
		return dbc
	}
	return os.join_path(gen_dir, dbc)
}

fn prefixed(step string, errs []string) []string {
	return errs.map('${step}: ${it}')
}

// can_bus_of: the bus whose DBC the loom2v precheck needs. For a someip LEAF that is its CAN
// bus, not buses[0] — which may be either, and handing over the someip bus would look for a DBC
// that a segment does not have.
fn can_bus_of(sys sysmodel.System, node sysmodel.Node) !sysmodel.Bus {
	if sys.is_someip_leaf(node) {
		for bn in node.buses {
			bus := sys.bus_by_name(bn) or { continue }
			if bus.kind != 'someip' {
				return bus
			}
		}
	}
	return node_bus(sys, node)
}

fn node_bus(sys sysmodel.System, node sysmodel.Node) !sysmodel.Bus {
	if node.buses.len == 0 {
		return error('node is on no bus')
	}
	return sys.bus_by_name(node.buses[0]) or { error('bus "${node.buses[0]}" not declared') }
}


// generate_someip_node lowers an ETH member: its endpoint and the service contract it is held
// to, then the events the system declared for it. The CAN path's shape, with the DBC's job done
// by system [[frame]]s — a someip bus has no DBC, so the event id, signal set, tx mode and E2E
// trailer are the system's to own (#245).
//
// The local bus is named `eth0` by the same convention the CAN path names its bus `can0`: the
// node's authored internals ([shell], [telemetry]) refer to it by that name, and the address
// itself rides `interface`, which is what an eth bus's interface IS.
fn generate_someip_node(sys sysmodel.System, node sysmodel.Node, bus sysmodel.Bus, view sysmodel.NodeView, sig_part SigParts, authored string) !string {
	mut b := []string{}
	b << '# GENERATED by tools/sysgen from system.toml — DO NOT EDIT.'
	b << '# Node "${node.name}": authored internals + system-owned wiring/identity.'
	b << ''
	b << someip_sections(sys, node, bus, view, sig_part)!
	b << doip_section(node)
	b << doip_route_section(sys, node)
	b << '# --- authored internals (${os.file_name(node.ecu)}) ---'
	b << authored.trim_space()
	b << ''
	return b.join('\n')
}

// someip_sections: the SOME/IP half of a node's wiring — its eth bus, the service contract and
// the events it produces or consumes. Split out of generate_someip_node because a node can be a
// member of a someip segment AND sit on a CAN bus: nodes/tester_node breathes an LED on can_net and
// hears h735_node's events on eth_net, so one generated file carries both halves (#245 step 3, leaf).
// A plain IP host (`someip = false`) has no SOME/IP half: it is an address on the segment only.
fn someip_sections(sys sysmodel.System, node sysmodel.Node, bus sysmodel.Bus, view sysmodel.NodeView, sig_part SigParts) ![]string {
	if node.ip_host() {
		return []string{}
	}
	iface := 'eth0'
	mut b := []string{}
	b << '[bus.${iface}]'
	b << 'kind      = "eth"'
	b << 'interface = "${node.endpoint}"'
	b << subnet_lines(node, 'netmask   ', 'gateway   ')
	b << 'core      = 0'
	b << ''
	// The service contract comes from the BUS (every member is held to one service+version);
	// the port is this node's own, and the peer is the other member's endpoint — which is why
	// a segment's reciprocity is checkable at all (check_someip_bus).
	b << '[someip]'
	b << 'bus     = "${iface}"'
	b << 'service = 0x${bus.service.hex()}'
	b << 'version = ${bus.version}'
	b << 'port    = ${node.port}'
	// the DEFAULT peer: the member the node's first event connects it to (on a segment of two,
	// simply the other member). An event exchanged with anybody else names its own `peer` below.
	partners := sys.someip_partners(node, bus.name)
	default_peer := if partners.len > 0 { partners[0] } else { '' }
	if peer := endpoint_of(sys, default_peer) {
		b << 'peer    = "${peer}"'
	}
	b << ''
	// produced signals, then the events carrying them; consumed signals follow, so the file
	// reads the way the CAN path's does (tx first, then rx).
	mut emitted := map[string]bool{}
	for sig in sys.signals {
		if sig.bus != bus.name || sig.producer != node.name {
			continue
		}
		part := sig_part.writer[sig.name] or { return error('signal "${sig.name}" is produced here but no FB writes it') }
		b << '[[signal]]'
		b << 'name   = "${sig.name}"'
		b << 'fields = ${fields_inline(sig.fields)}'
		b << 'from   = "${part}"'
		b << 'to     = "${iface}"'
		b << ''
		for fr in sys.frames {
			if fr.bus != bus.name || sig.name !in fr.signals || fr.name in emitted {
				continue
			}
			emitted[fr.name] = true
			b << someip_frame_lines(fr, iface, true, frame_peer(sys, node, fr, default_peer))
		}
	}
	// RX: an event is received WHOLE. Its payload layout is the offsets of all its signals, so
	// a node that reads one signal of a two-signal event still declares both — declaring only
	// the read one would either shift the offsets or leave loom2v with a frame naming a signal
	// the config never declared (self-review on #245). The unread cell simply goes unused.
	mut rx_seen := map[string]bool{}
	for name in view.fb_reads {
		sig := sys.signal_by_name(name) or { continue }
		if sig.bus != bus.name || sig.producer == node.name {
			continue
		}
		for fr in sys.frames {
			if fr.bus != bus.name || name !in fr.signals || fr.name in emitted {
				continue
			}
			emitted[fr.name] = true
			for sg in fr.signals {
				if sg in rx_seen {
					continue
				}
				rx_seen[sg] = true
				s2 := sys.signal_by_name(sg) or { continue }
				part := sig_part.reader[sg] or { 'app' }
				// received through E2E: the bridge's receive status and lost count ride along (loom2v
				// requires both, so an E2E timeout never reaches the FB as a healthy-looking zero and
				// a skipped sequence reaches it at all); neither is ever on the wire
				mut rx_fields := s2.fields.clone()
				if fr.has_e2e {
					// and the E2E count of frames the sequence showed missing (REQ-E2E-002's
					// skipped-sequence report: a `lost` verdict otherwise reads as plain ok)
					rx_fields['status'] = 'RxStatus'
					rx_fields['lost'] = 'u32'
				}
				b << '[[signal]]'
				b << 'name   = "${s2.name}"'
				b << 'fields = ${fields_inline(rx_fields)}'
				b << 'from   = "${iface}"'
				b << 'to     = "${part}"'
				b << ''
			}
			// RX side: no `tx`. The mode belongs to the PRODUCER — declared on a receiving
			// node it would never publish, and loom2v refuses it for exactly that reason.
			b << someip_frame_lines(fr, iface, false, frame_peer(sys, node, fr, default_peer))
		}
	}
	return b
}

// someip_frame_lines: one service event, as loom2v reads it. Every nested table here is written
// INLINE on one line ({ ... }), so the vlang/v#27684 dropped-key trap — a comment inside a
// nested table — cannot arise, and no trailing-comment guard is needed.
fn someip_frame_lines(fr sysmodel.SysFrame, iface string, tx bool, peer string) []string {
	mut b := []string{}
	b << '[[frame]]'
	b << 'name    = "${fr.name}"'
	b << 'bus     = "${iface}"'
	b << 'id      = 0x${fr.id.hex().to_upper()}'
	if fr.has_group {
		b << 'group   = "${fr.group}"' // where it goes (tx), what the node joins (rx)
	}
	if peer != '' {
		// where this event goes (tx) or the only source it is accepted from (rx), when that is
		// not the node's default [someip].peer
		b << 'peer    = "${peer}"'
	}
	mut q := []string{}
	for sg in fr.signals {
		q << '"${sg}"'
	}
	b << 'signals = [${q.join(', ')}]'
	// PRESENCE, not a non-empty mode: `tx = { cycle_ms = 300 }` is valid shorthand, and gating
	// on the mode string dropped the whole table — the node then ran on loom2v's 100 ms default
	// instead of the declared 300, silently (codex on #245). Every supplied key is carried
	// through, so an invalid one is rejected downstream rather than defaulted away.
	if tx && fr.has_tx {
		mut parts := []string{}
		if fr.tx_mode != '' {
			parts << 'mode = "${fr.tx_mode}"'
		}
		if fr.has_cycle_ms {
			parts << 'cycle_ms = ${fr.cycle_ms}'
		}
		if fr.has_min_delay_ms {
			parts << 'min_delay_ms = ${fr.min_delay_ms}'
		}
		b << 'tx      = { ${parts.join(', ')} }'
	}
	if fr.has_e2e {
		// the sender-loss timeout is the RECEIVER's (REQ-E2E-002): loom2v refuses it on a sent frame
		tmo := if !tx && fr.has_e2e_timeout { ', timeout_ms = ${fr.e2e_timeout_raw}' } else { '' }
		b << 'e2e     = { data_id = 0x${fr.e2e_data_id.hex().to_upper()}, counter_pos = ${fr.e2e_counter}, crc_pos = ${fr.e2e_crc}${tmo} }'
	}
	b << ''
	return b
}

// endpoint_of: a node's "<address>:<port>" endpoint, by name — none for a node that is not
// declared or has no endpoint (check_someip_segment refuses both on a lowered segment).
fn endpoint_of(sys sysmodel.System, name string) ?string {
	for n in sys.nodes {
		if n.name == name && n.has_endpoint {
			return '${n.endpoint}:${n.port}'
		}
	}
	return none
}

// frame_peer: the event's own `peer` — its partner's endpoint — when that partner is not the
// node's default peer; '' when it is (so a segment of two lowers exactly as it always has), and for
// an event the node sends to a group.
fn frame_peer(sys sysmodel.System, node sysmodel.Node, fr sysmodel.SysFrame, default_peer string) string {
	if fr.has_group && sys.someip_event_producer(fr) == node.name {
		return ''
	}
	partners := sys.someip_event_partners(node, fr)
	if partners.len != 1 || partners[0] == default_peer {
		return ''
	}
	return endpoint_of(sys, partners[0]) or { '' }
}

// subnet_lines: the endpoint's `netmask` and `gateway`, beside its address wherever the address is
// lowered (an eth [bus.*]'s interface, [doip]'s address) — only what system.toml configures, so a
// node without them generates, and builds, exactly as before (the defaults are driver/eth's)
fn subnet_lines(node sysmodel.Node, mask_key string, gw_key string) []string {
	mut b := []string{}
	if nm := node.endpoint_netmask {
		// a segment subnet's mask is lowered only where an image brings the network up; a host
		// member binds on the host's own network
		if !node.netmask_from_subnet || node.view.is_threadx {
			b << '${mask_key}= "${nm}"'
		}
	}
	if gw := node.endpoint_gateway {
		b << '${gw_key}= "${gw}"'
	}
	return b
}

// lower_isotp: a node's authored internals with its diag allocation lowered into its [isotp] when
// that states no ids (sysmodel lower_diag marked it `lowered`) — the keys the allocation states,
// written under the table's header: req / rsp as rx_id / tx_id with `ext` where 29-bit, or normal
// fixed addressing's addressing / sa / ta / functional_ta (REQ-TOPO-014); a functional_id and an
// ext the [isotp] states beside the allocation stay as authored. The text is unchanged
// for every other node. The authored [isotp] keeps its other keys (bus, bs, max_message, ...): the
// table is the node's, and a generated one beside it would be a second table of one name.
fn lower_isotp(node sysmodel.Node, authored string) !string {
	if node.view.isotp_conns.len != 1 || !node.view.isotp_conns[0].lowered {
		return authored
	}
	d := node.diag
	mut keys := ['# lowered by sysgen from the node\'s diag in system.toml (REQ-TOPO-014)']
	if d.fixed {
		keys << 'addressing = "normal_fixed"'
		keys << 'sa = 0x${d.sa.hex().to_upper()}'
		keys << 'ta = 0x${d.ta.hex().to_upper()}'
		if d.functional != 0 {
			keys << 'functional_ta = 0x${d.functional_ta.hex().to_upper()}'
		}
	} else {
		keys << 'rx_id = 0x${d.req.hex().to_upper()}'
		keys << 'tx_id = 0x${d.rsp.hex().to_upper()}'
		// an ext the [isotp] states is kept as authored (syscheck holds it to the allocation's
		// format), as its functional_id is: a key written twice is a TOML error
		if d.ext && !node.view.isotp_conns[0].ext_stated {
			keys << 'ext = true'
		}
	}
	mut lines := authored.split('\n')
	for i, l in lines {
		// the table's header, however spaced and commented
		if l.all_before('#').replace(' ', '').replace('\t', '').trim_space() == '[isotp]' {
			lines.insert(i + 1, keys)
			return lines.join('\n')
		}
	}
	return error('node "${node.name}": its [isotp] states no ids, and sysgen lowers its diag allocation under an `[isotp]` table header, which its ecu.toml does not have — write [isotp] as a table, or state its ids')
}

// doip_route_section: a DoIP gateway's routes (REQ-NET-019), lowered from its doip `routes` — one
// [[doip.route]] per routed node: its diag `logical`, the gateway's interface on the CAN bus the
// two share, the node's diag request id (what the gateway sends on) and response id (what it
// receives on). syscheck has judged them (check_doip_routes); a route it would refuse is left out.
fn doip_route_section(sys sysmodel.System, node sysmodel.Node) []string {
	if !node.has_doip || node.doip_routes.len == 0 {
		return []string{}
	}
	mut b := []string{}
	for name in node.doip_routes {
		t := sys.node_by_name(name) or { continue }
		bus := sys.routed_bus(node, t) or { continue }
		b << '[[doip.route]] # GENERATED — ${name}, behind this gateway on ${bus.name}'
		b << 'node    = "${name}"'
		b << 'logical = 0x${t.diag.logical.hex().to_upper()}'
		b << 'bus     = "${sysmodel.local_can_iface(node, bus)}"'
		// the node's ids in its format: diag req / rsp are the derived 29-bit ids of a node on normal
		// fixed addressing, so the route carries numbers and `ext` (REQ-NET-021)
		b << 'tx_id   = 0x${t.diag.req.hex().to_upper()}'
		b << 'rx_id   = 0x${t.diag.rsp.hex().to_upper()}'
		if t.diag.ext {
			b << 'ext     = true'
		}
		// the longest request the gateway forwards: the node's own maximum (written only when it is
		// not the default the key takes absent)
		if t.view.isotp_conns.len == 1 && t.view.isotp_conns[0].max_len() != isotp.default_message {
			b << 'max_message = ${t.view.isotp_conns[0].max_len()}'
		}
		// the frame length the gateway sends to it with: the node's own (written only when not 8;
		// loom2v refuses one above 8 on a route bus that is not CAN-FD)
		if t.view.isotp_conns.len == 1 && t.view.isotp_conns[0].dl() != 8 {
			b << 'tx_dl = ${t.view.isotp_conns[0].dl()}'
		}
		b << ''
	}
	return b
}

// doip_section: the node's [doip], lowered from its `doip` and its endpoint — one address per
// node, declared once in system.toml (check_doip has refused every shape this cannot carry).
fn doip_section(node sysmodel.Node) []string {
	if !node.has_doip {
		return []string{}
	}
	mut b := []string{}
	b << '[doip]'
	b << 'address         = "${node.endpoint}"'
	b << subnet_lines(node, 'netmask         ', 'gateway         ')
	b << 'logical_address = 0x${node.doip_logical.hex().to_upper()}'
	if node.has_doip_functional {
		b << 'functional_address = 0x${node.doip_functional.hex().to_upper()}'
	}
	// the transport policy, one-to-one under the same names (what is absent takes the default)
	b << node.doip_policy.lines()
	b << ''
	return b
}
