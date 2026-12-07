// sysmodel/telem — comm-module frame ownership (REQ-TOPO-002). A node's generated
// runtime transmits several REAL CAN frames whose ids live in module blocks, not
// in a [[frame]] the per-bus single-writer check sees: [telemetry] CpuLoad +
// detail, the [trace] TraceModule record + command response, and the [shell]
// response. Two nodes emitting the same id on one bus are an unowned multi-writer;
// an id equal to a DBC application frame or an NM alive id aliases two frames on
// the wire. These use the EFFECTIVE ids loom2v emits (an omitted [telemetry].id
// defaults to 0 and CpuLoad is ALWAYS sent; trace record/rsp default 0x7e5/0x7e3;
// shell out defaults 0x7f1) — and loom2v spawns telemetry/trace on the HOST target
// too, so this is NOT restricted to threadx.
module sysmodel

import os
import tools.candb
import tools.ecumodel

// ModuleFrame — one generated comm-module CAN frame: the bus interface it rides,
// a human label, its effective CAN id, whether the id came from a DBC-NAME binding
// (a bound endpoint IS that DBC frame, so it must not be flagged as aliasing an
// unrelated application frame), and the binding name if it FAILED to resolve
// (loom2v fails generation for a name with no matching DBC message).
struct ModuleFrame {
	iface      string
	label      string
	id         u32
	bound      bool
	unresolved string // the binding name if it named a DBC message that doesn't exist
	ext        bool   // a 29-bit id (a diagnostic connection's; every other module frame is 11-bit)
}

// resolve_binding maps a module id binding to its CAN id: a name resolves against
// the bus DBC — snake()-normalized the way loom2v matches (record = "trace_record"
// hits a DBC message "TraceRecord") — a numeric passes through. Returns (id, ok);
// ok = false only when a NAME was given but no DBC message matched.
fn resolve_binding(dbs map[string]candb.Database, busname string, id u32, name string) (u32, bool) {
	if name == '' {
		return id, true
	}
	if db := dbs[busname] {
		for m in db.messages {
			if snake(m.name) == snake(name) {
				return m.id, true
			}
		}
	}
	return id, false
}

// module_frame builds a ModuleFrame, resolving an optional DBC-name binding against the DBC of
// the bus node `n` names `iface` (node_can_bus) and flagging an unresolved name (loom2v would fail
// generation on it).
fn module_frame(dbs map[string]candb.Database, s System, n Node, iface string, label string, id u32, name string) ModuleFrame {
	bus := if b := node_can_bus(s, n, iface) { b.name } else { tbus_name(s, iface) }
	rid, ok := resolve_binding(dbs, bus, id, name)
	return ModuleFrame{iface, label, rid, name != '', if name != '' && !ok { name } else { '' }, false}
}

// module_frames returns every comm-module tx frame a node emits, each tagged with
// the bus interface it rides — its diagnostic answers included (its [isotp], else its diag
// allocation). Telemetry + trace run on the host target too; shell
// is the threadx comm thread only. Trace rides [trace].bus (else the telemetry bus).
// trace_generated reports whether loom2v actually emits the trace module for a
// node: always for a threadx target, and for a HOST target only in the
// single-partition shape with no COM bridge (trace_host). A multi-partition or
// bus-facing host node with [trace] enabled no longer builds without trace — since
// #191 loom2v REJECTS it — so such a node reaches here only with [trace] off.
// effective_comm_thread: does this node actually get a comm thread at RUNTIME? A
// DISSOLVED node's partial has no bus signals, so parse_node_view leaves
// comm_thread_on = false — but sysgen adds its produced/consumed/route wiring, so a
// threadx node that is external (produces/consumes a system signal OR gateways a
// route) does get one. The reservation scans must see those trace/shell rx ids.
fn effective_comm_thread(n Node, s System) bool {
	return n.view.comm_thread_on || (n.view.is_threadx && node_has_external(s, n))
}

fn trace_generated(n Node, s System) bool {
	if !n.view.trace_on {
		return false
	}
	if n.view.is_threadx {
		// threadx trace runs inside the comm thread (trace_module_init / rx arms /
		// trace_produce_drain are emitted only under comm_thread_on) — a bridgeless
		// threadx node has no comm thread, so no trace frame reaches the wire.
		return effective_comm_thread(n, s)
	}
	// The SAME policy loom2v applies (ecumodel.trace_shape_blocker) rather than a second copy of
	// it: this used to restate the conditions inline, which is how it came to omit the eth trace
	// bus and to claim loom2v "warns and builds WITHOUT trace" — as of #191 loom2v REJECTS an
	// enabled [trace] on a shape it cannot generate, so a node reaching here either gets trace or
	// fails generation. Zero partitions also gets no trace.
	return ecumodel.trace_shape_blocker(ecumodel.TraceShape{
		baremetal:       n.view.is_baremetal
		partition_count: n.view.partition_count
		// KNOWN GAP: the node view carries `trace_bus` as an interface name but no node-local bus
		// KIND, so syscheck cannot yet see an eth trace bus that loom2v would reject. Plumbing the
		// kind through parse_node_view is a separate change; leaving it false keeps syscheck
		// permissive (it never passes a node loom2v would reject for a DIFFERENT reason).
		trace_bus_eth:   false
		has_bridge:      node_has_bus_signal(n) || n.view.has_isotp || n.view.has_route
		// The two the view DOES carry: a node whose trace would be two lanes (P3a's two
		// partitions, or a bridged single one) with no dump_fc is rejected by loom2v, so
		// syscheck must not reserve ids for a runner that will not exist.
		multi_lane:      n.view.partition_count == 2 || (n.view.partition_count == 1
			&& (node_has_bus_signal(n) || n.view.has_isotp || n.view.has_route))
		dump_fc_bound:   n.view.trace_dump_fc_bound
		level:           n.view.trace_level
		off_telem_bus:   !n.view.has_telemetry || n.view.telem_bus == ''
			|| (if n.view.trace_bus != '' { n.view.trace_bus } else { n.view.telem_bus }) != n.view.telem_bus
		push_ms_set:     n.view.trace_push_ms_set
		// STILL A GAP for the rest of the P3b fields: the view has no per-bus signal map or core
		// map, so which bus the bridge rides and whose core it shares are unknowable here — left
		// at their zero values, which is the permissive direction: a bridged node loom2v would
		// reject for one of THOSE reasons still reads as traced, and its ids stay reserved
		// rather than colliding silently.
	}) == ''
}

// is_trace_host reports the HOST trace-runner shapes: loom2v's emit_run_trace_host sends only
// the inline CpuLoad frame and never emits the LoadDetail frame, so a trace-host node's
// telemetry detail_id is NOT on the wire. A traced BARE-METAL node is not one: its superloop
// keeps its own run(), LoadDetail included (P3c-0).
fn is_trace_host(n Node, s System) bool {
	return !n.view.is_threadx && !n.view.is_baremetal && trace_generated(n, s)
}

fn module_frames(n Node, s System, dbs map[string]candb.Database) []ModuleFrame {
	mut out := []ModuleFrame{}
	// [telemetry]: CpuLoad is always sent (effective id, 0 if omitted); detail only
	// when detail_id != 0. (No DBC-name binding — always a numeric/default id.)
	if n.view.has_telemetry && n.view.telem_bus != '' {
		out << ModuleFrame{n.view.telem_bus, 'telemetry id', n.view.telem_id, false, '', false}
		// the host trace runner sends inline CpuLoad only — never the detail frame.
		if n.view.telem_detail_id != 0 && !is_trace_host(n, s) {
			out << ModuleFrame{n.view.telem_bus, 'telemetry detail_id', n.view.telem_detail_id, false, '', false}
		}
	}
	// [trace]: the TraceModule transmits the record stream AND command responses,
	// on [trace].bus (else the telemetry bus) — only when loom2v actually emits it.
	if trace_generated(n, s) {
		tbus := if n.view.trace_bus != '' { n.view.trace_bus } else { n.view.telem_bus }
		if tbus != '' {
			out << module_frame(dbs, s, n, tbus, 'trace record id', n.view.trace_record_id,
				n.view.trace_record_name)
			out << module_frame(dbs, s, n, tbus, 'trace rsp id', n.view.trace_rsp_id,
				n.view.trace_rsp_name)
		}
	}
	// [shell]: the threadx comm thread transmits shell.out responses on the comm
	// (telemetry) channel.
	if effective_comm_thread(n, s) && n.view.shell_on && n.view.telem_bus != '' {
		out << module_frame(dbs, s, n, n.view.telem_bus, 'shell out id', n.view.shell_out_id,
			n.view.shell_out_name)
	}
	// its diagnostic answers
	out << diag_frames(n, s, false)
	return out
}

// module_rx_frames returns the RECEIVE endpoint ids a node's runtime listens on
// (trace cmd + dump_fc, shell in + fc, its diagnostic requests: its [isotp], else its diag
// allocation). Another node TRANSMITTING at one of these
// ids would drive this node's module state, so they are reserved on the bus.
fn module_rx_frames(n Node, s System, dbs map[string]candb.Database) []ModuleFrame {
	mut out := []ModuleFrame{}
	if trace_generated(n, s) {
		tbus := if n.view.trace_bus != '' { n.view.trace_bus } else { n.view.telem_bus }
		if tbus != '' {
			out << module_frame(dbs, s, n, tbus, 'trace cmd (rx) id', n.view.trace_cmd_id,
				n.view.trace_cmd_name)
			// dump_fc receives ONLY when explicitly bound (loom2v emits its rx arm
			// under dump_fc_bound) — otherwise there is no receiver to reserve.
			if n.view.trace_dump_fc_bound {
				out << module_frame(dbs, s, n, tbus, 'trace dump_fc (rx) id', n.view.trace_dump_fc_id,
					n.view.trace_dump_fc_name)
			}
		}
	}
	if effective_comm_thread(n, s) && n.view.shell_on && n.view.telem_bus != '' {
		out << module_frame(dbs, s, n, n.view.telem_bus, 'shell in (rx) id', n.view.shell_in_id,
			n.view.shell_in_name)
		out << module_frame(dbs, s, n, n.view.telem_bus, 'shell fc (rx) id', n.view.shell_fc_id,
			n.view.shell_fc_name)
	}
	// its diagnostic requests
	out << diag_frames(n, s, true)
	return out
}

// diag_frames: a node's diagnostic frames on its diagnostic bus, each in its format — received
// (`rx`): its physical requests and its functional ones (reserved against transmitters, while
// several servers listening on a functional id is what functional addressing is for);
// transmitted: its answers. From its [isotp] (each connection on the bus it names), else from its
// diag allocation, so every check of a node's frames holds a diag-only node's ids to the other
// frames on its bus as a connection's are (REQ-TOPO-002). A node with an [isotp] is covered by
// its connection's frames, which REQ-TOPO-014 holds to the allocation; an allocation whose bus
// cannot be told (several CAN buses) is skipped.
fn diag_frames(n Node, s System, rx bool) []ModuleFrame {
	mut out := []ModuleFrame{}
	for c in n.view.isotp_conns {
		if c.iface == '' {
			continue
		}
		if !rx {
			out << ModuleFrame{c.iface, 'isotp tx id', c.tx_id, false, '', c.ext}
			continue
		}
		out << ModuleFrame{c.iface, 'isotp rx (rx) id', c.rx_id, false, '', c.ext}
		if c.functional_id != 0 {
			out << ModuleFrame{c.iface, 'isotp functional (rx) id', c.functional_id, false, '', c.ext}
		}
	}
	if n.view.isotp_conns.len > 0 || (n.diag.req == 0 && n.diag.rsp == 0) {
		return out
	}
	bus := s.diag_bus(n) or { return out }
	if bus.interface == '' {
		return out // a frame is placed on its bus by interface
	}
	if !rx {
		out << ModuleFrame{bus.interface, 'diag rsp id', n.diag.rsp, false, '', n.diag.ext}
		return out
	}
	out << ModuleFrame{bus.interface, 'diag req (rx) id', n.diag.req, false, '', n.diag.ext}
	if n.diag.functional != 0 {
		out << ModuleFrame{bus.interface, 'diag functional (rx) id', n.diag.functional, false, '', n.diag.ext}
	}
	return out
}

// frame_key: a frame on a bus as an identity — the bus, the id and its format
fn frame_key(bus string, id u32, ext bool) string {
	return '${bus}#${id}#${ext}'
}

// check_bus_dbcs: every DECLARED bus DBC must parse. loom2v loads a DBC lazily
// (only when a feature needs it), so a system with a missing/malformed DBC can
// otherwise pass syscheck when its nodes happen not to touch it — accepting a bus
// whose advertised contract cannot be read (REQ-TOPO-003).
fn check_bus_dbcs(s System) []Issue {
	mut issues := []Issue{}
	for bus in s.buses {
		if bus.dbc == '' {
			continue
		}
		path := if os.is_abs_path(bus.dbc) { bus.dbc } else { os.join_path(s.dir, bus.dbc) }
		candb.load_dbc_file(path) or {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'bus "${bus.name}": cannot load declared DBC "${bus.dbc}": ${err}'
			}
		}
	}
	return issues
}

// message_of_signal returns the DBC message that carries a signal (SG_) — its
// name and on-wire CAN id/format — or none if the signal is in no message.
fn message_of_signal(db candb.Database, signame string) ?candb.Message {
	for m in db.messages {
		for sg in m.signals {
			if sg.name == signame {
				return m
			}
		}
	}
	return none
}

// ProducedFrame — a DBC frame a node transmits, on the system bus it rides
struct ProducedFrame {
	bus string // the system bus name
	msg candb.Message
}

// produced_frames: the DBC frames node `n` transmits, once each — by its own [[signal]] endpoints
// (a composed node's `to = <bus>`) and by system.toml's signals naming it their producer (a
// dissolved node, whose partial authors no wiring: the signal names its bus and its frame).
// Every check of what a node transmits asks this, so a dissolved system's productions are seen
// as a composed one's are.
fn produced_frames(s System, n Node, dbs map[string]candb.Database) []ProducedFrame {
	mut out := []ProducedFrame{}
	mut seen := map[string]bool{}
	for iface, sigs in n.view.produces {
		bus := node_can_bus(s, n, iface) or { continue }
		db := dbs[bus.name] or { continue }
		for sig in sigs {
			m := message_of_signal(db, sig) or { continue }
			key := frame_key(bus.name, m.id, m.ext)
			if key !in seen {
				seen[key] = true
				out << ProducedFrame{bus.name, m}
			}
		}
	}
	for sig in s.signals {
		if sig.producer != n.name || sig.frame == '' {
			continue
		}
		db := dbs[sig.bus] or { continue }
		for m in db.messages {
			if m.name == sig.frame {
				key := frame_key(sig.bus, m.id, m.ext)
				if key !in seen {
					seen[key] = true
					out << ProducedFrame{sig.bus, m}
				}
				break
			}
		}
	}
	return out
}

// received_frames: the DBC frames a node of the system receives, by key, each with a phrase naming
// who — a node's own consumed [[signal]] endpoints, system.toml's signals an FB of a node on their
// bus reads, and the source frame a gateway's signal or frame route takes off its bus
fn received_frames(s System, dbs map[string]candb.Database) map[string]string {
	mut out := map[string]string{}
	for n in s.nodes {
		for iface, sigs in n.view.consumes {
			bus := node_can_bus(s, n, iface) or { continue }
			db := dbs[bus.name] or { continue }
			for sig in sigs {
				m := message_of_signal(db, sig) or { continue }
				key := frame_key(bus.name, m.id, m.ext)
				if key !in out {
					out[key] = '"${n.name}"'
				}
			}
		}
		for sig in s.signals {
			if sig.frame == '' || sig.name !in n.view.fb_reads || sig.bus !in n.buses {
				continue
			}
			db := dbs[sig.bus] or { continue }
			m := db.messages.filter(it.name == sig.frame)
			if m.len > 0 {
				key := frame_key(sig.bus, m[0].id, m[0].ext)
				if key !in out {
					out[key] = '"${n.name}"'
				}
			}
		}
	}
	for r in s.routes {
		db := dbs[r.from] or { continue }
		m := if r.signal != '' {
			message_of_signal(db, r.signal) or { continue }
		} else {
			ms := db.messages.filter(it.name == r.frame)
			if ms.len == 0 {
				continue
			}
			ms[0]
		}
		key := frame_key(r.from, m.id, m.ext)
		if key !in out {
			out[key] = 'gateway "${r.gateway}"'
		}
	}
	return out
}

// route_sent_frames: the frames a gateway transmits by a route, by key — a signal or frame route's
// destination frame, and a DoIP route's requests on the routed node's request id (check_route_ids
// and check_telemetry_frames hold each to the ids it lands on)
fn route_sent_frames(s System, dbs map[string]candb.Database) map[string]bool {
	mut out := map[string]bool{}
	for r in s.routes {
		if r.to == '' {
			continue
		}
		db := dbs[r.to] or { continue }
		if r.signal != '' {
			m := message_of_signal(db, r.signal) or { continue }
			out[frame_key(r.to, m.id, m.ext)] = true
		} else {
			for m in db.messages {
				if m.name == r.frame {
					out[frame_key(r.to, m.id, m.ext)] = true
					break
				}
			}
		}
	}
	for gw in s.nodes {
		for name in gw.doip_routes {
			t := s.node_by_name(name) or { continue }
			bus := s.routed_bus(gw, t) or { continue }
			if t.diag.req != 0 || t.diag.rsp != 0 {
				out[frame_key(bus.name, t.diag.req, t.diag.ext)] = true
			}
		}
		for r in gw.view.doip_routes {
			bus := node_can_bus(s, gw, r.bus) or { continue }
			out[frame_key(bus.name, r.tx_id, r.ext)] = true
		}
	}
	return out
}

// check_frame_single_writer: each CAN frame on a bus has exactly one transmitting
// node. loom2v emits a frame only when a node PRODUCES a signal that maps to it
// (`tx_by_msg`), NOT merely because a [[frame]] tx-policy block names it — so
// ownership is derived from each node's actual `to = <bus>` signals resolved to
// their DBC messages. Keyed by on-wire CAN ID + format (candb accepts duplicate
// BO_ ids, and two differently-named messages at one id are the SAME wire frame)
// (REQ-TOPO-001).
fn check_frame_single_writer(s System) []Issue {
	mut issues := []Issue{}
	for bus in s.buses {
		if bus.dbc == '' {
			continue // no DBC -> can't resolve signals to messages
		}
		path := if os.is_abs_path(bus.dbc) { bus.dbc } else { os.join_path(s.dir, bus.dbc) }
		db := candb.load_dbc_file(path) or { continue }
		mut owners := map[string][]string{} // "<id>:<ext>" -> distinct node names
		mut label := map[string]string{} // key -> a readable frame name for the message
		for n in s.nodes {
			if bus.name !in n.buses {
				continue
			}
			mut seen := map[string]bool{} // one frame per node even if it writes >1 SG
			for sig in n.view.produces[bus.interface] {
				m := message_of_signal(db, sig) or { continue }
				key := '${m.id}:${m.ext}'
				label[key] = m.name
				if key in seen {
					continue
				}
				seen[key] = true
				owners[key] << n.name
			}
		}
		for key, nodes in owners {
			if nodes.len > 1 {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-001'
					msg:      'bus "${bus.name}": frame "${label[key]}" (CAN id ${key}) transmitted by ${nodes.len} nodes (${nodes.join(', ')}) — one frame owner per bus'
				}
			}
		}
	}
	return issues
}

// tbus_name maps a bus INTERFACE to its system bus name (for the DBC map), or
// returns the interface unchanged when no system bus declares it.
fn tbus_name(s System, iface string) string {
	if b := s.bus_by_interface(iface) {
		return b.name
	}
	return iface
}

// bus_dbcs: each bus's DBC that loads, by bus name (load errors are check_bus_dbcs' to report)
fn bus_dbcs(s System) map[string]candb.Database {
	mut dbs := map[string]candb.Database{}
	for bus in s.buses {
		if bus.dbc == '' {
			continue
		}
		path := if os.is_abs_path(bus.dbc) { bus.dbc } else { os.join_path(s.dir, bus.dbc) }
		dbs[bus.name] = candb.load_dbc_file(path) or { continue }
	}
	return dbs
}

// node_can_bus: the system CAN bus a node's own config names `iface` — by local_can_iface (a node
// on one bus calls it can0, whatever the system calls it), or by the bus's interface. Every frame
// of a node is placed on its bus by this rule, never by the interface alone: that put a
// single-bus node's can0 frames on whichever system bus is can0, the node not on it.
fn node_can_bus(s System, n Node, iface string) ?Bus {
	for name in n.buses {
		bus := s.bus_by_name(name) or { continue }
		if bus.kind == 'can' && (local_can_iface(n, bus) == iface || bus.interface == iface) {
			return bus
		}
	}
	return none
}

// on_nm_bus: system bus `bus` is node `n`'s NM bus, both placed by node_can_bus
fn on_nm_bus(s System, n Node, bus Bus) bool {
	nb := node_can_bus(s, n, n.view.nm_bus) or { return false }
	return nb.name == bus.name
}

// RouteTx — a DoIP gateway's route as a transmitter: it sends the routed node's requests on `id`,
// in its format (`ext`: 29-bit, REQ-NET-021)
struct RouteTx {
	gw     string
	target string
	bus    string // the system bus
	id     u32
	ext    bool
}

// serves_on: node `t` has an [isotp] on system bus `bus` that listens on `rx` and answers on `tx`,
// both in the format `ext` says
fn serves_on(s System, t Node, bus string, rx u32, tx u32, ext bool) bool {
	for c in t.view.isotp_conns {
		b := node_can_bus(s, t, c.iface) or { continue }
		if b.name == bus && c.rx_id == rx && c.tx_id == tx && c.ext == ext {
			return true
		}
	}
	return false
}

// check_route_ids: a DoIP gateway sends a routed node's requests on that node's request id
// (REQ-NET-019) — a transmitter module_frames does not list, so check_telemetry_frames never sees
// it. Any OTHER node that receives that id on the routed bus (an [isotp] rx or functional id, a
// trace or shell receive id) would take the routed requests as its own: a routed 10 03 would
// change its session too. Only the routed node listens on it. The routes are the system's doip
// `routes` in a dissolved system (check_doip_routes holds them to the node's diag and [isotp]) and
// the gateways' own [[doip.route]] in a composed one — held here to the node they name: an
// [isotp] of it on that bus that listens on tx_id and answers on rx_id, or every routed request
// goes unanswered.
fn check_route_ids(s System) []Issue {
	mut issues := []Issue{}
	mut routes := []RouteTx{}
	// routed node -> the gateway routing to it: one gateway per node, or two testers' requests
	// interleave on its one ISO-TP connection (check_doip_routes holds the system's routes to it)
	mut routed_by := map[string]string{}
	// every entity's and routed node's logical address -> the node it names: an authored route's
	// is held to it as a system's route is (check_doip_routes)
	mut logical_of := map[u32]string{}
	for n in s.nodes {
		if n.has_doip && n.has_doip_logical && n.doip_logical_int {
			logical_of[n.doip_logical] = n.name
		}
		if n.view.has_doip_logical && n.view.doip_logical !in logical_of {
			logical_of[n.view.doip_logical] = n.name
		}
	}
	for gw in s.nodes {
		for name in gw.doip_routes {
			if name !in routed_by {
				routed_by[name] = gw.name
			}
			t := s.node_by_name(name) or { continue }
			if t.diag.has_logical && t.diag.logical_int && t.diag.logical !in logical_of {
				logical_of[t.diag.logical] = t.name
			}
		}
	}
	for gw in s.nodes {
		for name in gw.doip_routes {
			t := s.node_by_name(name) or { continue } // check_doip_routes reports it
			bus := s.routed_bus(gw, t) or { continue }
			if t.diag.req == 0 && t.diag.rsp == 0 {
				continue // no diag allocation (check_doip_routes); CAN id 0 alone is an id like any
			}
			routes << RouteTx{gw.name, t.name, bus.name, t.diag.req, t.diag.ext}
		}
		mut authored := []string{} // this gateway's [[doip.route]] targets so far
		for r in gw.view.doip_routes {
			where := 'node "${gw.name}": its [[doip.route]] to "${r.node}"'
			bus := node_can_bus(s, gw, r.bus) or { continue } // the node gate checks its own buses
			t := s.node_by_name(r.node) or {
				issues << Issue{
					severity: .error
					req:      'REQ-NET-019'
					msg:      '${where} names no node of this system — the system tells the routed node from the others that must not listen on its request id by that name'
				}
				continue
			}
			if t.name in authored {
				issues << Issue{
					severity: .error
					req:      'REQ-NET-019'
					msg:      '${where} is listed twice'
				}
				continue
			}
			authored << t.name
			if prev := routed_by[t.name] {
				if prev != gw.name {
					issues << Issue{
						severity: .error
						req:      'REQ-NET-019'
						msg:      '${where}: "${prev}" routes to it already — one gateway per node, or two testers\' requests interleave on its one ISO-TP connection'
					}
					continue
				}
			}
			routed_by[t.name] = gw.name
			if t.has_doip || t.view.has_doip {
				issues << Issue{
					severity: .error
					req:      'REQ-NET-019'
					msg:      '${where}: it is a DoIP entity itself — a tester reaches it at its own endpoint'
				}
				continue
			}
			if r.has_logical {
				if prev := logical_of[r.logical] {
					if prev != t.name {
						issues << Issue{
							severity: .error
							req:      'REQ-TOPO-002'
							msg:      '${where}: logical address 0x${r.logical.hex()} is "${prev}"\'s too — a tester routes by it, so it names one node'
						}
					}
				} else {
					logical_of[r.logical] = t.name
				}
			}
			if !serves_on(s, t, bus.name, r.tx_id, r.rx_id, r.ext) {
				issues << Issue{
					severity: .error
					req:      'REQ-NET-021'
					msg:      '${where} sends on ${id_text(r.tx_id, r.ext)} and listens on ${id_text(r.rx_id,
						r.ext)} on bus "${bus.name}", but no [isotp] of "${t.name}" there listens and answers on those ids in that format — every routed request would go unanswered'
				}
			}
			// what the route carries of the node's [isotp] must be the node's own: the gateway
			// forwards a request up to the route's max_message, or a longer request is refused by
			// the node with FC.OVFLW and the tester left unanswered (REQ-CAN-TP-023); it sends at the
			// route's tx_dl, which the node's TX_DL is (REQ-CAN-TP-026)
			for c in t.view.isotp_conns {
				if c.rx_id != r.tx_id || c.tx_id != r.rx_id || c.ext != r.ext {
					continue
				}
				if c.max_len() != r.max_len() {
					issues << Issue{
						severity: .error
						req:      'REQ-CAN-TP-023'
						msg:      '${where}: its max_message is ${r.max_len()}, but "${t.name}"\'s [isotp] max_message is ${c.max_len()} — the gateway refuses a routed request by the route\'s maximum, so it must be the node\'s'
					}
				}
				if c.dl() != r.dl() {
					issues << Issue{
						severity: .error
						req:      'REQ-CAN-TP-026'
						msg:      '${where}: its tx_dl is ${r.dl()}, but "${t.name}"\'s [isotp] tx_dl is ${c.dl()} — the gateway sends to it at the route\'s frame length, which must be the node\'s'
					}
				}
			}
			routes << RouteTx{gw.name, t.name, bus.name, r.tx_id, r.ext}
		}
	}
	if routes.len == 0 {
		return issues // no gateway routes: no DBC to read
	}
	dbs := bus_dbcs(s)
	for rt in routes {
		for n in s.nodes {
			if n.name == rt.target || rt.bus !in n.buses {
				continue
			}
			for f in module_rx_frames(n, s, dbs) {
				b := node_can_bus(s, n, f.iface) or { continue }
				if b.name == rt.bus && f.id == rt.id && f.ext == rt.ext {
					issues << Issue{
						severity: .error
						req:      'REQ-NET-019'
						msg:      'node "${rt.gw}": doip route to "${rt.target}" sends its requests on ${id_text(f.id,
							f.ext)} on bus "${rt.bus}", which is also the ${f.label} of "${n.name}" — it would take the routed requests as its own'
					}
				}
			}
		}
		// the gateway is the one transmitter of the request id on that bus: an application frame of
		// that id would contend for it, and reach the target as a request (another module's
		// transmission there lands on the target's [isotp] rx id, which check_telemetry_frames and
		// check_identity_alloc already refuse)
		if db := dbs[rt.bus] {
			// the frame that IS this id in this format: no J1939 PGN match (0x18DA.... ids share one)
			if m := db.frame_exact(rt.id, rt.ext) {
				issues << Issue{
					severity: .error
					req:      'REQ-NET-019'
					msg:      'node "${rt.gw}": doip route to "${rt.target}" sends its requests on ${id_text(rt.id,
						rt.ext)} on bus "${rt.bus}", which is DBC application frame "${m.name}" there — two transmitters of one id, and its payloads would reach "${rt.target}" as requests'
				}
			}
		}
	}
	return issues
}

fn check_telemetry_frames(s System) []Issue {
	mut issues := []Issue{}
	dbs := bus_dbcs(s)
	mut owner := map[string]string{} // "<busname>#<id>" -> a phrase naming the owner
	// module RECEIVE + TRANSMIT reservations only (NOT alive/app frames): a produced
	// application frame landing on one is misrouted into that module or contends for
	// the id, so those are scanned against this map after ownership is built. Every reservation
	// of a frame is kept: several nodes may listen on one id (a functional id is for that).
	mut reserved := map[string][]string{}
	// SEED every ACTIVE NM node's alive id as a frame owner on its NM bus, so a
	// module frame equal to ANY node's alive id is caught — not only the emitting
	// node's own range. alive-vs-alive uniqueness is check_identity_uniqueness's job.
	for n in s.nodes {
		if n.view.has_nm && n.view.nm_enabled && n.view.has_alive {
			// (if the NM bus doesn't resolve, skip only the alive seed — NOT the rx
			// reservation below, which is independent.) Placed by the rule every other frame
			// of the node is (node_can_bus), so one key is one frame on one bus.
			if nb := node_can_bus(s, n, n.view.nm_bus) {
				key := frame_key(nb.name, n.view.alive, false) // NM alive ids are standard 11-bit
				if _ := owner[key] {
				} else {
					owner[key] = 'the NM alive id of "${n.name}"'
				}
			}
		}
		// a gateway's alive ids on its other clusters ([[nm_bus]])
		for nm in gateway_nm_memberships(s, n) {
			key := frame_key(nm.bus, nm.alive, false)
			if _ := owner[key] {
			} else {
				owner[key] = 'the NM alive id of "${n.name}" on bus "${nm.bus}"'
			}
		}
		// RESERVE each node's module RECEIVE ids: a frame transmitted at one of them
		// is misrouted into the module (seeded, not reported — two listeners on one
		// rx id is not itself a collision). A diag-only node's allocation too.
		for f in module_rx_frames(n, s, dbs) {
			if f.unresolved != '' {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'node "${n.name}": ${f.label} names DBC message "${f.unresolved}" which does not exist on its bus — loom2v fails generation for an unresolved binding'
				}
				continue
			}
			bus := node_can_bus(s, n, f.iface) or { continue }
			// an id is its number and its format: modules are 11-bit, a diagnostic id either
			key := frame_key(bus.name, f.id, f.ext)
			res := '${f.label} of "${n.name}"'
			if res !in (reserved[key] or { []string{} }) {
				reserved[key] << res // each distinct reservation once: it is said once
			}
			if _ := owner[key] {
			} else {
				owner[key] = '${f.label} of "${n.name}"'
			}
		}
	}
	// each DBC frame a node of the system transmits, by key: the produced-frame scan below holds
	// them to the reservations
	mut produced := map[string]bool{}
	for n in s.nodes {
		for pf in produced_frames(s, n, dbs) {
			produced[frame_key(pf.bus, pf.msg.id, pf.msg.ext)] = true
		}
	}
	// a node's diagnostic REQUEST id (functional included) that IS a DBC frame on its bus, in its
	// format (REQ-TOPO-002): a node of the system transmitting that frame is refused below, as every
	// production on a module receive id is, and a route sending it by the route checks; a frame a
	// node of the system receives is application traffic, which the node's receive loop would hand
	// its diagnostic link too — refused here; one nobody in the system sends or receives is the
	// request frame a tester outside the system sends, which a DBC commonly documents (OBD 0x7DF,
	// a Diag_Req) — said, not refused
	routed := route_sent_frames(s, dbs)
	received := received_frames(s, dbs)
	for n in s.nodes {
		mut seen := map[string]bool{} // a node's id of one label on one frame is said once
		for f in diag_frames(n, s, true) {
			bus := node_can_bus(s, n, f.iface) or { continue }
			db := dbs[bus.name] or { continue }
			m := db.frame_exact(f.id, f.ext) or { continue }
			key := frame_key(bus.name, f.id, f.ext)
			if key in produced || key in routed || '${f.label}@${key}' in seen {
				continue
			}
			seen['${f.label}@${key}'] = true
			if who := received[key] {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'node "${n.name}": ${f.label} ${id_text(f.id, f.ext)} is DBC application frame "${m.name}" on bus "${bus.name}", which ${who} receives — its payloads would reach the diagnostic server as requests'
				}
				continue
			}
			issues << Issue{
				severity: .warning
				req:      'REQ-TOPO-002'
				msg:      'node "${n.name}": ${f.label} ${id_text(f.id, f.ext)} is DBC frame "${m.name}" on bus "${bus.name}", which no node of the system transmits or receives — read as the request frame a tester sends; a node transmitting or receiving it would be refused'
			}
		}
	}
	// what a report below already said, by key: the reservations it named — the produced-frame
	// scan says each OTHER reservation of that key, never this one again
	mut aliased := map[string][]string{}
	for n in s.nodes {
		frames := module_frames(n, s, dbs)
		mut mine := map[string]string{} // this node's own frames (catch id == id)
		for f in frames {
			// a named binding that resolves to no DBC message fails loom2v generation
			if f.unresolved != '' {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'node "${n.name}": ${f.label} names DBC message "${f.unresolved}" which does not exist on its bus — loom2v fails generation for an unresolved binding'
				}
				continue
			}
			bus := node_can_bus(s, n, f.iface) or { continue }
			key := frame_key(bus.name, f.id, f.ext)
			// an 11-bit id above 0x7ff is truncated on the wire (a 29-bit diagnostic id is sent
			// with the extended id, whole)
			if !f.ext && f.id > 0x7ff {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'node "${n.name}": ${f.label} 0x${f.id.hex()} exceeds 0x7ff (11-bit CAN) — the FDCAN backend masks id & 0x7ff'
				}
			}
			if prev := mine[key] {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'node "${n.name}": ${f.label} ${id_text(f.id, f.ext)} collides with its own ${prev} on bus "${bus.name}"'
				}
				continue // already reported this node's id; don't double-count in owner
			}
			mine[key] = f.label
			reserved[key] << 'the ${f.label} of "${n.name}"'
			if prev := owner[key] {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'bus "${bus.name}": ${f.label} ${id_text(f.id, f.ext)} of "${n.name}" collides with ${prev} — these are single-writer per bus'
				}
			} else {
				owner[key] = 'the ${f.label} of "${n.name}"'
			}
			// collision with a DBC application frame on the same bus — but NOT for a
			// name-bound endpoint, which IS that DBC frame by design (loom2v supports
			// named trace/shell bindings).
			if !f.bound {
				if db := dbs[bus.name] {
					// a frame aliases only a DBC frame of the same id AND format (module frames
					// are 11-bit; a diagnostic id either) — exactly: no J1939 PGN match
					if m := db.frame_exact(f.id, f.ext) {
						issues << Issue{
							severity: .error
							req:      'REQ-TOPO-002'
							msg:      'node "${n.name}": ${f.label} ${id_text(f.id, f.ext)} aliases DBC application frame "${m.name}" on bus "${bus.name}"'
						}
						aliased[key] << 'the ${f.label} of "${n.name}"'
					}
				}
			}
			// collision with the node's own NM peer range (11-bit alive ids), when the frame rides
			// its NM bus
			if !f.ext && n.view.has_nm && n.view.nm_enabled && f.id >= n.view.peers_lo
				&& f.id <= n.view.peers_hi && on_nm_bus(s, n, bus) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'node "${n.name}": ${f.label} 0x${f.id.hex()} falls in the NM peer range [0x${n.view.peers_lo.hex()},0x${n.view.peers_hi.hex()}] on bus "${bus.name}"'
				}
			}
		}
	}
	// a produced DBC application frame must not land on a module RECEIVE/TRANSMIT
	// reservation (trace cmd/dump_fc, shell in/fc, ISO-TP rx, or a module tx like
	// telemetry): the application traffic would be routed into that module's
	// on_cmd/receiver, or contend with a module transmitter, on the same CAN id.
	for n in s.nodes {
		for pf in produced_frames(s, n, dbs) {
			key := frame_key(pf.bus, pf.msg.id, pf.msg.ext)
			said := aliased[key] or { []string{} }
			for prev in reserved[key] or { []string{} } {
				if prev in said {
					continue // said above, as the DBC frame the reservation aliases
				}
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'bus "${pf.bus}": application frame "${pf.msg.name}" ${id_text(pf.msg.id,
						pf.msg.ext)} produced by "${n.name}" collides with ${prev} — application traffic would be misrouted into that module / contend for the id'
				}
			}
		}
	}
	// application DBC frames must not fall in an ACTIVE NM peer range on their bus:
	// the NM receiver accepts the whole peer range by CAN id, so a transmitted app
	// frame there is misread as an alive frame and can corrupt cluster state.
	for bus in s.buses {
		db := dbs[bus.name] or { continue }
		mut lo := u32(0)
		mut hi := u32(0)
		mut have := false
		// only a DBC message EXPLICITLY bound as [nm].alive is exempt — loom2v emits
		// that message AS the alive frame, so it is not an application frame. A
		// numeric/default alive id does NOT make a same-id app frame legal: both the
		// NM rx arm and the app frame's rx path run for that id, so they collide.
		mut alive_ids := map[u32]bool{}
		for n in s.nodes {
			if !n.view.has_nm || !n.view.nm_enabled {
				continue
			}
			nb := node_can_bus(s, n, n.view.nm_bus) or { continue }
			if nb.name == bus.name {
				lo = n.view.peers_lo
				hi = n.view.peers_hi
				have = true
				if n.view.alive_from_binding {
					alive_ids[n.view.alive] = true
				}
			}
			// a gateway reporting in here on a [[nm_bus]] instance (its alive is an id, never a binding)
			for nm in gateway_nm_memberships(s, n) {
				if nm.bus == bus.name {
					lo = nm.lo
					hi = nm.hi
					have = true
				}
			}
		}
		if !have {
			continue
		}
		for m in db.messages {
			if m.id >= lo && m.id <= hi && m.id !in alive_ids && !m.ext {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'bus "${bus.name}": DBC application frame "${m.name}" id 0x${m.id.hex()} falls in the NM peer range [0x${lo.hex()},0x${hi.hex()}] — the NM receiver would misread it as an alive frame'
				}
			}
		}
	}
	// a signal route makes the gateway TRANSMIT the destination DBC frame. If its id
	// equals a module RECEIVE reservation on the destination bus (a trace command,
	// shell input, or ISO-TP rx id), routed traffic is dispatched into that module.
	// A pure dissolved gateway has no authored producer entry for the frame, so it
	// escapes the node scans above — check routes explicitly (REQ-TOPO-002).
	for r in s.routes {
		if r.to == '' {
			continue
		}
		if r.signal != '' {
			tb := s.bus_by_name(r.to) or { continue }
			db := dbs[tb.name] or { continue }
			mut fid := ?u32(none)
			mut fext := false
			for m in db.messages {
				for sg in m.signals {
					if sg.name == r.signal {
						fid = m.id
						fext = m.ext
						break
					}
				}
			}
			id := fid or { continue }
			key := frame_key(tb.name, id, fext)
			if rs := reserved[key] {
				res := rs.last()
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'route on "${r.gateway}": destination frame for "${r.signal}" (id 0x${id.hex()}) on bus "${r.to}" collides with ${res} — routed traffic would be dispatched into that module'
				}
			}
			continue
		}
		// FRAME route: the raw PDU is opaque — its id must not alias a module rx/tx
		// reservation on EITHER endpoint. On `to`, forwarded traffic would be dispatched
		// into a dest-bus module; on `from`, the received frame would drive the gateway's
		// OWN module (trace cmd / shell in / ISO-TP request). Check both.
		for role, bn in {
			'destination': r.to
			'source':      r.from
		} {
			b := s.bus_by_name(bn) or { continue }
			db := dbs[b.name] or { continue }
			mut fid := ?u32(none)
			mut fext := false
			for m in db.messages {
				if m.name == r.frame {
					fid = m.id
					fext = m.ext
					break
				}
			}
			id := fid or { continue }
			if rs := reserved[frame_key(b.name, id, fext)] {
				res := rs.last()
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'frame route on "${r.gateway}": forwarded frame "${r.frame}" (id 0x${id.hex()}) collides with ${res} on the ${role} bus "${bn}" — the raw PDU would be dispatched into that module'
				}
			}
		}
	}
	return issues
}
