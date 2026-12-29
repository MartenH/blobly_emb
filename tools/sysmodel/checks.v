// sysmodel/checks — the SYSTEM-level validation (docs/multi-node.md "the real
// value: system-level validation"). These are the checks a single ecu.toml
// cannot do because it cannot see its peers. Each maps to a REQ-TOPO-* the way
// the per-node rules map to REQ-COM/NM.
//
// validate_system returns every issue (empty = clean) with a severity, so the
// CLI can exit non-zero on an error and still surface warnings.
module sysmodel

import os
import comm.doip
import comm.isotp
import tools.candb
import tools.doipcfg
import tools.ecumodel
import tools.netcfg
import tools.cfgschema

pub enum Severity {
	error
	warning
}

// default_cycle_ms — the tx cadence the generator emits when a signal omits
// cycle_ms. Shared so the cadence-agreement check compares the SAME effective
// value the generator will emit (a signal at 0 and one at 100 are NOT a conflict).
pub const default_cycle_ms = 100

pub fn effective_cycle_ms(cycle_ms int) int {
	return if cycle_ms > 0 { cycle_ms } else { default_cycle_ms }
}

pub struct Issue {
pub:
	severity Severity
	req      string // the REQ-TOPO-* this check enforces
	msg      string
}

// validate_system runs all cross-node checks against a System whose nodes have
// been loaded (see load_nodes). Order: identity first (a shared id poisons
// everything), then per-bus single-writer/reachability, then NM coherence,
// then routes.
pub fn validate_system(s System) []Issue {
	mut issues := []Issue{}
	issues << check_topology_wellformed(s)
	issues << check_subnets(s)
	issues << check_node_name_is_an_identifier(s)
	issues << check_node_configs(s)
	issues << check_node_generatable(s)
	issues << check_bus_membership(s)
	issues << check_diag_shape(s)
	issues << check_diag_conn(s)
	issues << check_identity_uniqueness(s)
	issues << check_bus_single_writer(s)
	issues << check_frame_single_writer(s)
	issues << check_nm_cluster_coherence(s)
	issues << check_telemetry_frames(s)
	issues << check_route_ids(s)
	issues << check_bus_dbcs(s)
	issues << check_routes(s, false)
	issues << check_composed_unlowered(s)
	return issues
}

// validate_system_gen — the checks for the DISSOLUTION model (docs/multi-node.md
// P1b): cross-node signals are declared once in system.toml with a producer, and
// nodes carry only FB read/write intent. Identity/NM/route checks are shared
// with the composed model; single-writer/reachability come from the producer +
// FB intent instead of per-node [[signal]] endpoints. (The per-node ecucheck
// runs on the GENERATED output, in sysgen — a partial node can't pass alone.)
pub fn validate_system_gen(s System) []Issue {
	mut issues := []Issue{}
	issues << check_topology_wellformed(s)
	issues << check_subnets(s)
	issues << check_node_name_is_an_identifier(s)
	issues << check_diag_shape(s)
	issues << check_diag_conn(s)
	issues << check_diag_lowered(s)
	issues << check_identity_alloc(s)
	issues << check_dissolved_nodes(s)
	issues << check_partial_no_wiring(s)
	issues << check_routes(s, true)
	issues << check_signals_dissolved(s)
	issues << check_routine_use(s)
	// The someip SEGMENT rules. check_someip_bus / check_someip_membership belong to the
	// composed model and are not reached from here, which was harmless while any someip signal
	// was refused outright — lowering them (#245) makes the segment's shape load-bearing, so
	// the dissolution path states its own rules rather than inheriting nothing.
	issues << check_someip_segment(s)
	issues << check_endpoint_carrier(s)
	issues << check_ip_hosts(s)
	issues << check_endpoint_net(s)
	issues << check_doip(s)
	issues << check_doip_routes(s)
	issues << check_route_ids(s)
	issues << check_dbc_conformance(s)
	issues << check_route_dbc(s)
	issues << check_telemetry_frames(s)
	return issues
}

// check_partial_no_wiring: a dissolved node authors INTERNALS ONLY. If its
// ecu.toml declares bus wiring — a [bus.*], a [[signal]] with a bus endpoint, a
// [[frame]], or a [nm] — the generator appends it verbatim and it bypasses every
// dissolution check (e.g. an unowned extra transmitter defeats single-writer).
// The system owns all bus wiring + identity (REQ-TOPO-005).
fn check_partial_no_wiring(s System) []Issue {
	mut issues := []Issue{}
	for n in s.nodes {
		mut authored := []string{}
		if n.view.local_buses.len > 0 {
			authored << '[bus.*]'
		}
		// ANY [[signal]]/[[frame]] — even one whose bus endpoint has no matching
		// [bus.*] (produces/consumes miss those, but the generator prepends the
		// interface, activating the authored wiring).
		if n.view.authored_signals {
			authored << 'a [[signal]]'
		}
		if n.view.authored_frames {
			authored << 'a [[frame]]'
		}
		if n.view.has_nm {
			authored << 'a [nm]'
		}
		// sysgen writes a gateway's [[nm_bus]] from gateway_nm_memberships; an authored one would
		// be a second instance on that bus, or a transmitter no membership check sees
		if n.view.authored_nm_bus {
			authored << 'a [[nm_bus]]'
		}
		// The lowering emits its own [someip], and the authored file is appended VERBATIM
		// after it — two tables of the same name, which sysgen only discovers after syscheck
		// has called the system valid. This is the migration path #245 itself creates.
		if n.view.has_someip {
			authored << 'a [someip]'
		}
		// ...and so does its [doip]: the address it carries is the node's endpoint, declared once in
		// system.toml, and a hand-written copy beside the lowered one would be a second identity.
		if n.view.has_doip {
			authored << 'a [doip]'
		}
		// a [[route]] in a partial is copied verbatim but never enters System.routes,
		// so check_routes never verifies its gateway/buses — an unchecked forward.
		if n.view.authored_routes {
			authored << 'a [[route]]'
		}
		if authored.len > 0 {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": authors bus wiring (${authored.join(", ")}) — a dissolved node is internals-only; the system owns the wiring + identity'
			}
		}
	}
	return issues
}

// check_dissolved_nodes: node-shape rules the generator relies on. Every node
// gets a generated [nm], so every node must be NM-allocated (REQ-TOPO-005) and
// its derived alive id (peers base + node) must land in the cluster range
// (REQ-TOPO-004). P1 emits wiring for ONE bus per node; a multi-bus (gateway)
// node is P2 — reject it now rather than silently wiring everything to bus[0].
fn check_dissolved_nodes(s System) []Issue {
	mut issues := []Issue{}
	for n in s.nodes {
		// A node WITHOUT `nm` does not participate in network management (a tester, a
		// host-side node): the generator emits no [nm] for it and the cluster checks skip it.
		// Not every ECU on an NM bus is an NM node; the alive/peer coherence rules apply to
		// the ones that are (REQ-TOPO-004).
		nm_key := cfgschema.system.key('sys_node', 'nm')
		if n.has_nm_alloc && !nm_key.in_range(i64(n.nm)) {
			// loom2v requires the NM node id in 0..255 (the generated [nm] node)
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-002'
				msg:      'node "${n.name}": nm 0x${n.nm.hex()} exceeds 0x${nm_key.max:x} — the NM node id is ${nm_key.min}..${nm_key.max}'
			}
		}
		if n.nm_demand != '' {
			issues << nm_demand_issues(s, n)
		}
		issues << nm_signals_issues(s, n, 'nm_requesters', n.nm_requesters)
		issues << nm_signals_issues(s, n, 'nm_wakes', n.nm_wakes)
		if n.built_bad {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-004'
				msg:      'node "${n.name}": `built` must be a boolean — false declares a node nothing here builds'
			}
		} else if !n.built && (n.view.is_threadx || n.view.is_baremetal) {
			// a [target] is an image this repository builds; marking it built elsewhere would
			// excuse its NM from the runtime checks below while the image still ships
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-004'
				msg:      'node "${n.name}": `built = false` beside a [target] in its ecu.toml — a target is an image built here'
			}
		}
		someip_leaf := s.is_someip_leaf(n)
		if n.buses.len != 1 {
			// a multi-bus node is legal as a route GATEWAY (P2) — its extra buses exist to
			// carry routes — or as a LEAF that is a member of a someip segment as well as one
			// CAN bus, which the lowering carries as both halves of one file (nodes/tester_node:
			// an LED on can_net, h735_node's peer on eth_net; #245 step 3). Anything else would have its
			// non-primary buses silently unwired, so still reject that.
			if n.buses.len == 0 || !(is_route_gateway(s, n.name) || someip_leaf) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-006'
					msg:      'node "${n.name}": is on ${n.buses.len} buses but gateways no route — a multi-bus node must be a declared [[route]] gateway (or a DoIP gateway with doip `routes`)'
				}
				continue
			}
			// gateway: every bus it names must be declared (each carries a route or
			// its own signals); [nm] runs on the primary bus and an instance per other
			// cluster beside it (below, docs/multi-node.md).
			mut seen_bus := map[string]bool{}
			for bn in n.buses {
				if seen_bus[bn] {
					// a duplicate would emit that [bus.*] table twice — reject before
					// generation rather than failing when ecucheck parses the output.
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-006'
						msg:      'node "${n.name}": bus "${bn}" is listed more than once in `buses`'
					}
				}
				seen_bus[bn] = true
				if _ := s.bus_by_name(bn) {
				} else {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-001'
						msg:      'node "${n.name}": bus "${bn}" is not declared in system.toml'
					}
				}
			}
			// A gateway's FB may read and write a system signal on its primary bus when its comm
			// thread runs there ([telemetry].bus), and on each bus it routes on, where the comm
			// thread opens a channel too: sysgen lowers those, and the comm thread sends and
			// receives an FB's signal on that bus's channel. One on any other CAN bus is not
			// generated, so it is refused. (Node-LOCAL io signals are fine; only system signals
			// need the wiring.)
			//
			// A someip LEAF is exempt from the GATEWAY-ONLY rules below: it is not lowered by
			// the gateway path at all. It goes through generate_node, which emits its own
			// signals on both halves — the whole point of nodes/tester_node having FBs on can_net
			// AND eth_net.
			//
			// Exempt, NOT skipped. This was a bare `continue` for one round, which jumped to the
			// next NODE and so bypassed every CAN-side check below as well — including the rule
			// that a generated ThreadX member of an NM-managed bus must allocate `nm`. A leaf on
			// such a bus would then have been lowered with no [nm] at all, transmitting into a
			// sleeping cluster (codex on #279).
			if !someip_leaf {
			own_bus := can_bus_name(s, n)
			own_iface := if ob := s.bus_by_name(own_bus) { ob.interface } else { '' }
			own_ok := n.view.has_telemetry && n.view.telem_bus == own_iface
			for sig in s.signals {
				// ...except on a someip segment the gateway is a member of: that half is lowered by
				// someip_sections exactly as a leaf's is, so its FBs' events are generated (h735_node
				// publishes GwStatus on eth_net).
				if sb := s.bus_by_name(sig.bus) {
					if sb.kind == 'someip' && sig.bus in n.buses {
						continue
					}
				}
				// its comm thread opens a channel on each bus it routes on, beside the primary one
				on_channel := sig.bus == own_bus
					|| (sig.bus in n.buses && gateway_route_bus(s, n, sig.bus))
				if on_channel && own_ok {
					continue
				}
				if sig.name in n.view.fb_reads || sig.name in n.view.fb_writes {
					why := if on_channel {
						'its comm thread runs only with [telemetry] enabled on its primary bus "${own_iface}"'
					} else {
						'a gateway\'s own CAN signals are generated on its primary bus "${own_bus}" and on the buses it routes on, where its comm thread opens a channel'
					}
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-006'
						msg:      'gateway "${n.name}" reads/writes system signal "${sig.name}" on bus "${sig.bus}" via an FB — ${why}'
					}
				}
			}
			// NM runs inside the comm thread, on the TELEMETRY bus ([nm].bus is only a
			// manifest label, it does not move NM's tx — checks.v). So a gateway whose
			// primary bus has an NM cluster must run its telemetry (hence the comm
			// thread + NM) on that SAME bus, else its alive frames go to the wrong net.
			// the PRIMARY bus is the first CAN bus: a segment carries no NM, no telemetry and no
			// comm thread, so a gateway that lists its someip bus first is judged on its CAN one.
			gw_prim := can_bus_name(s, n)
			prim_iface := if b := s.bus_by_name(gw_prim) { b.interface } else { '' }
			if prim0 := s.bus_by_name(gw_prim) {
				if prim0.has_nm_cluster && n.view.has_telemetry && n.view.telem_bus != prim_iface {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-004'
						msg:      'gateway "${n.name}": NM cluster is on the primary bus "${gw_prim}" (${prim_iface}) but [telemetry].bus is "${n.view.telem_bus}" — NM runs on the telemetry bus, so they must be the same bus'
					}
				}
			}
			// a gateway carries a route, i.e. bus traffic — which needs a comm bridge.
			// A bare-metal target has no comm thread (loom2v rejects external signals
			// on bare-metal), so a bare-metal gateway cannot be built for its target.
			if n.view.is_baremetal {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-006'
					msg:      'gateway "${n.name}" is a bare-metal target — a route needs a comm bridge, which bare-metal has no runtime for (use a threadx or host target)'
				}
			}
			// a cluster on a SECONDARY bus gets an NM instance of its own ([[nm_bus]]), beside
			// [nm] and on the channel the comm thread opens for that bus's routes
			prim_nm := if pb := s.bus_by_name(gw_prim) { pb.has_nm_cluster } else { false }
			for bn in n.buses {
				if bn == gw_prim {
					continue
				}
				sb := s.bus_by_name(bn) or { continue }
				if !sb.has_nm_cluster {
					continue
				}
				if !n.has_nm_alloc {
					if n.view.is_threadx {
						issues << Issue{
							severity: .error
							req:      'REQ-TOPO-004'
							msg:      'gateway "${n.name}": a threadx member of NM-managed bus "${bn}" must allocate `nm` — generated without it, its forwards onto that bus would ignore coordinated sleep'
						}
					}
					continue
				}
				if !prim_nm {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-004'
						msg:      'gateway "${n.name}": bus "${bn}" declares an NM cluster but its primary bus "${gw_prim}" has none — the other clusters\' instances run beside [nm], which runs on the primary bus'
					}
				}
				if !gateway_route_bus(s, n, bn) {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-004'
						msg:      'gateway "${n.name}": bus "${bn}" declares an NM cluster but carries none of its routes — its comm thread opens no channel there to run that cluster\'s NM on'
					}
				}
				alive := sb.nm_peers_lo + n.nm
				if alive < sb.nm_peers_lo || alive > sb.nm_peers_hi {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-004'
						msg:      'gateway "${n.name}": derived alive id 0x${alive.hex()} on bus "${bn}" (peers base + nm 0x${n.nm.hex()}) is outside its cluster range [0x${sb.nm_peers_lo.hex()},0x${sb.nm_peers_hi.hex()}]'
					}
				}
				if sb.nm_peers_hi > 0x7ff || alive > 0x7ff {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-004'
						msg:      'gateway "${n.name}": NM peer range/alive on bus "${bn}" exceeds 0x7ff (11-bit CAN) — the FDCAN backend masks id & 0x7ff'
					}
				}
			}
			}
		}
		// The bus the COMMON checks below judge. For a leaf that is its CAN bus, whatever order
		// the buses were declared in — the NM cluster, the telemetry bridge and the comm thread
		// are all CAN concepts, and a segment has none of them.
		prim := can_bus_name(s, n)
		bus := s.bus_by_name(prim) or {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-001'
				msg:      'node "${n.name}": bus "${prim}" is not declared in system.toml'
			}
			continue
		}
		if bus.has_nm_cluster && !n.has_nm_alloc && n.view.is_threadx {
			// The nm-less exemption is for nodes nothing is generated for (a tester, a
			// declaration-only member). A GENERATED ThreadX member without [nm] would have its
			// cyclic producers emitted without the nm_up gate (REQ-COM-007) and keep
			// transmitting into a sleeping cluster (codex on #264).
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-004'
				msg:      'node "${n.name}": a threadx member of NM-managed bus "${bus.name}" must allocate `nm` — generated without it, its cyclic tx would ignore coordinated sleep (REQ-COM-007)'
			}
		}
		if bus.has_nm_cluster && n.has_nm_alloc {
			alive := bus.nm_peers_lo + n.nm
			if alive < bus.nm_peers_lo || alive > bus.nm_peers_hi {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-004'
					msg:      'node "${n.name}": derived alive id 0x${alive.hex()} (peers base + nm 0x${n.nm.hex()}) is outside the cluster range [0x${bus.nm_peers_lo.hex()},0x${bus.nm_peers_hi.hex()}]'
				}
			}
			// the generated [nm] only has a runtime on the threadx target with a
			// telemetry bus (loom2v injects host NM nowhere), so a host node with a
			// cluster gets a dead [nm] — its alive never transmits, traffic ungated.
			// A node built elsewhere (`built = false`) runs its NM there: its allocation
			// is held to the range above and to uniqueness in check_identity_alloc.
			if n.built {
				if !n.view.is_threadx || !n.view.has_telemetry {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-004'
						msg:      'node "${n.name}": is on an NM cluster but is not a threadx target with a [telemetry] bus — the generated [nm] would have no runtime (a node built elsewhere says `built = false`)'
					}
				} else if !node_has_external(s, n) {
					// even threadx + telemetry: loom2v runs NM ONLY inside the comm
					// thread, and emits that thread only when the node has a BRIDGE
					// (>=1 external signal / ISO-TP / route). Telemetry alone is not a
					// bridge, so a signal-less cluster member gets a [nm] with no comm
					// thread — its alive frames never transmit (dead NM), and its COM
					// tx is never NM-gated.
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-004'
						msg:      'node "${n.name}": is on an NM cluster but produces/consumes no system signal — loom2v emits NM only inside the comm thread, which needs a bridge (>=1 external signal); its NM would never transmit'
					}
				}
			}
			// NM ids must fit a standard 11-bit CAN id: the FDCAN backend masks
			// (id & 0x7ff), so a range/alive above 0x7ff is silently truncated.
			if bus.nm_peers_hi > 0x7ff || alive > 0x7ff {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-004'
					msg:      'node "${n.name}": NM peer range/alive exceeds 0x7ff (11-bit CAN) — the FDCAN backend masks id & 0x7ff'
				}
			}
		}
	}
	return issues
}

// node_has_external: does this node produce or consume any system signal? loom2v
// turns on the comm thread (has_bridge) only for a node with >=1 external signal
// (P1 models ISO-TP / routes elsewhere). Telemetry alone is NOT a bridge.
fn node_has_external(s System, n Node) bool {
	for sig in s.signals {
		if sig.producer == n.name {
			return true
		}
	}
	for r in n.view.fb_reads {
		if _ := s.signal_by_name(r) {
			return true
		}
	}
	// a route gateway is external too: its comm thread runs the forwarder (it
	// receives on the source bus and transmits on the destination bus), so it
	// needs the bridge even with no FB of its own reading/writing a signal.
	return is_route_gateway(s, n.name)
}

// is_route_gateway reports whether `name` is the gateway of any declared route.
// can_bus_name: the node's first non-someip bus, or buses[0] if it has none. A segment carries
// no NM, no telemetry and no comm thread, so every CAN-side rule must be judged against the CAN
// bus regardless of the order the buses were declared in.
// nm_demand_issues: why a node's nm_demand would request nothing — it needs an NM member built
// here, on a bus with an NM cluster, demanding by a CAN signal it produces or an internal signal its
// FB writes. Where that internal signal may live (written on one thread, not persisted)
// is loom2v's rule, said when the node is generated (gen_nm.v nm_demand_refusal).
fn nm_demand_issues(s System, n Node) []Issue {
	mut why := nm_member_issues(s, n)
	if !s.signals.any(it.name == n.nm_demand && it.producer == n.name
		&& (s.bus_by_name(it.bus) or { Bus{} }).kind != 'someip')
		&& !(n.nm_demand in n.view.local_signals && n.nm_demand in n.view.fb_writes) {
		why << 'is neither a CAN [[signal]] this node produces nor a node-internal signal its FB writes — the demand is read from the cell its FB writes'
	}
	return why.map(Issue{
		severity: .error
		req:      'REQ-TOPO-004'
		msg:      'node "${n.name}": nm_demand "${n.nm_demand}" ${it}'
	})
}

// nm_signals_issues: why a node's nm_requesters or nm_wakes (`key`) would carry nothing — a list of
// signals, one per NM cluster the node is a member of in nm_demand's bit order, of an NM member
// built here, each a node-internal signal no FB writes, since that cluster's NM writes it, and named
// once. Its fields and readers are loom2v's rule (gen_commpub.v comm_pub_refusal).
fn nm_signals_issues(s System, n Node, key string, l NmSignals) []Issue {
	mut out := []Issue{}
	if l.bad {
		return [
			nm_signals_issue(n, '${key} must be a list of signal names, one per NM cluster in nm_demand\'s bit order — ["Sig"] for the first CAN bus\'s alone'),
		]
	}
	if l.names.all(it == '') {
		return out
	}
	member := nm_member_issues(s, n)
	for w in member {
		out << nm_signals_issue(n, '${key} ${w}')
	}
	clusters := 1 + gateway_nm_memberships(s, n).len
	for i, name in l.names {
		if name == '' {
			continue
		}
		mut why := []string{}
		if member.len == 0 && i >= clusters {
			why << 'is entry ${i}, and the node is a member of ${clusters} NM cluster${if clusters == 1 { '' } else { 's' }} — entry n is the n-th after its first CAN bus with a cluster'
		}
		if name !in n.view.local_signals || name in n.view.fb_writes {
			why << 'is not a node-internal signal that no FB writes — the node\'s NM writes it'
		}
		if l.names[..i].contains(name) {
			why << 'is named for two NM clusters — each writes a signal of its own'
		}
		for w in why {
			out << nm_signals_issue(n, '${key} "${name}" ${w}')
		}
	}
	return out
}

fn nm_signals_issue(n Node, msg string) Issue {
	return Issue{
		severity: .error
		req:      'REQ-TOPO-004'
		msg:      'node "${n.name}": ${msg}'
	}
}

// nm_member_issues: why a node's [nm] would not run — no `nm`, no NM cluster on its CAN bus, or
// not built here.
fn nm_member_issues(s System, n Node) []string {
	mut why := []string{}
	if !n.has_nm_alloc {
		why << 'needs `nm` — a node that is no NM member has no network to request'
	} else if b := s.bus_by_name(can_bus_name(s, n)) {
		if !b.has_nm_cluster {
			why << 'needs an NM cluster on bus "${b.name}" — without one the node\'s [nm] is disabled'
		}
	}
	if n.has_built && !n.built {
		why << 'is lowered into an image built here, and nothing here builds this node (built = false)'
	}
	return why
}

fn can_bus_name(s System, n Node) string {
	for bn in n.buses {
		bus := s.bus_by_name(bn) or { continue }
		if bus.kind != 'someip' {
			return bn
		}
	}
	return if n.buses.len > 0 { n.buses[0] } else { '' }
}

// NmMembership: a cluster a node reports in on beside its own [nm] — its bus, its alive id there and
// the cluster's range
pub struct NmMembership {
pub:
	bus   string
	alive u32
	lo    u32
	hi    u32
}

// gateway_nm_memberships: the clusters on a gateway's other CAN buses it runs an instance on
// ([[nm_bus]], which sysgen writes from these) — the [nm] on its primary bus is its view's
pub fn gateway_nm_memberships(s System, n Node) []NmMembership {
	if !n.has_nm_alloc || !is_route_gateway(s, n.name) {
		return []NmMembership{}
	}
	prim_name := can_bus_name(s, n)
	prim := s.bus_by_name(prim_name) or { return []NmMembership{} }
	if !prim.has_nm_cluster {
		return []NmMembership{}
	}
	mut out := []NmMembership{}
	for bn in n.buses {
		if bn == prim_name {
			continue
		}
		sb := s.bus_by_name(bn) or { continue }
		if sb.kind == 'someip' || !sb.has_nm_cluster {
			continue
		}
		out << NmMembership{
			bus:   bn
			alive: sb.nm_peers_lo + n.nm
			lo:    sb.nm_peers_lo
			hi:    sb.nm_peers_hi
		}
	}
	return out
}

// gateway_route_bus reports whether gateway `n` carries traffic on bus `bn` — a route from or to
// it, or a DoIP-routed node reached on it — so its comm thread opens a channel there.
fn gateway_route_bus(s System, n Node, bn string) bool {
	for r in s.routes {
		if r.gateway == n.name && (r.from == bn || r.to == bn) {
			return true
		}
	}
	// a DoIP route is lowered onto the one bus routed_bus picks, the only one its channel opens on
	for rn in n.doip_routes {
		if t := s.node_by_name(rn) {
			if rb := s.routed_bus(n, t) {
				if rb.name == bn {
					return true
				}
			}
		}
	}
	return false
}

fn is_route_gateway(s System, name string) bool {
	for r in s.routes {
		if r.gateway == name {
			return true
		}
	}
	// a DoIP gateway routes too: diagnostics from its network to the nodes on its CAN buses
	// (REQ-NET-019), which its comm thread opens for them
	if n := s.node_by_name(name) {
		return n.has_doip && n.doip_routes.len > 0
	}
	return false
}

// check_identity_alloc: uniqueness of the SYSTEM-ALLOCATED ids (dissolution).
// The [nm]/alive/timing are GENERATED into each node from system.toml, so there
// is no authored node identity to cross-check and the cluster is coherent by
// construction — only uniqueness across the allocations matters (REQ-TOPO-002).
// (alive = peers base + nm, so it is unique whenever nm is.)
fn check_identity_alloc(s System) []Issue {
	mut issues := []Issue{}
	mut nm_seen := map[u32]string{}
	mut diag_seen := map[string]string{} // diag_key: an id is its number and its format
	mut trace_seen := map[int]string{}
	for n in s.nodes {
		if n.has_nm_alloc {
			if prev := nm_seen[n.nm] {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'NM id 0x${n.nm.hex()} shared by "${prev}" and "${n.name}"'
				}
			} else {
				nm_seen[n.nm] = n.name
			}
		}
		for kind, id in {
			'request':  n.diag.req
			'response': n.diag.rsp
		} {
			if id == 0 {
				continue
			}
			key := diag_key(id, n.diag.ext)
			if prev := diag_seen[key] {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'diagnostic ${kind} id ${id_text(id, n.diag.ext)} (node "${n.name}") collides with an id already used by "${prev}"'
				}
			} else {
				diag_seen[key] = n.name
			}
		}
		if n.trace != 0 {
			if prev := trace_seen[n.trace] {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'trace node id ${n.trace} shared by "${prev}" and "${n.name}"'
				}
			} else {
				trace_seen[n.trace] = n.name
			}
		}
	}
	return issues
}

// check_signals_dissolved: single-writer + reachability over system-scope
// signals. Each SysSignal has exactly one declared producer (REQ-TOPO-001) that
// sits on the signal's bus and actually WRITES it (REQ-TOPO-005 consistency); a
// signal an FB writes but the system doesn't declare, or two signals sharing a
// DBC frame across producers, is a bug; a signal no FB reads is a warning.
fn check_signals_dissolved(s System) []Issue {
	mut issues := []Issue{}
	// a cross-node signal is declared EXACTLY ONCE — a duplicate makes
	// signal_by_name (consumers) disagree with generate_node (which emits a tx
	// per declaration) (REQ-TOPO-001).
	mut sig_seen := map[string]bool{}
	for sig in s.signals {
		if sig.name in sig_seen {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-001'
				msg:      'signal "${sig.name}" declared more than once — a cross-node signal is declared exactly once'
			}
		} else {
			sig_seen[sig.name] = true
		}
	}
	// DISSOLUTION lowers a system-scope signal into wiring the node never authors. On a CAN
	// bus that is [bus.canN] + [[signal]] + the DBC frame it rides; on a someip bus there is
	// no DBC, so the event carrying the signal is declared by the system too — a [[frame]]
	// with its id, signal set, tx mode and E2E trailer (#245). A someip signal therefore
	// needs a system frame naming it, or nothing would say which event it rides.
	issues << check_someip_signal_frames(s)
	mut frame_owner := map[string]string{} // (bus, frame) -> producer node
	mut frame_cycle := map[string]int{}    // (bus, frame) -> cycle_ms
	mut frame_deadline := map[string]i64{} // (bus, frame) -> rx_timeout_ms, 0 = none
	to_key := cfgschema.system.key('sys_signal', 'rx_timeout_ms')
	for sig in s.signals {
		// loom2v's external bridge serializes only ONE value field per DBC signal,
		// so a cross-node signal carries EXACTLY ONE field (a multi-field codec is
		// future work) of a KNOWN fixed scalar type (an unknown/heap type like
		// "string" would violate the no-runtime-heap invariant). REQ-TOPO-001.
		// loom2v serializes ONE value field per DBC signal; the receiving bridge fills the
		// receive metadata — `status = "RxStatus"` and an E2E `lost` counter — which is not
		// on the wire. So the supported shape is exactly one value field of a fixed scalar
		// type (no u64/i64 — lossy through the f64 bridge), plus the receiver's metadata — which
		// sysgen adds, both, to every receiver of an E2E frame (loom2v requires both there). A `valid`
		// field is refused as loom2v refuses it on a received signal. REQ-TOPO-001.
		mut n_value := 0
		for fname, ftype in sig.fields {
			if fname == 'valid' {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-001'
					msg:      'signal "${sig.name}": a `valid` field is not carried — a received signal declares `status = "RxStatus"` instead (loom2v refuses `valid` on it)'
				}
				continue
			}
			if fname == 'status' || fname == 'lost' {
				// receive metadata is not AUTHORED in system.toml: the producer's generated tx
				// signal would reject or mis-carry it. sysgen adds it to each receiving node itself:
				// `status` where the frame has a receive deadline (`rx_timeout_ms`) or E2E, `lost`
				// where it has E2E (a someip event's, or a CAN frame's DBC attributes).
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-001'
					msg:      'signal "${sig.name}": `${fname}` (receive status / lost count) is not authored in system.toml — each receiver gets `status` from the signal\'s `rx_timeout_ms` or its frame\'s E2E, and `lost` from E2E'
				}
				continue
			}
			n_value++
			if carries_struct(s, sig) && ftype.starts_with('[') {
				if ecumodel.field_width(ftype) == 0 {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-001'
						msg:      'signal "${sig.name}": field "${fname}" has unsupported type "${ftype}" (an array is a count and a fixed scalar, as `[50]f32`)'
					}
				}
			} else if type_bits(ftype) == 0 {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-001'
					msg:      'signal "${sig.name}": field "${fname}" has unsupported type "${ftype}" (use a fixed scalar: bool/u8/i8/u16/i16/u32/i32/f32/f64; an array, as `[50]f32`, only in a SOME/IP event)'
				}
			} else if (ftype == 'u64' || ftype == 'i64') && !carries_struct(s, sig) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-001'
					msg:      'signal "${sig.name}": field "${fname}" is ${ftype} — 64-bit integers are lossy through the CAN f64 bridge; use <=32-bit widths (a SOME/IP event packs fixed widths directly, so it has no such limit)'
				}
			}
		}
		if n_value == 0 {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-001'
				msg:      'signal "${sig.name}": has no value field (`status` / `lost` alone are not serializable) — declare exactly one value field'
			}
		} else if n_value > 1 && !carries_struct(s, sig) {
			// The one-value rule is the DBC's: a CAN signal IS a scalar on the wire, so a
			// second value field would have nowhere to go. A SOME/IP event's payload is a
			// STRUCT — its fields are packed in canonical order (signals-list order, then
			// name-sorted fields) — so a multi-field signal there is the ordinary case, not
			// an error (#245).
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-001'
				msg:      'signal "${sig.name}": has ${n_value} value fields — a cross-node signal on a CAN bus carries exactly one (plus the receiving bridge\'s `status` / `lost`), because a DBC signal is a scalar'
			}
		}
		// a CAN receive deadline: whole milliseconds in range, longer than the frame's cycle, or
		// it fires between healthy frames (a someip signal's is refused in check_someip_signal_frames)
		if sig.has_rx_timeout && !carries_struct(s, sig) {
			if !sig.rx_timeout_int || !to_key.in_range(sig.rx_timeout_raw) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-001'
					msg:      'signal "${sig.name}": rx_timeout_ms ${sig.rx_timeout_text} is not a deadline in ms (${to_key.min}..${to_key.max})'
				}
			} else if s.routes.any(it.signal == sig.name || (it.frame == sig.frame && it.from == sig.bus)) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-001'
					msg:      'signal "${sig.name}": rx_timeout_ms on a routed signal is not lowered — a reader on another bus receives the gateway\'s frame, whose cadence the deadline is not checked against'
				}
			} else if sig.rx_timeout_raw <= effective_cycle_ms(sig.cycle_ms) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-001'
					msg:      'signal "${sig.name}": rx_timeout_ms ${sig.rx_timeout_raw} is not longer than its cycle (${effective_cycle_ms(sig.cycle_ms)} ms) — it would fire between healthy frames'
				}
			}
			// a ThreadX reader runs a COM receive check on its [telemetry].bus only (loom2v)
			if bus := s.bus_by_name(sig.bus) {
				for n in s.nodes {
					iface := local_can_iface(n, bus)
					if n.name != sig.producer && n.view.is_threadx && sig.name in n.view.fb_reads
						&& n.view.telem_bus != iface {
						issues << Issue{
							severity: .error
							req:      'REQ-TOPO-001'
							msg:      'signal "${sig.name}": node "${n.name}" receives it on ${iface}, but a threadx node runs its receive deadline on [telemetry].bus "${n.view.telem_bus}" only — not generated yet'
						}
					}
				}
			}
		}
		// the producer must be a declared node on the signal's bus
		mut prod := ?Node(none)
		for n in s.nodes {
			if n.name == sig.producer {
				prod = n
				break
			}
		}
		p := prod or {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-001'
				msg:      'signal "${sig.name}": producer "${sig.producer}" is not a declared node'
			}
			continue
		}
		// the producer must not ALSO read its own bus-published signal: sysgen
		// emits only the TX endpoint, so the FB and the COM bridge would both hold
		// the one SPSC TX channel (loom2v rejects a bus TX signal with any reader).
		if sig.name in p.view.fb_reads {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-001'
				msg:      'signal "${sig.name}": producer "${p.name}" also reads it — a bus-published signal has no local reader (use a separate local feedback signal)'
			}
		}
		if sig.bus !in p.buses {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-001'
				msg:      'signal "${sig.name}": producer "${p.name}" does not sit on its bus "${sig.bus}"'
			}
		}
		// the producer's FBs must write it EXACTLY ONCE — zero = nothing drives
		// the tx; two+ = two publishers to one SPSC channel (the ThreadX emitter
		// rejects that shape too) (REQ-TOPO-005).
		mut nwrite := 0
		for w in p.view.fb_writes {
			if w == sig.name {
				nwrite++
			}
		}
		if nwrite == 0 {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'signal "${sig.name}": producer "${p.name}" has no FB that writes it'
			}
		} else if nwrite > 1 {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-001'
				msg:      'signal "${sig.name}": producer "${p.name}" writes it from ${nwrite} FBs — a signal needs exactly one writer'
			}
		}
		// one producer per DBC frame, PER BUS (the same message name on two
		// separate buses/DBCs is fine): two signals in one frame from two nodes
		// contend for the PDU (REQ-TOPO-001). Same-frame signals must also agree
		// on tx cadence — sysgen emits one [[frame]] per PDU and loom2v keys frame
		// timing by message name, so conflicting cycle_ms silently overwrites.
		if sig.frame != '' {
			key := '${sig.bus}\x1f${sig.frame}'
			if prev := frame_owner[key] {
				if prev != sig.producer {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-001'
						msg:      'frame "${sig.frame}" on bus "${sig.bus}": carries signals from both "${prev}" and "${sig.producer}" — one frame owner per bus'
					}
				}
				eff := effective_cycle_ms(sig.cycle_ms)
				if frame_cycle[key] != 0 && eff != frame_cycle[key] {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-001'
						msg:      'frame "${sig.frame}" on bus "${sig.bus}": signals disagree on cycle (${frame_cycle[key]} vs ${eff} ms effective) — a frame has one cadence'
					}
				}
				if frame_cycle[key] == 0 {
					frame_cycle[key] = eff
				}
				// the deadline is the frame's too: loom2v keys it by frame name
				dl := if sig.has_rx_timeout { sig.rx_timeout_raw } else { i64(0) }
				if dl != frame_deadline[key] {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-001'
						msg:      'frame "${sig.frame}" on bus "${sig.bus}": signals disagree on rx_timeout_ms (${frame_deadline[key]} vs ${dl}, 0 = none) — a frame has one receive deadline'
					}
				}
			} else {
				frame_owner[key] = sig.producer
				frame_cycle[key] = effective_cycle_ms(sig.cycle_ms)
				frame_deadline[key] = if sig.has_rx_timeout { sig.rx_timeout_raw } else { i64(0) }
			}
		}
		// reachability: does anyone read it? (a produced-but-unconsumed signal).
		// A reader must sit on the signal's bus — else sysgen emits its rx on the
		// wrong interface (the reader's sole bus, not sig.bus) (REQ-TOPO-001).
		mut consumed := false
		for n in s.nodes {
			if n.name == sig.producer || sig.name !in n.view.fb_reads {
				continue
			}
			consumed = true
			if sig.bus !in n.buses {
				// a cross-bus consumer is legal iff a SIGNAL route carries the signal
				// onto a bus it DOES sit on (the gateway re-encodes it there). Without
				// such a route the rx would land on the wrong interface (REQ-TOPO-001).
				mut routed := false
				for b in n.buses {
					if signal_routed_to(s, sig.name, b) {
						routed = true
						break
					}
				}
				if !routed {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-001'
						msg:      'signal "${sig.name}": consumer "${n.name}" reads it but is not on its bus "${sig.bus}" and no signal route carries it to a bus "${n.name}" sits on'
					}
				}
			}
		}
		if !consumed {
			issues << Issue{
				severity: .warning
				req:      'REQ-TOPO-001'
				msg:      'signal "${sig.name}" (producer "${sig.producer}") is read by no other node'
			}
		}
	}
	// every FB read/write must reference a DECLARED system signal, and only the
	// declared producer may write it — else the generator emits a port to an
	// undeclared sig.<name> type (build fails despite a "gated" report), or wires
	// a second transmitter of the frame. P1 routes ALL cross-node signals through
	// system.toml (node-local signals are a future extension) (REQ-TOPO-001).
	for n in s.nodes {
		for w in n.view.fb_writes {
			if sig := s.signal_by_name(w) {
				if sig.producer != n.name {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-001'
						msg:      'node "${n.name}": FB writes "${w}" but its declared producer is "${sig.producer}" — only the producer may write a signal'
					}
				}
			} else if w !in n.view.local_signals && w !in n.view.routine_results
				&& w !in n.view.routine_requests {
				// a routine's result is its FB's to write; its request is refused by
				// check_routine_use, in loom2v's words
				// a node-local signal (an io output, or a node-internal signal) is
				// the node's own — only a name that is neither system nor local errors.
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-001'
					msg:      'node "${n.name}": FB writes "${w}" which is neither a system signal nor a node-local (io) signal'
				}
			}
		}
		for r in n.view.fb_reads {
			if _ := s.signal_by_name(r) {
				continue
			}
			if r in n.view.local_signals || r in n.view.params || r in n.view.routine_requests {
				continue // a node-local (io) input, a parameter or a routine's request — the node's own
			}
			if r in n.view.routine_results {
				continue // refused by check_routine_use, in loom2v's words
			}
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-001'
				msg:      'node "${n.name}": FB reads "${r}" which is neither a system signal nor a node-local (io) signal'
			}
		}
		// a cross-node RX signal read from >1 partition of ONE image = concurrent readers of the
		// one bus-to-partition SPSC IOC channel sysgen emits (a race). One reader on the owner
		// image plus one on a satellite image is fed by one writer per image. REQ-TOPO-001.
		for sig, parts in n.view.read_partitions {
			if reader_images_shared(parts, n.view.image_partitions) && s.signal_by_name(sig) != none {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-001'
					msg:      'node "${n.name}": signal "${sig}" is read from ${parts.len} partitions (${parts.join(", ")}) — one bus-RX signal has a single reader partition'
				}
			}
		}
	}
	return issues
}

// check_routine_use: each [[routine]]'s request read by exactly one FB handler and written by none,
// its result written by that handler alone and read by none — the rule, and the words, loom2v
// refuses the node by (ecumodel.routine_use_refusal), so a system that passes generates
// (REQ-DIAG-087). Dissolution only: a composed system runs loom2v on every node
// (check_node_generatable), which says it already.
fn check_routine_use(s System) []Issue {
	mut issues := []Issue{}
	for n in s.nodes {
		for e in n.view.routine_errors {
			issues << Issue{
				severity: .error
				req:      'REQ-DIAG-087'
				msg:      'node "${n.name}": ${e}'
			}
		}
	}
	return issues
}

// reader_images_shared: do two of these reader partitions sit on one image? A partition in
// `own_image` is its own image; every other partition is the owner image.
fn reader_images_shared(parts []string, own_image map[string]bool) bool {
	mut seen := map[string]bool{}
	for p in parts {
		img := if own_image[p] { p } else { '' }
		if seen[img] {
			return true
		}
		seen[img] = true
	}
	return false
}

// The system contract must be well-formed before the semantic checks trust it:
// bus interfaces and node names are LOOKUP KEYS. A duplicate interface lets two
// system buses alias one physical channel (a route between them crosses no wire);
// a duplicate node name makes route resolution pick the wrong gateway
// (REQ-TOPO-002/006).
fn check_topology_wellformed(s System) []Issue {
	mut issues := []Issue{}
	// a parseable-but-empty/typo'd system must not pass as a clean build gate:
	// no buses or no nodes (e.g. a misspelled [[nodes]]) is not a system.
	if s.buses.len == 0 {
		issues << Issue{
			severity: .error
			req:      'REQ-TOPO-001'
			msg:      'no [bus.*] declared — a system needs at least one bus'
		}
	}
	if s.nodes.len == 0 {
		issues << Issue{
			severity: .error
			req:      'REQ-TOPO-001'
			msg:      'no [[node]] declared — a system needs at least one node (check for a typo like [[nodes]])'
		}
	}
	for k in s.unknown_keys {
		issues << Issue{
			severity: .error
			req:      'REQ-TOPO-001'
			msg:      'unknown top-level section "${k}" in system.toml (expected ${cfgschema.system.table('sys_top').names().join(' / ')})'
		}
	}
	for m in s.unknown_nested {
		issues << Issue{
			severity: .error
			req:      'REQ-TOPO-001'
			msg:      m
		}
	}
	mut iface_seen := map[string]string{}
	for b in s.buses {
		// the CARRIER is an enum, not free text: every kind-aware check special-cases
		// the exact string 'someip', so a typo ("somepi") would silently fall back to
		// CAN behaviour — DBC required, membership by interface — instead of failing
		// here where the mistake is (REQ-TOPO-001).
		if b.kind !in cfgschema.system.key('sys_bus', 'kind').choices {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-001'
				msg:      'bus "${b.name}": unknown kind "${b.kind}" — the carrier is "can" (DBC frames) or "someip" (a service)'
			}
		}
		// the contract fields follow the carrier: a `dbc` on a someip bus (or a
		// service/version on a CAN one) is read by nothing and would be silently
		// ignored — the same typo trap one level down.
		// the service IS a someip bus's contract — the id every member's receive
		// envelope gates on. Without it there is nothing for members to agree about,
		// and check_someip_membership would "match" them all at 0x0.
		if b.kind == 'someip' && !b.has_service {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'bus "${b.name}": kind = "someip" needs a `service` — it is the contract members are held to (a CAN bus has its `dbc`). 0x0000 is a legal id; the key must be PRESENT'
			}
		}
		// the SOME/IP header carries service as u16 and interface version as u8, so an
		// out-of-range value is not a big number, it is an impossible contract — and it
		// must fail even on a bus no node has joined yet (the u32 cast would wrap -1).
		if b.kind == 'someip' && !b.service_int {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'bus "${b.name}": `service` must be an integer — a non-integer coerces to 0, which is a legal service id, so the error would lower into a real wire contract'
			}
		}
		if b.kind == 'someip' && !b.version_int {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'bus "${b.name}": `version` must be an integer — a non-integer coerces to 0, which is a legal interface version, so the error would lower into a real wire contract'
			}
		}
		svc_key := cfgschema.system.key('sys_bus', 'service')
		ver_key := cfgschema.system.key('sys_bus', 'version')
		if b.kind == 'someip' && !b.service_ok {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'bus "${b.name}": `service` is outside the SOME/IP service id range 0x${svc_key.min:04X}..0x${svc_key.max:04X}'
			}
		}
		if b.kind == 'someip' && !b.version_ok {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'bus "${b.name}": `version` is outside the SOME/IP interface version range ${ver_key.min}..${ver_key.max}'
			}
		}
		// NM is the CAN alive-frame protocol (the node validator rejects [nm] on an eth
		// bus). A cluster declared on a someip carrier configures nothing and would be
		// silently ignored — the same typo trap as a `dbc` here.
		if b.kind == 'someip' && b.has_nm_cluster {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-004'
				msg:      'bus "${b.name}": kind = "someip" cannot carry an NM cluster — network management is the CAN alive-frame protocol; remove [bus.${b.name}.nm]'
			}
		}
		if b.kind == 'someip' && b.dbc != '' {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'bus "${b.name}": kind = "someip" carries a service, not DBC frames — remove `dbc = "${b.dbc}"` (it is never loaded)'
			}
		}
		if b.kind == 'can' && (b.has_service || b.has_version) {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'bus "${b.name}": `service`/`version` describe a SOME/IP service — a CAN bus carries DBC frames (set kind = "someip" or remove them)'
			}
		}
		if b.interface == '' {
			continue
		}
		if prev := iface_seen[b.interface] {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-006'
				msg:      'buses "${prev}" and "${b.name}" share interface "${b.interface}" — one system bus per physical channel'
			}
		} else {
			iface_seen[b.interface] = b.name
		}
	}
	mut name_seen := map[string]bool{}
	for n in s.nodes {
		if n.name in name_seen {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-002'
				msg:      'duplicate node name "${n.name}" — node names are the route/identity key and must be unique'
			}
		} else {
			name_seen[n.name] = true
		}
	}
	return issues
}

// check_node_generatable runs the REAL loom2v on each node with its bus DBC, so a
// clean syscheck implies every node actually GENERATES — not just parses. loom2v
// enforces the whole family of target-dependent constraints the manual checks
// would otherwise each have to mirror (threadx comm bridge signal/id format, the
// single-local-partition rule, comm-owner priority, trace-setting limits, the
// telemetry-bus-exists rule, ISO-TP/routes). Shelling the generator keeps the gate
// EXACT (REQ-TOPO-005). Cross-node checks (identity, single-writer, telemetry
// ownership) stay separate — loom2v is per-node and cannot see a node's peers.
fn check_node_generatable(s System) []Issue {
	mut issues := []Issue{}
	for n in s.nodes {
		node_path := if os.is_abs_path(n.ecu) { n.ecu } else { os.join_path(s.dir, n.ecu) }
		if !os.exists(node_path) {
			continue // a missing/unloadable node is already reported by load_nodes
		}
		// the node's bus DBC — loom2v resolves its external signals against it. Pick
		// the ACTIVE bus (its telemetry/signal bus), NOT buses[0]: a valid P1 node may
		// list an unused diagnostic bus first, and resolving signals against that
		// unrelated DBC would wrongly report the node non-generatable.
		mut active_iface := n.view.telem_bus
		if active_iface == '' {
			for iface, sigs in n.view.produces {
				if sigs.len > 0 {
					active_iface = iface
					break
				}
			}
		}
		if active_iface == '' {
			for iface, sigs in n.view.consumes {
				if sigs.len > 0 {
					active_iface = iface
					break
				}
			}
		}
		mut dbc := ''
		if active_iface != '' {
			// a node-local interface: placed as the node's frames are (node_can_bus), else a
			// non-CAN system bus of that interface
			if b := node_can_bus(s, n, active_iface) {
				dbc = b.dbc
			} else if b := s.bus_by_interface(active_iface) {
				dbc = b.dbc
			}
		} else if n.buses.len > 0 {
			if b := s.bus_by_name(n.buses[0]) {
				dbc = b.dbc
			}
		}
		mut dbc_path := ''
		if dbc != '' {
			dbc_path = if os.is_abs_path(dbc) { dbc } else { os.join_path(s.dir, dbc) }
		}
		for e in loom2v_errors(node_path, dbc_path) {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}" is not generatable: ${e}'
			}
		}
	}
	return issues
}

// A node that can't pass ecucheck can't be generated — surface its structural
// errors (partition core, fb thread, unique names, …) so a clean system verdict
// implies buildable nodes (REQ-TOPO-005).
fn check_node_configs(s System) []Issue {
	mut issues := []Issue{}
	for n in s.nodes {
		for e in n.view.config_errors {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}" ecu.toml invalid: ${e}'
			}
		}
		// loom2v runs NM inside the comm thread, which owns the TELEMETRY bus —
		// [nm].bus only labels the manifest (gen_nm.v), it does NOT move NM's tx.
		// So an explicit nm.bus other than the telemetry bus is a lie: syscheck
		// would scope cluster coherence to nm.bus while the node physically runs
		// NM on telem.bus (REQ-TOPO-004). (nm.bus absent -> nm_bus == telem_bus,
		// so this only fires on an explicit, divergent nm.bus.)
		if n.view.is_threadx && n.view.has_telemetry && n.view.nm_enabled
			&& n.view.nm_bus != n.view.telem_bus {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-004'
				msg:      'node "${n.name}": [nm].bus "${n.view.nm_bus}" differs from [telemetry].bus "${n.view.telem_bus}" — loom2v runs NM on the telemetry bus, so nm.bus must match it (multi-bus NM ownership is not generated yet)'
			}
		}
	}
	return issues
}

// node_has_bus_signal reports whether a node transmits or receives any signal on
// a bus (an external/bus-facing [[signal]] endpoint). produces/consumes are keyed
// by the node's local interface; any non-empty entry means bus traffic.
fn node_has_bus_signal(n Node) bool {
	for _, sigs in n.view.produces {
		if sigs.len > 0 {
			return true
		}
	}
	for _, sigs in n.view.consumes {
		if sigs.len > 0 {
			return true
		}
	}
	return false
}

// REQ-TOPO-001/005: every bus a node claims must be a declared system bus AND
// map to a local bus in the node's ecu.toml (by that bus's interface). A typo
// in `buses`, or a system bus whose interface the node never opens, would
// otherwise silently drop all of that node's traffic on the bus — its
// collisions and orphaned consumers would go unreported.
fn check_bus_membership(s System) []Issue {
	mut issues := []Issue{}
	for n in s.nodes {
		// a node offers ONE SOME/IP service: its ecu.toml has a single [someip] block,
		// so claiming two someip buses would validate both against the same endpoint
		// and generate one service for two contracts (REQ-TOPO-005).
		mut someip_claims := []string{}
		for bname in n.buses {
			b := s.bus_by_name(bname) or { continue }
			if b.kind == 'someip' {
				someip_claims << bname
			}
		}
		if someip_claims.len > 1 {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": claims ${someip_claims.len} someip buses (${someip_claims.join(', ')}) — a node has one [someip] endpoint, so it offers one service'
			}
		}
		for bname in n.buses {
			b := s.bus_by_name(bname) or {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-001'
					msg:      'node "${n.name}": bus "${bname}" is not declared in system.toml'
				}
				continue
			}
			if b.kind == 'someip' {
				issues << check_someip_membership(n, b)
				continue
			}
			if b.interface !in n.view.local_buses {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'node "${n.name}": claims bus "${bname}" but its ecu.toml has no [bus.${b.interface}] interface (declares ${n.view.local_buses})'
				}
			} else if (n.view.local_bus_fd[b.interface] or { false }) != b.fd {
				// the node's local [bus.X].fd must match the system bus contract, or its
				// generated driver opens the channel in a different CAN mode than its
				// peers (classic vs FD are not interoperable on one wire) — REQ-TOPO-005.
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'node "${n.name}": [bus.${b.interface}].fd = ${n.view.local_bus_fd[b.interface] or {
						false
					}} disagrees with system bus "${bname}" fd = ${b.fd} — one CAN mode per wire'
				}
			}
		}
		// the reverse: a local interface that matches a system bus must be CLAIMED
		// in `buses`, or producers_on/consumers_on (which filter on `buses`) drop
		// this node's traffic silently — its collisions vanish from the checks.
		// EXPLICIT MEMBERSHIP (someip): the ONE interface a node joins a someip bus with
		// is its own address, which no system bus's `interface` matches — that endpoint's
		// contract is the membership claim (checked above), not an interface match. Scope
		// the exemption to exactly that interface: a node on a someip bus that ALSO opens
		// some other undeclared interface still has untracked traffic there.
		someip_endpoint := someip_endpoint_of(s, n)
		for iface in n.view.local_buses {
			if iface != '' && iface == someip_endpoint && s.bus_by_interface(iface) == none {
				continue
			}
			b := s.bus_by_interface(iface) or {
				// an interface no system bus declares has NO system contract. If it
				// carries real traffic it is invisible to the writer/reachability, the
				// telemetry-frame, and the NM-coherence checks (all keyed by a system
				// bus) — flag it rather than silently drop it. A threadx node also puts
				// telemetry (and NM) on its telem/nm interface, which counts as traffic
				// even with no application signal.
				carries_app := n.view.produces[iface].len > 0 || n.view.consumes[iface].len > 0
				carries_telem := n.view.has_telemetry && iface == n.view.telem_bus
				carries_nm := n.view.has_nm && n.view.nm_enabled && iface == n.view.nm_bus
				if carries_app || carries_telem || carries_nm {
					mut kinds := []string{}
					if carries_app {
						kinds << 'signals'
					}
					if carries_telem {
						kinds << 'telemetry'
					}
					if carries_nm {
						kinds << 'NM'
					}
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-001'
						msg:      'node "${n.name}": opens interface [bus.${iface}] not declared by any system bus, yet carries ${kinds.join('/')} on it — that traffic has no system contract and is never checked for writers, reachability, or frame ownership'
					}
				}
				continue
			}
			if b.name !in n.buses {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'node "${n.name}": opens interface [bus.${iface}] (system bus "${b.name}") but does not claim "${b.name}" in its buses — its traffic there is unchecked'
				}
			}
		}
	}
	// what the MEMBERS of a someip bus owe each other (reciprocal peers, one address
	// each, agreed event ids) — membership alone does not connect two eth nodes.
	for b in s.buses {
		if b.kind == 'someip' {
			issues << check_someip_bus(s, b)
		}
	}
	return issues
}

// EXPLICIT MEMBERSHIP (someip). CAN matches a node to a bus by shared `interface`
// — every node literally says "can0". Each eth node has its OWN address (telem
// 192.168.0.51, h735_node .50), so interface equality cannot express "on the same
// segment": a someip bus is joined by NAMING it in `buses`, and the system declares
// who is on what. What the node must then have is a local SOME/IP ENDPOINT
// ([someip].bus -> one of its [bus.*]) whose service contract IS the one the system
// bus declares: the generated receive envelope drops a foreign service/version, so
// members that disagree are silently deaf to each other (REQ-TOPO-005).
fn check_someip_membership(n Node, b Bus) []Issue {
	mut issues := []Issue{}
	if !n.view.has_someip {
		issues << Issue{
			severity: .error
			req:      'REQ-TOPO-005'
			msg:      'node "${n.name}": claims someip bus "${b.name}" but its ecu.toml declares no [someip] endpoint (bus + service)'
		}
		return issues
	}
	if n.view.someip_iface !in n.view.local_buses {
		issues << Issue{
			severity: .error
			req:      'REQ-TOPO-005'
			msg:      'node "${n.name}": [someip].bus resolves to "${n.view.someip_iface}", which is not one of its [bus.*] interfaces (declares ${n.view.local_buses})'
		}
	}
	if n.view.someip_service != b.service {
		issues << Issue{
			severity: .error
			req:      'REQ-TOPO-005'
			msg:      'node "${n.name}": offers SOME/IP service 0x${n.view.someip_service.hex()} but system bus "${b.name}" declares 0x${b.service.hex()} — the receive envelope drops a foreign service'
		}
	}
	if n.view.someip_version != b.version {
		issues << Issue{
			severity: .error
			req:      'REQ-TOPO-005'
			msg:      'node "${n.name}": offers SOME/IP interface version ${n.view.someip_version} but system bus "${b.name}" declares ${b.version} — one version per service contract'
		}
	}
	return issues
}

// check_someip_bus enforces what a SOME/IP bus's MEMBERS owe each other — the part
// a shared bus name does not give you. There is no service discovery on the target:
// the generated bridge sends only TO its configured static peer and accepts only
// FROM it, and it dispatches a received payload on the EVENT id. So membership alone
// never means "connected", and syscheck must not credit reachability on it.
//
//   - one address per member: two endpoints resolving to the same IP bring up the
//     same address on one segment (ARP conflict, nondeterministic delivery);
//   - the peers must be RECIPROCAL: each member's `peer` is the other's
//     `<address>:<port>`. A static peer is point-to-point, so a bus with >2 members
//     cannot be wired at all today — say that instead of generating deaf nodes;
//   - the EVENT ids must agree: a producer sending "BenchLoad" as 0x8001 and a
//     consumer expecting 0x8002 match by NAME and never talk (REQ-TOPO-005).
fn check_someip_bus(s System, bus Bus) []Issue {
	mut issues := []Issue{}
	mut members := []Node{}
	for n in s.nodes {
		if bus.name in n.buses && n.view.has_someip {
			members << n
		}
	}
	// one endpoint address per member
	mut addr_of := map[string]string{} // iface -> the node that already claimed it
	for n in members {
		if n.view.someip_iface == '' {
			continue
		}
		if prev := addr_of[canon_addr(n.view.someip_iface)] {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'bus "${bus.name}": nodes "${prev}" and "${n.name}" both use endpoint address "${n.view.someip_iface}" — one address per node on a segment'
			}
		} else {
			addr_of[canon_addr(n.view.someip_iface)] = n.name
		}
	}
	if members.len < 2 {
		return issues // a single member has no peer on-system to be reciprocal with
	}
	if members.len > 2 {
		issues << Issue{
			severity: .error
			req:      'REQ-TOPO-005'
			msg:      'bus "${bus.name}": ${members.len} members (${members.map(it.name).join(', ')}) — a static SOME/IP peer is point-to-point, so a bus carries at most 2 members until service discovery exists'
		}
		return issues
	}
	a, b := members[0], members[1]
	for x, y in {
		a.name: b
		b.name: a
	} {
		me := if x == a.name { a } else { b }
		want := '${canon_addr(y.view.someip_iface)}:${y.view.someip_port}'
		if canon_endpoint(me.view.someip_peer) != want {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${me.name}": [someip].peer is "${me.view.someip_peer}" but bus "${bus.name}" puts it with "${y.name}" at "${want}" — the bridge talks ONLY to its static peer, so these two never exchange a datagram'
			}
		}
	}
	// the EVENT each shared signal rides must be the same on both ends
	prod := producers_on(s, bus)
	cons := consumers_on(s, bus)
	for sig, pnodes in prod {
		cnodes := cons[sig] or { continue }
		for pn in pnodes {
			for cn in cnodes {
				p := s.node_by_name(pn) or { continue }
				c := s.node_by_name(cn) or { continue }
				pid := p.view.sig_frame_id['${p.view.someip_iface}|${sig}'] or {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-005'
						msg:      'bus "${bus.name}": node "${pn}" transmits signal "${sig}" but binds it to no [[frame]] id — a SOME/IP event needs the id the receiver dispatches on'
					}
					continue
				}
				cid := c.view.sig_frame_id['${c.view.someip_iface}|${sig}'] or {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-005'
						msg:      'bus "${bus.name}": node "${cn}" receives signal "${sig}" but binds it to no [[frame]] id — a SOME/IP event needs the id the receiver dispatches on'
					}
					continue
				}
				if pid != cid {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-005'
						msg:      'bus "${bus.name}": signal "${sig}" is event 0x${pid.hex()} on "${pn}" but 0x${cid.hex()} on "${cn}" — the receive bridge dispatches on the event id, so the value never arrives'
					}
					continue
				}
				// the same event id is not enough: the receiver enforces its OWN payload
				// length and unpacks its OWN derived layout, so a difference in the
				// signal's fields, the frame's signal list (= packing order), or its E2E
				// parameters is a counted drop or silently misdecoded data. The layout is
				// DERIVED from these inputs by one generator, so comparing the inputs is
				// exact without duplicating the packing rules here.
				pf := p.view.sig_fields['${p.view.someip_iface}|${sig}'] or { '' }
				cf := c.view.sig_fields['${c.view.someip_iface}|${sig}'] or { '' }
				if pf != cf {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-005'
						msg:      'bus "${bus.name}": signal "${sig}" has fields {${pf}} on "${pn}" but {${cf}} on "${cn}" — the receiver unpacks its own layout, so the payload is misdecoded'
					}
				}
				pp := p.view.sig_payload['${p.view.someip_iface}|${sig}'] or { '' }
				cp := c.view.sig_payload['${c.view.someip_iface}|${sig}'] or { '' }
				if pp != cp {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-005'
						msg:      'bus "${bus.name}": event 0x${pid.hex()} carrying "${sig}" is "${pp}" on "${pn}" but "${cp}" on "${cn}" — one event, one payload contract (signal order sets the packing; E2E must match or every frame fails its check)'
					}
				}
			}
		}
	}
	return issues
}

// canon_addr canonicalizes a dotted-quad address so two spellings of ONE address
// compare equal. ecucheck accepts "192.168.000.050" and "192.168.0.50" alike and the
// generated endpoints resolve to the same numeric address, so a raw-string compare
// would let the duplicate-address and reciprocal-peer checks pass a system whose two
// members are actually the same host. Anything that is not a dotted quad is returned
// unchanged (a hostname or an already-odd value stays comparable to itself).
fn canon_addr(a string) string {
	parts := a.split('.')
	if parts.len != 4 {
		return a
	}
	mut out := []string{cap: 4}
	for p in parts {
		if p == '' || p.len > 3 {
			return a
		}
		for c in p {
			if c < `0` || c > `9` {
				return a
			}
		}
		n := p.u32()
		if n > 255 {
			return a
		}
		out << n.str()
	}
	return out.join('.')
}

// canon_endpoint canonicalizes an "<address>:<port>" peer spelling the same way —
// the PORT too: loom2v parses it numerically, so ":030490" and ":30490" are one
// endpoint and must not be reported as two.
fn canon_endpoint(e string) string {
	i := e.last_index(':') or { return canon_addr(e) }
	addr := canon_addr(e[..i])
	port := e[i + 1..]
	mut digits := port.len > 0
	for c in port {
		if c < `0` || c > `9` {
			digits = false
			break
		}
	}
	return if digits { '${addr}:${port.u32()}' } else { '${addr}:${port}' }
}

// someip_endpoint_of returns the node's local SOME/IP endpoint interface IF it
// claims a someip bus, else '' — an endpoint only earns its membership exemption
// through an actual claim.
fn someip_endpoint_of(s System, n Node) string {
	for bname in n.buses {
		b := s.bus_by_name(bname) or { continue }
		if b.kind == 'someip' {
			return n.view.someip_iface
		}
	}
	return ''
}

// node_iface_on returns the LOCAL interface a node carries a system bus's traffic
// on, or none if it is not a member. CAN: the bus's shared interface name, spelled
// the same on every node. someip: the node's OWN [someip] endpoint address — under
// explicit membership the system bus and the node's interface deliberately differ,
// so ownership has to resolve through the endpoint or produces/consumes come back
// empty and every duplicate writer and orphaned consumer on the bus passes silently.
fn node_iface_on(n Node, bus Bus) ?string {
	if bus.name !in n.buses {
		return none
	}
	if bus.kind == 'someip' {
		if n.view.someip_iface == '' {
			return none
		}
		return n.view.someip_iface
	}
	return bus.interface
}

// REQ-TOPO-001: each CAN frame on a bus has exactly one transmitting node. Two
// nodes writing different signals into the same DBC message still contend for
// the same PDU on the wire and overwrite each other's fields — signal-level
// single-writer misses this, so the frame owner is checked directly.
//
// SCOPE: this catches EXPLICIT [[frame]] tx ownership. A signal with `to =
// <bus>` and NO [[frame]] still gets a default transmit frame from loom2v, so
// two nodes writing different signals that map to the SAME DBC message is a
// collision this can't see without resolving signals→messages through the bus
// DBC — that is REQ-TOPO-003 (DBC conformance), deferred pending a DBC parse.
// check_frame_single_writer is defined in telem.v (it resolves produced signals to
// their DBC messages, so it needs candb).

// producers_on returns, for a system bus, a map signal -> [node names that
// transmit it on that bus]. A node produces on bus B the signals its ecu.toml
// sends to B's interface.
fn producers_on(s System, bus Bus) map[string][]string {
	mut prod := map[string][]string{}
	for n in s.nodes {
		iface := node_iface_on(n, bus) or { continue }
		for sig in n.view.produces[iface] {
			prod[sig] << n.name
		}
	}
	return prod
}

fn consumers_on(s System, bus Bus) map[string][]string {
	mut cons := map[string][]string{}
	for n in s.nodes {
		iface := node_iface_on(n, bus) or { continue }
		for sig in n.view.consumes[iface] {
			cons[sig] << n.name
		}
	}
	return cons
}

// REQ-TOPO-001: on each bus every signal is transmitted by EXACTLY ONE node and
// received by AT LEAST ONE. Two transmitters (a wire collision) is an error; a
// consumer with no producer on its bus (and no route, checked in check_routes)
// is an error; a producer nobody consumes is a warning (unused-signal lint).
fn check_bus_single_writer(s System) []Issue {
	mut issues := []Issue{}
	for bus in s.buses {
		prod := producers_on(s, bus)
		cons := consumers_on(s, bus)
		// two writers of the same signal = a collision on the wire
		for sig, nodes in prod {
			if nodes.len > 1 {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-001'
					msg:      'bus "${bus.name}": signal "${sig}" transmitted by ${nodes.len} nodes (${nodes.join(', ')}) — exactly one writer per bus'
				}
			}
		}
		// a consumer with no producer on THIS bus (a route may still satisfy it —
		// check_routes downgrades those; here we flag the raw gap)
		for sig, nodes in cons {
			if sig !in prod && !signal_routed_to(s, sig, bus.name) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-001'
					msg:      'bus "${bus.name}": signal "${sig}" consumed by ${nodes.join(', ')} but no node transmits it here (missing producer or route)'
				}
			}
		}
		// a produced cross-node signal with NO receiver is an ERROR: REQ-TOPO-001
		// requires every transmitted signal to be received by at least one node, so
		// a typo or missing consumer that silently drops all data must fail the gate.
		for sig, nodes in prod {
			if sig !in cons && !signal_routed_from(s, sig, bus.name) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-001'
					msg:      'bus "${bus.name}": signal "${sig}" transmitted by ${nodes.join(', ')} but no node receives it (REQ-TOPO-001: every cross-node signal needs >=1 receiver)'
				}
			}
		}
	}
	return issues
}

// REQ-TOPO-002: no two nodes share an NM id, an alive id, a diagnostic address,
// or a trace id. REQ-TOPO-005: each node's own [nm] node id agrees with the id
// system.toml allocates it (the system is the source of identity).
fn check_identity_uniqueness(s System) []Issue {
	mut issues := []Issue{}
	mut nm_seen := map[u32]string{}
	mut alive_seen := map[u32]string{}
	mut alive_binding_seen := map[string]string{}
	mut diag_seen := map[string]string{} // diag_key: an id is its number and its format
	mut trace_seen := map[int]string{}
	for n in s.nodes {
		// key uniqueness/consistency on ALLOCATION PRESENCE, not on a nonzero
		// value — nm id 0 is a valid allocation, so `nm = 0` must not read as
		// "unset" and skip the checks. A disabled [nm] node (has table, enabled=
		// false) is a non-participant: loom2v emits no NM, so its id can't collide
		// and its [nm] fields need not match — skip its NM checks (a missing table
		// with an allocation is still flagged, below).
		// the system allocation itself must be a valid node id (a negative nm would
		// cast to a huge u32 and could false-match another negative one).
		if n.has_nm_alloc && !n.nm_alloc_ok {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-002'
				msg:      'node "${n.name}": system.toml nm is outside the 0..255 node-id range'
			}
		}
		disabled := n.view.has_nm && !n.view.nm_enabled
		if n.has_nm_alloc && !disabled {
			if prev := nm_seen[n.nm] {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'NM id 0x${n.nm.hex()} shared by "${prev}" and "${n.name}"'
				}
			} else {
				nm_seen[n.nm] = n.name
			}
			// system.toml is the identity SOURCE: a node it allocates an NM id to
			// must declare [nm], with `node`, and with the matching id (REQ-TOPO-005).
			if !n.view.has_nm {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'node "${n.name}": system.toml allocates nm 0x${n.nm.hex()} but its ecu.toml has no [nm] block'
				}
			} else if !n.view.has_nm_node {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'node "${n.name}": system.toml allocates nm 0x${n.nm.hex()} but its [nm] has no `node` id (loom2v requires it)'
				}
			} else if !n.view.nm_node_ok {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'node "${n.name}": ecu.toml [nm] node is outside the 0..255 range loom2v requires'
				}
			} else if n.view.nm_node != n.nm {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'node "${n.name}": ecu.toml [nm] node 0x${n.view.nm_node.hex()} disagrees with system.toml nm 0x${n.nm.hex()}'
				}
			}
		}
		// a node with a local NM identity the system never allocated: its runtime
		// id is invisible to the uniqueness check above, so two such nodes could
		// collide silently. system.toml must own every NM identity (REQ-TOPO-005).
		if n.view.has_nm && n.view.nm_enabled && !n.has_nm_alloc {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": has an active [nm] block but system.toml allocates it no `nm` — every NM identity must be system-allocated'
			}
		}
		if n.view.has_alive && n.view.nm_enabled {
			if prev := alive_seen[n.view.alive] {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'alive id 0x${n.view.alive.hex()} shared by "${prev}" and "${n.name}"'
				}
			} else {
				alive_seen[n.view.alive] = n.name
			}
		}
		// FALLBACK for a named alive binding load_nodes could NOT resolve to a
		// numeric id (no DBC on the bus): two nodes naming the same DBC message
		// still share one on-wire alive id, even undecoded (REQ-TOPO-002). A
		// RESOLVED binding is cleared to '' and already caught numerically above.
		if n.view.alive_binding != '' && n.view.nm_enabled {
			if prev := alive_binding_seen[n.view.alive_binding] {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'alive binding "${n.view.alive_binding}" named by both "${prev}" and "${n.name}" — it resolves to one CAN id'
				}
			} else {
				alive_binding_seen[n.view.alive_binding] = n.name
			}
		}
		// ALL diagnostic ids (req AND rsp, across every node) must be distinct —
		// two ECUs answering on the same rsp id collide, and one node's rsp equal
		// to another's req cross-wires the two sessions. An id is its number AND its
		// format: an 11-bit and a 29-bit id of one number are two frames, no collision.
		for kind, id in {
			'request':  n.diag.req
			'response': n.diag.rsp
		} {
			if id == 0 {
				continue
			}
			key := diag_key(id, n.diag.ext)
			if prev := diag_seen[key] {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'diagnostic ${kind} id ${id_text(id, n.diag.ext)} (node "${n.name}") collides with an id already used by "${prev}"'
				}
			} else {
				diag_seen[key] = n.name
			}
		}
		// the ECU's ACTUAL [isotp] rx_id/tx_id are the on-wire diagnostic ids
		// (loom2v emits them, id 0 INCLUDED); system.toml `diag` is only the
		// allocation. Register the real ids in the SAME map so two nodes physically
		// using one diagnostic CAN id collide even when their diag allocations differ.
		for c in n.view.isotp_conns {
			for iid in [c.rx_id, c.tx_id] {
				key := diag_key(iid, c.ext)
				if prev := diag_seen[key] {
					if prev == n.name {
						continue // the node's own diag allocation == its isotp id (expected)
					}
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-002'
						msg:      'node "${n.name}": [isotp] diagnostic id ${id_text(iid, c.ext)} collides with an id already used by "${prev}"'
					}
				} else {
					diag_seen[key] = n.name
				}
			}
		}
		// trace id uniqueness by DECLARED presence — 0 is a valid trace id, so two
		// nodes explicitly allocated `trace = 0` are indistinguishable in the manifest
		// (an omitted `trace` is not a participant).
		if n.has_trace {
			if prev := trace_seen[n.trace] {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'trace node id ${n.trace} shared by "${prev}" and "${n.name}"'
				}
			} else {
				trace_seen[n.trace] = n.name
			}
		}
	}
	return issues
}

// REQ-TOPO-004: nodes that share a bus form a sleep cluster and must agree on
// the NM cluster range (peers). A node with a mismatched range silently never
// sleeps with the others. Checked per bus (the cluster is bus-scoped until a
// gateway bridges it — P2).
fn check_nm_cluster_coherence(s System) []Issue {
	mut issues := []Issue{}
	for bus in s.buses {
		mut lo := u32(0)
		mut hi := u32(0)
		mut anchor := ''
		for n in s.nodes {
			if !nm_participates(s, n, bus) {
				continue
			}
			if anchor == '' {
				lo = n.view.peers_lo
				hi = n.view.peers_hi
				anchor = n.name
				continue
			}
			if n.view.peers_lo != lo || n.view.peers_hi != hi {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-004'
					msg:      'bus "${bus.name}": NM cluster range mismatch — "${anchor}" has [0x${lo.hex()},0x${hi.hex()}] but "${n.name}" has [0x${n.view.peers_lo.hex()},0x${n.view.peers_hi.hex()}]'
				}
			}
		}
		// the sleep/wake timing must agree too, or the state machines transition
		// at incompatible times. Anchor EACH param on its first non-default
		// declaration (not the cluster anchor) — else a node that omits a param
		// makes every later conflict compare against its 0 and slip through.
		for param in ['msg_cycle_ms', 'timeout_ms', 'repeat_ms', 'wait_sleep_ms'] {
			mut ref := 0
			mut ref_node := ''
			for n in s.nodes {
				if !nm_participates(s, n, bus) {
					continue
				}
				// compare the EFFECTIVE value (declared, or loom2v's default) — a node
				// that OMITS a timing still runs at the default, so an omission vs an
				// explicit change IS a mismatch.
				val := nm_timing_effective(n.view, param)
				if ref_node == '' {
					ref = val
					ref_node = n.name
				} else if val != ref {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-004'
						msg:      'bus "${bus.name}": NM ${param} mismatch — "${ref_node}"=${ref} vs "${n.name}"=${val} (effective, incl. defaults)'
					}
				}
			}
		}
		// a node's ALIVE id (the on-wire NM id, = peers base + node) must fall
		// inside the cluster range it participates in — the node id itself is a
		// small ordinal, not a wire id.
		for n in s.nodes {
			if !nm_participates(s, n, bus) || !n.view.has_alive || anchor == '' {
				continue
			}
			if n.view.alive < lo || n.view.alive > hi {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-004'
					msg:      'bus "${bus.name}": node "${n.name}" alive id 0x${n.view.alive.hex()} outside its cluster range [0x${lo.hex()},0x${hi.hex()}]'
				}
			}
			// the threadx FDCAN backend masks id & 0x7ff, so an active alive id (or
			// peer range) above 0x7ff is silently truncated — e.g. 0x811 goes out as
			// 0x11 and collides. Validate the 11-bit limit before trusting the id.
			if n.view.alive > 0x7ff || n.view.peers_hi > 0x7ff {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-004'
					msg:      'bus "${bus.name}": node "${n.name}" active NM alive 0x${n.view.alive.hex()} / peer range hi 0x${n.view.peers_hi.hex()} exceeds 0x7ff (11-bit CAN) — the FDCAN backend masks id & 0x7ff'
				}
			}
		}
	}
	return issues
}

// nm_participates reports whether a node is an active member of a system bus's
// NM cluster. [nm] has ONE `bus` binding (loom2v runs the module on that bus
// only), so a node with an explicit nm.bus participates ONLY on that bus — a
// gateway on can_net+canfd_net with nm.bus="can_net" is not compared to canfd_net's
// cluster. With no explicit nm.bus it participates on the bus(es) it claims. The NM bus is
// placed by node_can_bus, the rule every frame of the node is placed by (a single-bus node
// calls its bus can0, whatever the system calls it).
fn nm_participates(s System, n Node, bus Bus) bool {
	if bus.name !in n.buses || !n.view.has_nm || !n.view.nm_enabled {
		return false
	}
	if n.view.nm_bus != '' {
		return on_nm_bus(s, n, bus)
	}
	return true
}

// nm_timing pulls one NM sleep/wake parameter by name (0 = unset/defaulted).
fn nm_timing(v NodeView, param string) int {
	return match param {
		'msg_cycle_ms' { v.nm_msg_cycle_ms }
		'timeout_ms' { v.nm_timeout_ms }
		'repeat_ms' { v.nm_repeat_ms }
		'wait_sleep_ms' { v.nm_wait_sleep_ms }
		else { 0 }
	}
}

// nm_default is loom2v's default for an omitted NM timing (tools/loom2v/gen_nm.v)
// — kept in lockstep so coherence compares what loom2v actually emits.
fn nm_default(param string) int {
	return match param {
		'msg_cycle_ms' { 100 }
		'timeout_ms' { 300 }
		'repeat_ms' { 200 }
		'wait_sleep_ms' { 150 }
		else { 0 }
	}
}

// nm_has reports whether a timing KEY was declared (an explicit 0 counts).
fn nm_has(v NodeView, param string) bool {
	return match param {
		'msg_cycle_ms' { v.nm_has_msg_cycle }
		'timeout_ms' { v.nm_has_timeout }
		'repeat_ms' { v.nm_has_repeat }
		'wait_sleep_ms' { v.nm_has_wait_sleep }
		else { false }
	}
}

// nm_timing_effective returns the node's declared value (even an explicit 0), or
// loom2v's default ONLY when the key is ABSENT — matching loom2v, which defaults
// on absence, not on a zero value.
fn nm_timing_effective(v NodeView, param string) int {
	return if nm_has(v, param) { nm_timing(v, param) } else { nm_default(param) }
}

// REQ-TOPO-006: every route references a real gateway that sits on BOTH buses,
// names distinct from/to buses, and carries exactly one of frame/signal.
fn check_routes(s System, dissolved bool) []Issue {
	mut issues := []Issue{}
	for r in s.routes {
		// routes are lowered ONLY in the dissolution (sysgen reads system.toml
		// [[signal]]s and emits each gateway's forwarder). A COMPOSED system
		// (validate_system) never runs sysgen, so a route there would validate clean
		// with no forwarder at runtime — reject every route in that model.
		if !dissolved {
			kind := if r.signal != '' { 'signal' } else { 'frame' }
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-006'
				msg:      'route on "${r.gateway}" (${kind} "${r.signal}${r.frame}", ${r.from} -> ${r.to}): cross-bus routing is only generated in the dissolution model (system.toml [[signal]]); a composed system does not lower routes'
			}
		}
		// FRAME (raw-PDU) routes ARE generated now (P2b): sysgen lowers a raw forwarder
		// and check_route_dbc's full-contract compare (REQ-TOPO-007) gates it. The
		// well-formedness + single-writer + cycle checks below apply to both kinds.
		mut gw := ?Node(none)
		for n in s.nodes {
			if n.name == r.gateway {
				gw = n
				break
			}
		}
		g := gw or {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-006'
				msg:      'route: gateway "${r.gateway}" is not a declared node'
			}
			continue
		}

		if r.from == '' || r.to == '' {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-006'
				msg:      'route on "${r.gateway}": needs both `from` and `to` buses (a route with one endpoint carries nothing)'
			}
		}
		if r.from == r.to && r.from != '' {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-006'
				msg:      'route on "${r.gateway}": from and to are the same bus ("${r.from}")'
			}
		}
		// a route lowers to a CAN forwarder (raw PDU copy or DBC re-encode). Crossing a
		// someip bus is the eth GATEWAY, which is a later phase (docs/someip.md P3) —
		// say so here, or the route falls into the DBC checks and fails as "destination
		// bus has no `dbc`", which reads like a missing file rather than a missing feature.
		for b in [r.from, r.to] {
			sb := s.bus_by_name(b) or { continue }
			if sb.kind == 'someip' {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-006'
					msg:      'route on "${r.gateway}": bus "${b}" is kind = "someip" — routing across a SOME/IP bus is not generated yet (the CAN<->SOME/IP gateway is a later phase)'
				}
			}
		}
		// a forwarder carries what the gateway RECEIVES on `from`; what it sends there itself
		// never comes back to its own channel, so it would not be forwarded
		for sig in s.signals {
			if sig.producer == r.gateway && sig.bus == r.from
				&& ((r.signal != '' && sig.name == r.signal) || (r.frame != '' && sig.frame == r.frame)) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-006'
					msg:      'route on "${r.gateway}": "${sig.name}" on "${r.from}" is the gateway\'s own signal — a route forwards what the gateway receives, not what it sends'
				}
			}
		}
		if (r.frame == '') == (r.signal == '') {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-006'
				msg:      'route on "${r.gateway}": set exactly one of frame= / signal= (from "${r.from}" to "${r.to}")'
			}
		}
		for b in [r.from, r.to] {
			if b == '' {
				continue
			}
			if _ := s.bus_by_name(b) {
				if b !in g.buses {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-006'
						msg:      'route on "${r.gateway}": gateway does not sit on bus "${b}"'
					}
				}
			} else {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-006'
					msg:      'route on "${r.gateway}": bus "${b}" is not declared'
				}
			}
		}
		// a SIGNAL route carries a DECLARED, typed system signal from the bus that
		// actually produces it. Without the [[signal]] there is no field contract to
		// check against either DBC; without a producer on `from` the gateway would
		// decode the wrong source contract (both slip past reachability, which only
		// fires when a cross-bus FB consumer needs the route).
		if dissolved && r.signal != '' {
			if _ := s.signal_by_name(r.signal) {
			} else {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-006'
					msg:      'route on "${r.gateway}": "${r.signal}" is not a declared system [[signal]] — a signal route carries a typed system signal'
				}
			}
			if r.from != '' && !signal_produced_on(s, r.signal, r.from) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-006'
					msg:      'route on "${r.gateway}": signal "${r.signal}" is not produced on its source bus "${r.from}" — the gateway would decode the wrong contract'
				}
			}
		}
		// REQ-TOPO-012: a signal route makes the gateway the SOLE on-wire writer of
		// the routed signal on the destination bus (the routed IOC/xioc cell is
		// single-writer). Reject a gateway-local (or any node-on-`to`) FB that also
		// writes it — that would be a second producer of the routed value.
		if r.signal != '' && r.to != '' {
			for n in s.nodes {
				if r.to in n.buses && r.signal in n.view.fb_writes {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-012'
						msg:      'route on "${r.gateway}": signal "${r.signal}" routed to bus "${r.to}" is also written by an FB on node "${n.name}" — a routed cell has exactly one writer (the route)'
					}
				}
			}
			// REQ-TOPO-012 (frame ownership): the route makes the gateway transmit the
			// destination FRAME (the DBC message that carries the routed signal on `to`).
			// If ANOTHER node already produces a system signal that maps to that SAME
			// frame on `to`, the gateway + that node both transmit one PDU — reject it.
			if to := s.bus_by_name(r.to) {
				if dst_frame := dbc_frame_of(s, to, r.signal) {
					for ss in s.signals {
						if ss.bus != r.to || ss.name == r.signal {
							continue
						}
						of := dbc_frame_of(s, to, ss.name) or { continue }
						if of == dst_frame {
							issues << Issue{
								severity: .error
								req:      'REQ-TOPO-012'
								msg:      'route on "${r.gateway}": routed signal "${r.signal}" re-encodes into frame "${dst_frame}" on bus "${r.to}", which node "${ss.producer}" already transmits (signal "${ss.name}") — one on-wire writer per frame'
							}
						}
					}
				}
			}
		}
		// REQ-TOPO-012 (frame route): forwarding a frame onto `to` makes the gateway an
		// on-wire transmitter of that PDU. Reject any OTHER node on `to` that already
		// transmits it — a node producing a system signal mapping to the same frame on
		// `to` would collide with the forward.
		if r.frame != '' && r.to != '' {
			if to := s.bus_by_name(r.to) {
				rident := dbc_frame_ident(s, to, r.frame) or { '' }
				if rident != '' {
					for ss in s.signals {
						if ss.bus != r.to {
							continue
						}
						// compare ON-WIRE identity (id:ext), not the message name — a
						// producer whose frame shares the routed frame's CAN id collides.
						sident := dbc_sig_frame_ident(s, to, ss.name) or { continue }
						if sident == rident {
							issues << Issue{
								severity: .error
								req:      'REQ-TOPO-012'
								msg:      'frame route on "${r.gateway}": forwarded frame "${r.frame}" onto bus "${r.to}" shares its CAN id with a frame node "${ss.producer}" already transmits (signal "${ss.name}") — one on-wire writer per frame'
							}
						}
					}
				}
			}
		}
	}
	// REQ-TOPO-012 (cont.): two routes may not carry the same signal onto the same
	// destination bus — the second would be a second writer of that cell.
	mut routed_dest := map[string]string{} // "signal|to" -> first gateway
	// ...and one gateway OWNS each destination (bus, frame): a DIFFERENT gateway
	// routing into the same DBC message is PDU contention (two on-wire transmitters).
	// The SAME gateway composing several routed signals into one frame is fine.
	mut frame_owner := map[string]string{} // "ident|to" -> owning gateway
	mut raw_frame_dests := map[string]bool{} // "ident|to" owned by a RAW route (sole writer)
	for r in s.routes {
		if r.to == '' {
			continue
		}
		if r.signal != '' {
			key := '${r.signal}|${r.to}'
			if prev := routed_dest[key] {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-012'
					msg:      'signal "${r.signal}" is routed onto bus "${r.to}" by two routes (gateways "${prev}" and "${r.gateway}") — one writer per routed cell'
				}
			} else {
				routed_dest[key] = r.gateway
			}
		}
		to := s.bus_by_name(r.to) or { continue }
		// the destination frame a route makes the gateway transmit: for a frame route it
		// IS the forwarded frame; for a signal route it is the DBC message that carries
		// the routed signal on `to`. Key the owner by the frame's ON-WIRE identity
		// (id:ext), not its name.
		dst_frame := if r.frame != '' { r.frame } else { dbc_frame_of(s, to, r.signal) or {
			continue
		} }
		ident := dbc_frame_ident(s, to, dst_frame) or { continue }
		fkey := '${ident}|${r.to}'
		// A RAW frame route is the SOLE writer of the PDU — unlike composing signal
		// routes, it does not share the frame. So it collides with ANY other route onto
		// that identity, INCLUDING one from the same gateway (two independent forwarders,
		// or a raw route mixed with a signal route). Only multiple SIGNAL routes from ONE
		// gateway legitimately compose the frame.
		if prev := frame_owner[fkey] {
			raw_conflict := r.frame != '' || fkey in raw_frame_dests
			if prev != r.gateway || raw_conflict {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-012'
					msg:      'destination frame "${dst_frame}" on bus "${r.to}" has two on-wire writers (gateways "${prev}" and "${r.gateway}"${if raw_conflict { ' — a raw frame route is a sole writer, it cannot share a frame' } else { '' }})'
				}
			}
		} else {
			frame_owner[fkey] = r.gateway
			if r.frame != '' {
				raw_frame_dests[fkey] = true
			}
		}
	}
	issues << check_route_cycles(s)
	return issues
}

// check_route_cycles: REQ-TOPO-011. A routed value that re-enters a bus it already
// traversed recirculates forever (each gateway re-emits + re-protects it). Build a
// per-signal directed graph of bus -> bus route edges and reject any cycle. Frame
// routes use their frame name as the key (a raw forward keeps the same frame), so
// frame and signal cycles are both caught.
fn check_route_cycles(s System) []Issue {
	mut issues := []Issue{}
	// group route edges (from_bus -> to_bus) by the carried entity (signal or frame)
	mut edges := map[string][][]string{} // entity -> list of [from, to]
	for r in s.routes {
		if r.from == '' || r.to == '' {
			continue
		}
		ent := if r.signal != '' { 'sig:${r.signal}' } else { 'frm:${r.frame}' }
		edges[ent] << [r.from, r.to]
	}
	for ent, es in edges {
		if graph_has_cycle(es) {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-011'
				msg:      'routes for "${ent}" form a bus cycle — a routed value would recirculate forever (a firewall allow-list does not stop it)'
			}
		}
	}
	return issues
}

// graph_has_cycle detects a directed cycle in edges given as [from, to] pairs
// (DFS with a visiting/visited colouring over the node set the edges span).
fn graph_has_cycle(es [][]string) bool {
	mut adj := map[string][]string{}
	mut nodes := map[string]bool{}
	for e in es {
		adj[e[0]] << e[1]
		nodes[e[0]] = true
		nodes[e[1]] = true
	}
	mut state := map[string]int{} // 0/absent = unvisited, 1 = visiting, 2 = done
	for n, _ in nodes {
		if state[n] == 0 && dfs_cycle(n, adj, mut state) {
			return true
		}
	}
	return false
}

fn dfs_cycle(n string, adj map[string][]string, mut state map[string]int) bool {
	state[n] = 1
	for m in adj[n] or { []string{} } {
		if state[m] == 1 {
			return true // back-edge to a node on the current DFS stack
		}
		if state[m] == 0 && dfs_cycle(m, adj, mut state) {
			return true
		}
	}
	state[n] = 2
	return false
}

// signal_routed_to reports whether a route carries `sig` INTO `bus` from a source
// bus that ACTUALLY PRODUCES it — only then does the gateway have a value to
// forward, so only then is a cross-bus consumer on `bus` satisfied (REQ-TOPO-001/
// 006). A SIGNAL route names the signal directly; a FRAME (raw-PDU) route carries
// EVERY signal of its frame unchanged, so it satisfies `sig` when the routed frame
// (per the dest DBC) contains it and `sig` is produced on the source bus.
fn signal_routed_to(s System, sig string, bus string) bool {
	for r in s.routes {
		if r.to != bus {
			continue
		}
		if r.signal == sig {
			if signal_produced_on(s, sig, r.from) {
				return true
			}
		} else if r.frame != '' {
			to := s.bus_by_name(bus) or { continue }
			if dbc_frame_contains(s, to, r.frame, sig) && signal_produced_on(s, sig, r.from) {
				return true
			}
		}
	}
	return false
}

// dbc_frame_contains reports whether the DBC message named `frame` on `bus` carries
// an SG_ named `sig` — used to resolve which signals a raw frame route carries.
fn dbc_frame_contains(s System, bus Bus, frame string, sig string) bool {
	if bus.dbc == '' {
		return false
	}
	path := if os.is_abs_path(bus.dbc) { bus.dbc } else { os.join_path(s.dir, bus.dbc) }
	db := candb.load_dbc_file(path) or { return false }
	for m in db.messages {
		if m.name != frame {
			continue
		}
		for sg in m.signals {
			if sg.name == sig {
				return true
			}
		}
	}
	return false
}

// signal_produced_on: is `sig` produced on bus `bus`? Handles both models — the
// dissolved one (a system [[signal]] declared with that name + bus) and the
// authored one (a node on the bus whose view.produces, keyed by interface, lists it).
// NOTE (single-hop): this recognises only DIRECT producers, not a route INTO `bus`
// as production. So a multi-hop chain A->B->C is conservatively REJECTED (the B->C
// route sees no producer on B) — never wrongly accepted. Transitive multi-hop
// reachability is a P2b+ item; the cycle graph already spans gateways for -011.
fn signal_produced_on(s System, sig string, bus string) bool {
	for ss in s.signals {
		if ss.name == sig && ss.bus == bus {
			return true
		}
	}
	b := s.bus_by_name(bus) or { return false }
	for n in s.nodes {
		if bus in n.buses && sig in (n.view.produces[b.interface] or { []string{} }) {
			return true
		}
	}
	return false
}

// dbc_frame_of returns the DBC message on `bus` that carries `sig` as an SG_, or
// none if the bus has no DBC, the DBC won't load, or `sig` is absent / ambiguous
// (in >1 frame — sysgen's frame_of_signal rejects that; here we just decline to
// pick one). Used to resolve the destination frame for a route's ownership check.
fn dbc_frame_of(s System, bus Bus, sig string) ?string {
	if bus.dbc == '' {
		return none
	}
	path := if os.is_abs_path(bus.dbc) { bus.dbc } else { os.join_path(s.dir, bus.dbc) }
	db := candb.load_dbc_file(path) or { return none }
	mut hit := ?string(none)
	for m in db.messages {
		for sg in m.signals {
			if sg.name == sig {
				if hit != none {
					return none // ambiguous
				}
				hit = m.name
				break
			}
		}
	}
	return hit
}

// dbc_frame_ident returns a stable "id:ext" key for the DBC message named `frame`
// on `bus` — its ON-WIRE identity. Ownership must compare CAN identity, not the
// message NAME: candb accepts two differently-named BO_ at one CAN id, so a name
// compare would miss a genuine two-writer collision on that id.
fn dbc_frame_ident(s System, bus Bus, frame string) ?string {
	if bus.dbc == '' {
		return none
	}
	path := if os.is_abs_path(bus.dbc) { bus.dbc } else { os.join_path(s.dir, bus.dbc) }
	db := candb.load_dbc_file(path) or { return none }
	for m in db.messages {
		if m.name == frame {
			return '${m.id}:${m.ext}'
		}
	}
	return none
}

// dbc_sig_frame_ident resolves the frame carrying `sig` on `bus` to its "id:ext".
fn dbc_sig_frame_ident(s System, bus Bus, sig string) ?string {
	fr := dbc_frame_of(s, bus, sig)?
	return dbc_frame_ident(s, bus, fr)
}

// signal_consumed_on: does a node on `bus` consume `sig`? Dissolved = an FB read;
// authored = view.consumes (keyed by interface).
fn signal_consumed_on(s System, sig string, bus string) bool {
	b := s.bus_by_name(bus) or { return false }
	for n in s.nodes {
		if bus !in n.buses {
			continue
		}
		if sig in n.view.fb_reads {
			return true
		}
		if sig in (n.view.consumes[b.interface] or { []string{} }) {
			return true
		}
	}
	return false
}

// signal_routed_from reports whether a SIGNAL route carries `sig` OUT of `bus`
// to a destination that has a consumer (so a producer here is "used" by the
// gateway even if no local node consumes it).
fn signal_routed_from(s System, sig string, bus string) bool {
	for r in s.routes {
		if r.from != bus || r.signal != sig {
			continue
		}
		if signal_consumed_on(s, sig, r.to) {
			return true
		}
	}
	return false
}

// error_count / has_errors — CLI helpers.
pub fn error_count(issues []Issue) int {
	mut n := 0
	for i in issues {
		if i.severity == .error {
			n++
		}
	}
	return n
}

// check_someip_signal_frames: on a someip bus the SYSTEM owns the event layout, because there is
// no DBC to own it. Every signal on such a bus must be carried by exactly one system [[frame]],
// every frame must name only declared signals of its own bus, and event ids must be unique per
// service — the receive envelope dispatches on the id, so two events sharing one is a silent
// mis-delivery rather than a decode error (#245, REQ-TOPO-003).
fn check_someip_signal_frames(s System) []Issue {
	mut issues := []Issue{}
	mut carrier := map[string]string{} // signal -> the frame carrying it
	for fr in s.frames {
		b := s.bus_by_name(fr.bus) or {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'frame "${fr.name}": bus "${fr.bus}" is not a declared [bus.*]'
			}
			continue
		}
		if b.kind != 'someip' {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'frame "${fr.name}": bus "${fr.bus}" is kind = "${b.kind}" — a system [[frame]] declares a SOME/IP event; a CAN frame\'s layout comes from that bus\'s dbc'
			}
			continue
		}
		if fr.has_id && !fr.id_int {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'frame "${fr.name}": `id` must be an integer — 32769.5 truncates to the perfectly valid event id 0x8001, silently changing the identity on the wire'
			}
		}
		if !fr.has_id {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'frame "${fr.name}": a someip event needs an `id` — it is what the receive envelope dispatches on'
			}
		}
		// RANGE BEFORE NARROWING. A SOME/IP header carries the event id as u16 and the E2E
		// data id likewise; u32() had already truncated an out-of-range value into a
		// legal-looking one, which then passed the generated config's own 16-bit check and
		// transmitted under an id the system never declared (codex on #245).
		id_key := cfgschema.system.key('sys_frame', 'id')
		if fr.has_id && !id_key.in_range(fr.id_raw) {
			// The class bit, not just the width: a signal frame is an EVENT (bit 15 set), and
			// the generated gate says so too — checking only 16 bits let syscheck report OK on
			// a config sysgen then refused (codex on #245).
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'frame "${fr.name}": id ${fr.id_raw} is not a SOME/IP event id — a signal frame is an event, so bit 15 is set (0x${id_key.min:X}..0x${id_key.max:X}); methods own 0x0001..0x7FFF'
			}
		}
		if fr.has_group {
			why := ecumodel.group_problem(fr.group)
			if why != '' {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'frame "${fr.name}": group "${fr.group}" ${why}'
				}
			}
		}
		for k in fr.unknown_keys {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'frame "${fr.name}": unknown key "${k}" — lowering copies only what it recognises, so a typo here would silently mean the feature is absent (an "e2ee" table = no E2E)'
			}
		}
		if fr.has_e2e {
			if !fr.has_e2e_data_id {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'frame "${fr.name}": its `e2e` table has no `data_id` — 0 is a legal id, so a defaulted one is indistinguishable from a declared one once lowered'
				}
			} else if !fr.e2e_data_id_int {
				// .i64() coerces a string to 0 — a legal identity — so the type error would
				// survive lowering as an explicit numeric 0 that nothing downstream can
				// recognise as a mistake (codex on #245).
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'frame "${fr.name}": e2e data_id must be an integer'
				}
			} else if !fr.e2e_counter_int || !fr.e2e_crc_int {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'frame "${fr.name}": e2e counter_pos/crc_pos must be integers — a fraction truncates to a VALID offset (1.5 -> 1), and the lowered integer is then indistinguishable from an authored one'
				}
			} else if !cfgschema.system.key('sys_frame_e2e', 'data_id').in_range(fr.e2e_data_id_raw) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'frame "${fr.name}": e2e data_id ${fr.e2e_data_id_raw} does not fit 16 bits'
				}
			}
			// The TRAILER POSITIONS narrow the same way: 4294967303 became 7, a legal offset
			// for the reference payload, silently relocating the counter.
			if !cfgschema.system.key('sys_frame_e2e', 'counter_pos').in_range(fr.e2e_counter_raw) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'frame "${fr.name}": e2e counter_pos ${fr.e2e_counter_raw} is not a byte offset in the payload'
				}
			}
			if !cfgschema.system.key('sys_frame_e2e', 'crc_pos').in_range(fr.e2e_crc_raw) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'frame "${fr.name}": e2e crc_pos ${fr.e2e_crc_raw} is not a byte offset in the payload'
				}
			}
			// the receiver's sender-loss timeout (REQ-E2E-002): required, as loom2v requires it on
			// the receiving node, and longer than the sender's own cycle — at or below it the
			// timeout fires between healthy frames and every value is withheld as late
			to_key := cfgschema.system.key('sys_frame_e2e', 'timeout_ms')
			if fr.tx_mode == 'event' {
				// an event-only producer is silent while its value does not change, so the
				// receiver's sender-loss timeout would report a healthy sender as lost
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'frame "${fr.name}": an E2E-protected event needs a heartbeat — tx mode "cyclic" or "mixed" — or the receiver\'s sender-loss timeout fires while an unchanged value goes unsent'
				}
			} else if !fr.has_e2e_timeout {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'frame "${fr.name}": e2e has no timeout_ms — the receiving node needs E2E\'s own sender-loss timeout (REQ-E2E-002)'
				}
			} else if !fr.e2e_timeout_int || !to_key.in_range(fr.e2e_timeout_raw) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'frame "${fr.name}": e2e timeout_ms ${fr.e2e_timeout_raw} is not a timeout in ms (${to_key.min}..${to_key.max})'
				}
			} else if cyc := someip_send_cycle_ms(fr) {
				if fr.e2e_timeout_raw <= cyc {
					issues << Issue{
						severity: .error
						req:      'REQ-TOPO-003'
						msg:      'frame "${fr.name}": e2e timeout_ms ${fr.e2e_timeout_raw} is not longer than its cycle (${cyc} ms) — it would fire between healthy frames'
					}
				}
			}
		}
		// The EVENT owns the cadence on a someip bus: it is the unit that goes on the wire, and
		// several signals share one. A signal-level cycle_ms would be accepted by the CAN-shaped
		// checks and then lowered nowhere, leaving loom2v's default in its place.
		for sg in fr.signals {
			sig := s.signal_by_name(sg) or { continue }
			if sig.has_cycle_ms {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'signal "${sg}": carries cycle_ms on a someip bus — the EVENT is what transmits, so declare the cadence in frame "${fr.name}"\'s `tx` table'
				}
			}
			if sig.has_rx_timeout {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'signal "${sg}": carries rx_timeout_ms on a someip bus — the receiver judges the EVENT, by frame "${fr.name}"\'s e2e timeout_ms'
				}
			}
		}
		// Timings narrow through int() too: 4294967396 wrapped to 100 and silently became the
		// cadence, inside the generated gate's own 1..1_000_000 ms bounds (codex on #245).
		if fr.has_tx && !fr.tx_is_table {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'frame "${fr.name}": `tx` must be a table — a scalar or array reads as an EMPTY one, which lowers to `tx = { }` and the node gate then applies its default cyclic 100ms, a cadence nobody authored'
			}
		}
		if fr.has_cycle_ms && !fr.cycle_ms_int {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'frame "${fr.name}": tx cycle_ms must be an integer — .i64() drops the fraction, so 300.5 would lower as a perfectly legal 300 and nothing downstream could tell'
			}
		}
		if fr.has_min_delay_ms && !fr.min_delay_ms_int {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'frame "${fr.name}": tx min_delay_ms must be an integer — .i64() drops the fraction, so the lowered value would differ from the authored one'
			}
		}
		cyc_key := cfgschema.system.key('sys_frame_tx', 'cycle_ms')
		gap_key := cfgschema.system.key('sys_frame_tx', 'min_delay_ms')
		if fr.has_cycle_ms && !cyc_key.in_range(fr.cycle_ms_raw) {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'frame "${fr.name}": tx cycle_ms ${fr.cycle_ms_raw} is outside ${cyc_key.min}..${cyc_key.max}'
			}
		}
		if fr.has_min_delay_ms && !gap_key.in_range(fr.min_delay_ms_raw) {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'frame "${fr.name}": tx min_delay_ms ${fr.min_delay_ms_raw} is outside ${gap_key.min}..${gap_key.max}'
			}
		}
		// NOTE: the derived payload is NOT measured here. Its size, its alignment and the E2E
		// trailer's exact offsets are lowered VERBATIM into the node config, where
		// ecumodel.validate owns them (and measures more than this layer could -- it checks the
		// ALIGNED in-memory struct against the IOC slot, not just the packed wire sum). syscheck
		// lowers and runs that gate, so restating those rules here only built a second, partial
		// copy to drift (#277). What stays below is what lowering DESTROYS: the raw authored
		// values, which narrowing turns into legal-looking ones the node gate can never question.
		if fr.signals.len == 0 {
			// Generation only discovers a frame while walking its member signals, so a frame
			// carrying none is emitted into NO node — a system-declared event that silently
			// does not exist, rather than a contract anything holds (codex on #245).
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'frame "${fr.name}": declares no `signals` — an event with an empty payload is lowered into no node at all'
			}
		}
		for sg in fr.signals {
			sig := s.signal_by_name(sg) or {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'frame "${fr.name}": names signal "${sg}", which is not declared at system scope'
				}
				continue
			}
			if sig.bus != fr.bus {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'frame "${fr.name}" (bus "${fr.bus}") carries signal "${sg}", which rides bus "${sig.bus}"'
				}
				continue
			}
			if prev := carrier[sg] {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'signal "${sg}" is carried by both "${prev}" and "${fr.name}" — one event per signal, or the producer would transmit it twice'
				}
			} else {
				carrier[sg] = fr.name
			}
		}
	}
	// id uniqueness, per bus
	mut id_of := map[string]string{}
	for fr in s.frames {
		if !fr.has_id {
			continue
		}
		key := '${fr.bus}|0x${fr.id.hex()}'
		if prev := id_of[key] {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'frames "${prev}" and "${fr.name}" both use event id 0x${fr.id.hex()} on bus "${fr.bus}" — the envelope dispatches on the id'
			}
		} else {
			id_of[key] = fr.name
		}
	}
	// every someip signal must have a carrier, and must NAME it: the one-owner-per-frame and
	// one-cadence-per-frame checks are keyed on sig.frame, so a someip signal that omits it
	// would slip past them and let two producers share an event (self-review on #245).
	for sig in s.signals {
		b := s.bus_by_name(sig.bus) or { continue }
		if b.kind != 'someip' {
			continue
		}
		if own := carrier[sig.name] {
			if sig.frame == '' {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'signal "${sig.name}": rides event "${own}" but declares no `frame` — the single-writer and cadence checks are keyed on it'
				}
			} else if sig.frame != own {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'signal "${sig.name}": declares frame "${sig.frame}" but event "${own}" is the one carrying it'
				}
			}
		}
		if sig.name !in carrier {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-003'
				msg:      'signal "${sig.name}" rides someip bus "${sig.bus}" but no [[frame]] carries it — a service event is what puts it on the wire (a CAN signal names its dbc frame instead)'
			}
		}
	}
	return issues
}

// carries_struct: does this signal ride a carrier whose payload is a struct rather than a scalar?
// True for a someip event, false for a DBC frame's signal — which is what decides whether more
// than one value field is legal (#245).
fn carries_struct(s System, sig SysSignal) bool {
	b := s.bus_by_name(sig.bus) or { return false }
	return b.kind == 'someip'
}

// check_someip_segment: what a LOWERED someip bus must look like. The generated bridge has no
// service discovery — every datagram goes to a configured static address — so an EVENT is
// point-to-point, one producer and one receiver, each the other's peer for it, unless it names a
// multicast `group`: the address is then the group's, and every member that reads it receives it.
// A segment of two is the original shape (#245); a larger one is several such events sharing one
// service, each member lowered with a `peer` per event whose partner is not its default one
// (h735_node publishes to the bench beside telem, rung 6). That is not a simplification of the model,
// it is what the target can express.
fn check_someip_segment(s System) []Issue {
	mut issues := []Issue{}
	for b in s.buses {
		if b.kind != 'someip' {
			continue
		}
		// the service's members; every node on the segment, plain IP hosts too, for its addresses
		members := s.someip_members(b.name)
		on_seg := s.nodes.filter(b.name in it.buses)
		if !b.has_version {
			// 0 is a legal interface version, so an omitted one is indistinguishable from a
			// declared one the moment it is written into the generated [someip] (codex #245).
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'bus "${b.name}": kind = "someip" needs a `version` — it is half the contract members are held to, and 0 is a legal value, so an omitted one becomes a real wire version once lowered'
			}
		}
		mut fname_of := map[string]string{}
		for fr in s.frames {
			if fr.bus != b.name {
				continue
			}
			key := snake(fr.name)
			if prev := fname_of[key] {
				// Lowering keys emitted frames by NAME, so a duplicate is suppressed while its
				// signals are still emitted — the signal then rides no frame and only the
				// generated gate notices. Identifiers are snake()d, so the collision is there.
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-003'
					msg:      'bus "${b.name}": frames "${prev}" and "${fr.name}" have the same generated name "${key}" — one of them would be lowered into nothing while its signals still are'
				}
			} else {
				fname_of[key] = fr.name
			}
		}
		for n in members {
			// A segment member MAY also sit on CAN: as a LEAF on one CAN bus (nodes/tester_node: an LED on
			// can_net, h735_node's events on eth_net), or as a CAN<->CAN route GATEWAY (nodes/h735_node:
			// can_net<->canfd_net, plus its own events on eth_net). Both are lowered with both halves. What is
			// still refused is a member on several CAN buses that routes nothing — check_dissolved_nodes
			// refuses that shape for every node — and a route that TOUCHES the segment (check_routes):
			// a SOME/IP<->CAN gateway needs a translating bridge, which is its own rung.
			mut can_buses := 0
			for bn in n.buses {
				if bb := s.bus_by_name(bn) {
					if bb.kind != 'someip' {
						can_buses++
					}
				}
			}
			if can_buses > 1 && !is_route_gateway(s, n.name) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'node "${n.name}": is a member of someip bus "${b.name}" and sits on ${can_buses} CAN buses but routes nothing between them — a member carries one CAN bus as a leaf, or several as a CAN route gateway'
				}
			}
		}
		// Per node, before the member count below ends the segment's checks: what is wrong with one
		// node is reported whatever is wrong with the segment. A member's port first...
		port_key := cfgschema.system.key('sys_endpoint', 'port')
		for n in members {
			if n.has_endpoint && !n.has_port {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'node "${n.name}": its `endpoint` has no `port` — the generated [someip] needs one, and 0 is not a UDP port'
				}
			} else if n.has_endpoint && !port_key.in_range(n.port_raw) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'node "${n.name}": endpoint port ${n.port_raw} is outside ${port_key.min}..${port_key.max}'
				}
			}
			if n.has_port && !n.port_int {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'node "${n.name}": endpoint `port` must be an integer — 30490.5 truncates to a valid, DIFFERENT port, and the lowered integer reads as authored'
				}
			}
		}
		// ...then every node on the segment, plain IP hosts too: its address and its NM allocation
		mut addr_of := map[string]string{}
		for n in on_seg {
			if n.has_host && n.endpoint == '' {
				continue // an unresolved `host`: check_subnets says why
			}
			if !n.has_endpoint || n.endpoint == '' {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'node "${n.name}": is on someip bus "${b.name}" but declares no `endpoint` — a someip segment has no shared wire, so the address is the NODE\'s identity and the peer is derived from it'
				}
				continue
			}
			if prev := addr_of[canon_addr(n.endpoint)] {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'bus "${b.name}": nodes "${prev}" and "${n.name}" both answer at "${n.endpoint}" — one address per node on a segment'
				}
			} else {
				addr_of[canon_addr(n.endpoint)] = n.name
			}
			// NM is a CAN cluster protocol: there is no someip NM. But a LEAF that also sits on
			// a CAN bus needs its cluster allocation — its CAN traffic must observe coordinated
			// sleep like any other member's, and the lowering emits the [nm] against that CAN
			// bus. So refuse `nm` only for a member with no CAN carrier at all; otherwise the
			// mixed-carrier topology would be impossible on an NM-managed CAN network.
			mut can_carrier := false
			for bn in n.buses {
				if bb := s.bus_by_name(bn) {
					if bb.kind != 'someip' {
						can_carrier = true
					}
				}
			}
			if n.has_nm_alloc && !can_carrier {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'node "${n.name}": is on someip bus "${b.name}" only, and declares `nm` — network management is a CAN cluster protocol; a segment-only member has no NM'
				}
			}
		}
		if members.len < 2 {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'bus "${b.name}": kind = "someip" has ${members.len} member(s) — a lowered segment needs a far end: the generated bridge sends its events to static addresses (no service discovery). Declare the far end as a node (the bench tool is one, like `tester_node` on a CAN bus)'
			}
			continue
		}
		// The generated bridge sends each datagram to one static address (no service discovery):
		// its one receiver's, or the multicast group's, which any number may join. And it arrives
		// WHOLE — one datagram, one payload, its signals at fixed offsets — so a receiver must
		// read ALL of them. A partial subscriber cannot be lowered: dropping the unread signals
		// would shift the offsets of the ones it does read, and declaring them anyway creates rx
		// channels with no reading handler, which the generated-config gate rejects (codex on #245).
		mut group_of := map[string]SysFrame{} // a group -> the first event sent to it
		for fr in s.frames {
			if fr.bus != b.name || fr.signals.len == 0 {
				continue
			}
			if s.someip_event_producer(fr) == '' {
				continue // none of its signals is declared — check_someip_signal_frames says so
			}
			receivers := s.someip_event_receivers(fr)
			if receivers.len == 0 {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-001'
					msg:      'bus "${b.name}": no member receives event "${fr.name}" — on a segment of ${members.len} members its receiver is the one whose FBs read its signals, and the generated bridge needs that one address to send it to'
				}
				continue
			}
			if receivers.len > 1 && !fr.has_group {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'bus "${b.name}": event "${fr.name}" is read by ${receivers.len} members (${receivers.join(', ')}) and is sent to one address (no service discovery) — give it a multicast `group` (e.g. "239.77.0.1:30490"), which they all join, or leave it one receiver'
				}
				continue
			}
			if fr.has_group {
				// a member of a group gets everything sent to it, and counts what it does not route as
				// a drop — the count that says something is wrong on the segment
				if first := group_of[fr.group] {
					others := s.someip_event_receivers(first)
					if others != receivers {
						issues << Issue{
							severity: .error
							req:      'REQ-TOPO-005'
							msg:      'bus "${b.name}": events "${first.name}" and "${fr.name}" are both sent to group ${fr.group} but received by different members (${others.join(', ')} / ${receivers.join(', ')}) — whoever joins a group gets every event sent to it, so give one of them a group of its own'
						}
					}
				} else {
					group_of[fr.group] = fr
				}
			}
			for n in members {
				if n.name !in receivers {
					continue
				}
				for sg in fr.signals {
					if sg !in n.view.fb_reads {
						issues << Issue{
							severity: .error
							req:      'REQ-TOPO-001'
							msg:      'node "${n.name}": receives event "${fr.name}" but no FB reads "${sg}" — a someip event arrives whole, at fixed offsets, so every signal it carries must be consumed'
						}
					}
				}
			}
		}
		// Every member needs a peer: the bridge it is lowered into sends to, and accepts from, a
		// static address. On a segment of two that is the other member; on a larger one it is
		// whoever an event connects it to — a member no event reaches has nobody to talk to.
		for n in members {
			partners := s.someip_partners(n, b.name)
			if partners.len == 0 {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-001'
					msg:      'node "${n.name}": is a member of someip bus "${b.name}" but exchanges no event with any other member — on a segment of ${members.len} its peer is whoever an event connects it to, and it has none'
				}
			}
			// An RPC (the [shell] on the segment) is answered to, and accepted only from, the
			// node's DEFAULT peer — on a member with several partners that is merely the first
			// event's partner in [[frame]] order, which says nothing about who the client is. A
			// partner only a group's event connects it to is not a candidate where there is another.
			unicast := s.someip_unicast_partners(n, b.name)
			clients := if unicast.len > 0 { unicast } else { partners }
			if clients.len > 1 && n.view.shell_on && n.view.shell_bus == 'eth0' {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'node "${n.name}": serves its [shell] over SOME/IP but exchanges events with ${clients.len} members of bus "${b.name}" (${clients.join(', ')}) — an RPC is answered to the node\'s one default peer, and with several partners nothing declares which one is the client'
				}
			}
		}
	}
	return issues
}

// check_endpoint_carrier: an `endpoint` is the node's network identity — its SOME/IP endpoint on
// a segment, and the address its `doip` server answers at. On a node with neither the CAN lowering
// drops it entirely, so an authored network identity — a node given the wrong bus, or a SOME/IP
// block copied onto a CAN member — would look effective and be dead (codex on #245).
// check_node_name_is_an_identifier: a node's name becomes a FILE PATH -- sysgen writes
// gen-<name>.toml -- so a name carrying path separators or `..` escapes the output directory
// and overwrites whatever sits at the resolved name. That was always true of the in-tree
// output; syscheck's scratch lowering made it easy to reach (codex on #279). Names also become
// generated identifiers, so this is the right shape to demand anyway.
fn check_node_name_is_an_identifier(s System) []Issue {
	mut issues := []Issue{}
	for n in s.nodes {
		mut ok := n.name.len > 0
		for i, c in n.name {
			is_alpha := (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || c == `_`
			is_digit := c >= `0` && c <= `9`
			if !(is_alpha || (is_digit && i > 0)) {
				ok = false
				break
			}
		}
		if !ok {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-001'
				msg:      'node name "${n.name}" is not an identifier ([A-Za-z_][A-Za-z0-9_]*) — it becomes a generated file name (gen-<name>.toml) and generated code identifiers, so a path separator or ".." would write outside the output directory'
			}
		}
	}
	return issues
}

fn check_endpoint_carrier(s System) []Issue {
	mut issues := []Issue{}
	for n in s.nodes {
		// one endpoint, so one segment: the lowering emits ONE [bus.eth0] + [someip] per node, and
		// a second segment's events would be dropped on the floor (a gateway lowered the last one)
		mut segs := []string{}
		for bn in n.buses {
			if b := s.bus_by_name(bn) {
				if b.kind == 'someip' {
					segs << bn
				}
			}
		}
		if segs.len > 1 {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": is a member of ${segs.len} someip buses (${segs.join(', ')}) — a node has one endpoint and is lowered with one [someip], so it offers one service on one segment'
			}
		}
		if !n.has_endpoint {
			continue
		}
		mut on_someip := false
		for bn in n.buses {
			if b := s.bus_by_name(bn) {
				if b.kind == 'someip' {
					on_someip = true
				}
			}
		}
		if !on_someip && !n.has_doip {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": declares an `endpoint` but is on no someip bus and serves no `doip` — an endpoint is the node\'s network identity, and with neither the lowering drops it, so it would be dead configuration that looks effective'
			}
		} else if !on_someip && n.has_port {
			// a DoIP-only node: the address is DoIP's, and DoIP's port is ISO 13400's own
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": its `endpoint` has a `port` but it is on no someip bus — the port is where a SOME/IP member listens; DoIP always answers on 13400, so this one would be dead configuration'
			}
		}
	}
	return issues
}

// check_ip_hosts: `someip = false` makes a node a plain IP host on its someip segment — an address
// on the network and nothing else (system_full's OTA gateway). What would make that untrue is
// refused: a `port` (where a SOME/IP member listens), a `netmask` or `gateway` nothing lowers (a
// DoIP entity's [doip] carries them), a signal on the segment it produces or reads (only a member
// exchanges events), and the key on a node on no segment, where it says nothing.
fn check_ip_hosts(s System) []Issue {
	mut issues := []Issue{}
	for n in s.nodes {
		if n.someip_bad {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": endpoint `someip` must be a boolean — false makes the node a plain IP host on its segment'
			}
			continue
		}
		if n.someip == none {
			continue
		}
		segs := n.buses.filter(is_someip_bus(s, it))
		if segs.len == 0 {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": its endpoint sets `someip` but it is on no someip bus — the key says whether a node on a segment speaks SOME/IP there, and off one it would be dead configuration'
			}
			continue
		}
		if !n.ip_host() {
			continue
		}
		if n.has_port {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": its endpoint has a `port` but says `someip = false` — the port is where a SOME/IP member listens, and a plain IP host has none, so it would be dead configuration'
			}
		}
		if !n.has_doip && ((n.endpoint_netmask != none && !n.netmask_from_subnet)
			|| n.endpoint_gateway != none) {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": its endpoint configures a netmask or gateway but says `someip = false` — a plain IP host brings no network up here (only a member\'s [bus.eth0] or a DoIP entity\'s [doip] carries them), so they would be dead configuration'
			}
		}
		for sig in s.signals {
			if sig.bus !in segs || (sig.producer != n.name && sig.name !in n.view.fb_reads) {
				continue
			}
			verb := if sig.producer == n.name { 'produces' } else { 'reads' }
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": ${verb} signal "${sig.name}" on someip bus "${sig.bus}" but says `someip = false` — only a SOME/IP member exchanges events; a plain IP host is an address on the segment and nothing more'
			}
		}
	}
	return issues
}

// someip_send_cycle_ms is how often a someip frame's producer sends it when nothing changes: its
// cycle_ms, else loom2v's 100 ms default for a cyclic or mixed frame (a frame with no tx at all
// is cyclic). None for an event-only frame, which has no cadence to compare a timeout with.
fn someip_send_cycle_ms(fr SysFrame) ?i64 {
	if fr.has_cycle_ms {
		return fr.cycle_ms_raw
	}
	if fr.tx_mode in ['', 'cyclic', 'mixed'] {
		return 100
	}
	return none
}

// check_doip: `doip = { logical = 0x07A0 }` on a [[node]] lowers into its [doip] — the node's
// one diagnostic server, reachable over DoIP (ISO 13400) at its endpoint address. What the node
// gate (loom2v validate_doip) would refuse only once the node is BUILT is refused here, where
// the system can still say which node and why — its addresses, its policy, and REQ-NET-012's
// service table and bench key (doipcfg, the one rule both apply; a DID's own write gate is the
// node gate's, since the system model does not read [[did]]) — and what no single node can see —
// two nodes answering one logical address — is refused only here.
fn check_doip(s System) []Issue {
	mut issues := []Issue{}
	mut logical_of := map[u32]string{}
	for ni, n in s.nodes {
		if !n.has_doip {
			continue
		}
		for k in n.doip_unknown {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": doip has unknown key "${k}" — it takes `logical` (the entity address) and optionally `functional`, ${doipcfg.keys().map('`' + it + '`').join(', ')}'
			}
		}
		issues << check_doip_policy(n)
		// REQ-NET-012: no change of ECU state for an unauthenticated network tester
		mut net012 := doipcfg.service_refusals(n.view.uds_table, n.view.uds_rows)
		net012 << doipcfg.did_refusals(n.view.uds_rows, n.view.did_writes)
		hand := doipcfg.handoff_refusal(n.view.boot, n.view.uds_handoff_security)
		if hand != '' {
			net012 << hand
		}
		bench := doipcfg.bench_key_refusal(n.view.uds_security_key, n.view.uds_auth_reference,
			n.doip_policy.allow_bench_key)
		if bench != '' {
			net012 << bench
		}
		for why in net012 {
			issues << Issue{
				severity: .error
				req:      'REQ-NET-012'
				msg:      'node "${n.name}": declares `doip`, but its ecu.toml ${why}'
			}
		}
		if !n.has_doip_logical {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": doip needs `logical` — the DoIP entity address a tester routes to (0x0001..0x0DFF or 0x1000..0x7FFF)'
			}
		} else if !n.doip_logical_int {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": doip `logical` must be an integer — a fraction truncates to a valid, DIFFERENT address'
			}
		} else if !((n.doip_logical_raw >= 0x0001 && n.doip_logical_raw <= 0x0DFF)
			|| (n.doip_logical_raw >= 0x1000 && n.doip_logical_raw <= 0x7FFF)) {
			// ISO 13400-2: 0x0E00..0x0FFF are testers' addresses, 0xE000.. functional ones
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": doip logical address 0x${n.doip_logical_raw.hex()} is not an entity address (0x0001..0x0DFF or 0x1000..0x7FFF; 0x0E00..0x0FFF are testers\')'
			}
		} else if prev := logical_of[n.doip_logical] {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-002'
				msg:      'doip logical address 0x${n.doip_logical.hex()} shared by "${prev}" and "${n.name}" — a tester routes by it, so it names one entity'
			}
		} else {
			logical_of[n.doip_logical] = n.name
		}
		if n.has_doip_functional {
			fa_key := cfgschema.system.key('sys_doip', 'functional')
			if !n.doip_functional_int {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'node "${n.name}": doip `functional` must be an integer'
				}
			} else if !fa_key.in_range(n.doip_functional_raw) {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-005'
					msg:      'node "${n.name}": doip functional address 0x${n.doip_functional_raw.hex()} is outside the functional range 0x${fa_key.min:X}..0x${fa_key.max:X}'
				}
			}
		}
		if n.has_host && n.endpoint == '' {
			// an unresolved `host`: check_subnets says why
		} else if !n.has_endpoint || n.endpoint == '' {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": declares `doip` but no `endpoint` — the address DoIP answers at is the node\'s endpoint address, declared once'
			}
		} else if netcfg.parse(n.endpoint) == none {
			// a host of its subnet, the rest of the rule: check_endpoint_net
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": its endpoint address "${n.endpoint}" is not a host address DoIP can bring up (not a dotted quad)'
			}
		} else if n.has_port && n.port_raw == 13400 {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": endpoint port 13400 is DoIP\'s (UDP 13400, ISO 13400) on a node that serves `doip` — pick another SOME/IP port'
			}
		}
		// one address per node on the network DoIP answers on — a segment checks its own members,
		// but a DoIP-only node is on no segment, so nothing else would see the clash
		for oi, o in s.nodes {
			if oi == ni || (o.has_doip && oi > ni) || !o.has_endpoint || n.endpoint == ''
				|| canon_addr(o.endpoint) != canon_addr(n.endpoint)
				|| n.buses.any(it in o.buses && is_someip_bus(s, it)) {
				continue
			}
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-002'
				msg:      'nodes "${n.name}" and "${o.name}" both answer at "${n.endpoint}" — DoIP brings that address up on the network, so it names one node'
			}
		}
		// the server DoIP carries is the node's ONE diagnostic server: its [isotp] connection,
		// on the ids the system allocates it (diag)
		if n.diag.req == 0 && n.diag.rsp == 0 {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": declares `doip` but has no `diag` allocation — DoIP carries the node\'s diagnostic server, which the system addresses by its diag ids'
			}
		}
		if n.view.isotp_conns.len != 1 {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": declares `doip` but its ecu.toml has ${n.view.isotp_conns.len} [isotp] connection(s) — DoIP carries the node\'s ONE diagnostic server, so declare its [uds] server and its [isotp] connection'
			}
		}
		if !n.view.is_threadx {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": declares `doip` but is not a threadx target — DoIP runs on NetX (driver/eth/doip_netx.c); a host or bare-metal node has none'
			}
		}
	}
	return issues
}

// check_doip_routes: a DoIP gateway's routes (REQ-NET-019) — each a CAN node on a bus the gateway
// sits on, addressed by its diag `logical` (unique among every logical address, as an entity's
// is), whose [isotp] answers on the diag ids the gateway forwards to; and a diag `logical` some
// gateway routes to, or it names nothing a tester could reach.
fn check_doip_routes(s System) []Issue {
	mut issues := []Issue{}
	mut logical_of := map[u32]string{} // every entity's and routed node's logical address
	for n in s.nodes {
		if n.has_doip && n.has_doip_logical && n.doip_logical_int {
			logical_of[n.doip_logical] = n.name
		}
	}
	mut routed_by := map[string]string{} // routed node -> the gateway routing to it
	for gw in s.nodes {
		if gw.doip_routes_bad {
			issues << Issue{
				severity: .error
				req:      'REQ-NET-019'
				msg:      'node "${gw.name}": doip `routes` must be a list of node names'
			}
			continue
		}
		if gw.doip_routes.len == 0 {
			continue
		}
		if gw.doip_routes.len > doip.max_routes {
			issues << Issue{
				severity: .error
				req:      'REQ-NET-019'
				msg:      'node "${gw.name}": doip `routes` names ${gw.doip_routes.len} nodes — a gateway routes to at most ${doip.max_routes}'
			}
		}
		for i, name in gw.doip_routes {
			where := 'node "${gw.name}": doip route to "${name}"'
			if name in gw.doip_routes[..i] {
				issues << Issue{
					severity: .error
					req:      'REQ-NET-019'
					msg:      '${where} is listed twice'
				}
				continue
			}
			if name == gw.name {
				issues << Issue{
					severity: .error
					req:      'REQ-NET-019'
					msg:      '${where}: a gateway answers its own address itself'
				}
				continue
			}
			t := s.node_by_name(name) or {
				issues << Issue{
					severity: .error
					req:      'REQ-NET-019'
					msg:      '${where}: no such node'
				}
				continue
			}
			if prev := routed_by[name] {
				issues << Issue{
					severity: .error
					req:      'REQ-NET-019'
					msg:      '${where}: "${prev}" routes to it already — a tester names one way to a node'
				}
				continue
			}
			routed_by[name] = gw.name
			if t.has_doip {
				issues << Issue{
					severity: .error
					req:      'REQ-NET-019'
					msg:      '${where}: it is a DoIP entity itself — a tester reaches it at its own endpoint'
				}
				continue
			}
			if s.routed_bus(gw, t) == none {
				on := if b := s.diag_bus(t) { 'bus "${b.name}"' } else { 'no bus this system can tell' }
				issues << Issue{
					severity: .error
					req:      'REQ-NET-019'
					msg:      '${where}: its diagnostic server ([isotp]) is on ${on}, and the gateway is not — it forwards on the bus the node\'s server listens on'
				}
			}
			if t.diag.req == 0 && t.diag.rsp == 0 {
				issues << Issue{
					severity: .error
					req:      'REQ-NET-019'
					msg:      '${where}: it has no `diag` allocation — the gateway forwards to its diag request id and listens on its response id'
				}
				continue
			}
			if !t.diag.has_logical {
				issues << Issue{
					severity: .error
					req:      'REQ-NET-019'
					msg:      '${where}: its `diag` has no `logical` — the address a tester names it by'
				}
			} else if !t.diag.logical_int {
				issues << Issue{
					severity: .error
					req:      'REQ-NET-019'
					msg:      'node "${t.name}": diag `logical` must be an integer — a fraction truncates to a valid, DIFFERENT address'
				}
			} else if !((t.diag.logical_raw >= 0x0001 && t.diag.logical_raw <= 0x0DFF)
				|| (t.diag.logical_raw >= 0x1000 && t.diag.logical_raw <= 0x7FFF)) {
				issues << Issue{
					severity: .error
					req:      'REQ-NET-019'
					msg:      'node "${t.name}": diag logical address 0x${t.diag.logical_raw.hex()} is not an entity address (0x0001..0x0DFF or 0x1000..0x7FFF; 0x0E00..0x0FFF are testers\')'
				}
			} else if prev := logical_of[t.diag.logical] {
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-002'
					msg:      'logical address 0x${t.diag.logical.hex()} shared by "${prev}" and "${t.name}" — a tester routes by it, so it names one node'
				}
			} else {
				logical_of[t.diag.logical] = t.name
			}
			// what the gateway forwards to is what the node's server listens on
			if t.view.isotp_conns.len != 1 {
				issues << Issue{
					severity: .error
					req:      'REQ-NET-019'
					msg:      '${where}: its ecu.toml has ${t.view.isotp_conns.len} [isotp] connection(s) — routed requests need its ONE diagnostic server'
				}
			} else {
				c := t.view.isotp_conns[0]
				// the comparison of a node's server with the allocation's physical ids (REQ-TOPO-014),
				// which check_diag_conn leaves to this check for a routed node — the ids the gateway
				// forwards on: said once, with the route. Its functional id is no route's (the router
				// forwards physical requests only), so check_diag_conn says that one for every node.
				if mismatch := diag_conn_physical(t) {
					issues << Issue{
						severity: .error
						req:      'REQ-NET-019'
						msg:      '${where}: ${mismatch} — the gateway forwards to the allocation'
					}
				}
				// the gateway carries routed messages up to its own maximum: a target that exchanges
				// longer ones is reached through it only up to the gateway's — a longer request is
				// refused by the gateway's entity (REQ-CAN-TP-023), a longer answer is answered
				// responseTooLong by the gateway, and the bootloader's TransferData blocks are lowered
				// to the gateway's maximum (REQ-CAN-TP-025). The other way round nothing is lost: the
				// route carries the target's maximum ([[doip.route]] max_message, sysgen), and the
				// gateway refuses a longer request at once (diagnostic NACK 0x04) — the target would
				// refuse it on its own bus too
				gm := if gw.view.isotp_conns.len > 0 {
					gw.view.isotp_conns[0].max_len()
				} else {
					isotp.default_message
				}
				if c.max_len() > gm {
					blocks := if t.view.boot {
						'; its bootloader\'s TransferData blocks are lowered to ${gm} bytes'
					} else {
						''
					}
					issues << Issue{
						severity: .warning
						req:      'REQ-CAN-TP-023'
						msg:      '${where}: its [isotp] max_message is ${c.max_len()} and the gateway\'s ${gm} — through the gateway a request longer than ${gm} bytes is refused by the gateway\'s entity (generic NACK 0x02, the message discarded) and an answer longer than ${gm} bytes is answered responseTooLong (0x14) by the gateway${blocks}; reach it directly on its bus for longer messages'
					}
				}
			}
		}
	}
	for n in s.nodes {
		if n.diag.has_logical && n.name !in routed_by {
			issues << Issue{
				severity: .error
				req:      'REQ-NET-019'
				msg:      'node "${n.name}": diag `logical` 0x${n.diag.logical_raw.hex()} names an address no gateway routes to — name the node in a DoIP gateway\'s doip `routes`'
			}
		}
	}
	return issues
}

// diag_key: a diagnostic id as an identity — its number AND its format (an 11-bit and a 29-bit id
// of one number are two frames on the wire)
fn diag_key(id u32, ext bool) string {
	return '${id}#${ext}'
}

// id_text: an id as a refusal names it, its format said where it is 29-bit
fn id_text(id u32, ext bool) string {
	return '0x${id.hex()}' + if ext { ' (29-bit)' } else { '' }
}

// check_diag_shape: a node's diag allocation states its ids one way — req / rsp, 11-bit or with
// `ext` 29-bit, or normal fixed addressing's sa / ta — read by the reader an [isotp] is read by
// (ecumodel.diag_ids); what it refused is said here (REQ-TOPO-013)
fn check_diag_shape(s System) []Issue {
	mut issues := []Issue{}
	for n in s.nodes {
		for e in n.diag.errs {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-013'
				msg:      e
			}
		}
	}
	return issues
}

// diag_conn_physical: how a node's own diagnostic connection ([isotp]) differs from its diag
// allocation in the physical ids — request id, response id and their format — or none when they
// agree, or the node lacks either side (REQ-TOPO-014). check_diag_conn asks it of every node a
// gateway does not route to, check_doip_routes of a routed one, with the route's consequence.
fn diag_conn_physical(n Node) ?string {
	if (n.diag.req == 0 && n.diag.rsp == 0) || n.view.isotp_conns.len != 1 {
		return none
	}
	c := n.view.isotp_conns[0]
	if !c.ids_stated {
		return none // it took the allocation (lower_diag), or states nothing the gate accepts
	}
	if c.rx_id != n.diag.req || c.tx_id != n.diag.rsp || c.ext != n.diag.ext {
		return 'its [isotp] listens on ${id_text(c.rx_id, c.ext)} and answers on ${id_text(c.tx_id,
			c.ext)}, but its diag allocation is ${id_text(n.diag.req, n.diag.ext)} / ${id_text(n.diag.rsp,
			n.diag.ext)}'
	}
	return none
}

// diag_conn_functional: how a node's connection differs from its diag allocation in the functional
// id, where the allocation states one (normal fixed addressing's functional_ta) — or none
// (REQ-TOPO-014). A node's own listener, never a route's: check_diag_conn asks it of every node.
fn diag_conn_functional(n Node) ?string {
	if n.diag.functional == 0 || n.view.isotp_conns.len != 1 {
		return none
	}
	c := n.view.isotp_conns[0]
	if !c.ids_stated {
		return none // as diag_conn_physical
	}
	// the number: a format that differs is the physical ids' difference too, said there
	if c.functional_id != n.diag.functional {
		got := if c.functional_id == 0 { 'none' } else { id_text(c.functional_id, c.ext) }
		return 'its [isotp] functional id is ${got}, but its diag functional_ta makes it ${id_text(n.diag.functional,
			n.diag.ext)}'
	}
	return none
}

// check_diag_conn: a node with both a diag allocation and its own diagnostic connection serves on
// the allocation — the ids testers, gateways and blobly_net address it by (REQ-TOPO-014). The
// physical ids of a node a DoIP gateway routes to are check_doip_routes' to judge, with the
// route's consequence, so each difference is said once; its functional id is said here.
fn check_diag_conn(s System) []Issue {
	mut routed := map[string]bool{}
	for gw in s.nodes {
		for name in gw.doip_routes {
			routed[name] = true
		}
	}
	mut issues := []Issue{}
	for n in s.nodes {
		mut mismatches := []string{}
		if n.name !in routed {
			if m := diag_conn_physical(n) {
				mismatches << m
			}
		}
		if m := diag_conn_functional(n) {
			mismatches << m
		}
		for m in mismatches {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-014'
				msg:      'node "${n.name}": ${m} — a node serves on its diagnostic allocation'
			}
		}
	}
	return issues
}

// check_diag_lowered: a dissolved node's [isotp] that states no ids serves on its diag allocation,
// which sysgen lowers into it — so it needs one (REQ-TOPO-014). What it states beside the
// allocation must make a table the node gate accepts: its functional id (a normal-addressing
// allocation has none) in the allocation's format and not one of its physical ids, an `ext` only
// where it agrees with the allocation's format, and neither beside a normal fixed allocation,
// whose format and functional id (functional_ta) are its own. A diag the reader refused is
// check_diag_shape's to say.
fn check_diag_lowered(s System) []Issue {
	mut issues := []Issue{}
	for n in s.nodes {
		if n.view.isotp_conns.len != 1 || n.view.isotp_conns[0].ids_stated || n.diag.errs.len > 0 {
			continue
		}
		c := n.view.isotp_conns[0]
		mut errs := []string{}
		if !c.lowered {
			errs << 'its [isotp] states no ids, and it has no diag allocation for sysgen to lower into it — give the node a `diag` in system.toml, or state the ids in its [isotp]'
		} else if n.diag.fixed {
			if c.functional_stated {
				errs << 'its [isotp] states functional_id beside its normal fixed diag allocation, whose functional id derives from functional_ta — state functional_ta in its diag'
			}
			if c.ext_stated {
				errs << 'its [isotp] states ext beside its normal fixed diag allocation, whose ids are 29-bit by their addressing — drop ext'
			}
		} else {
			fmt := if n.diag.ext { '29-bit' } else { '11-bit' }
			if c.ext_stated && c.ext_authored != n.diag.ext {
				errs << 'its [isotp] ext = ${c.ext_authored}, but its diag allocation is ${fmt} — an ext beside the allocation it takes must agree with it'
			}
			if c.functional_stated && c.functional_id != 0 { // 0 = no functional reception
				f := c.functional_id
				widest := if n.diag.ext { isotp.ext_id_max } else { isotp.std_id_max }
				if f > widest {
					errs << 'its [isotp] functional_id 0x${f.hex()} is wider than its diag allocation\'s ${fmt} format'
				} else if f == n.diag.req || f == n.diag.rsp {
					errs << 'its [isotp] functional_id ${id_text(f, n.diag.ext)} is also its diag allocation\'s physical req / rsp'
				}
			}
		}
		for e in errs {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-014'
				msg:      'node "${n.name}": ${e}'
			}
		}
	}
	return issues
}

// check_doip_policy: a node's `doip` transport policy, by the checker the node gate (loom2v
// validate_doip) applies to the [doip] it is lowered into (tools/doipcfg)
fn check_doip_policy(n Node) []Issue {
	mut errs := n.doip_not_int.map('`${it}` must be ' + if it in doipcfg.list_keys {
		'a list of integers'
	} else {
		'an integer'
	})
	errs << n.doip_policy.problems()
	return errs.map(Issue{
		severity: .error
		req:      'REQ-TOPO-005'
		msg:      'node "${n.name}": doip ${it}'
	})
}

// check_composed_unlowered: what only the dissolution's lowering carries, refused in a COMPOSED
// system. Its nodes author their own [doip], and nothing lowers a [[node]]'s `doip` — so declared
// there it would look effective and do nothing.
fn check_composed_unlowered(s System) []Issue {
	mut issues := []Issue{}
	for n in s.nodes {
		// ...and likewise an authored per-event `peer` or `group`: the composed segment rules
		// (check_someip_bus) hold each member to its ONE [someip].peer, so an event sent elsewhere
		// would be reachability nothing checked
		if n.view.frame_peer {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-001'
				msg:      'node "${n.name}": an eth [[frame]] names its own `peer` or `group` — where one event goes is lowered by sysgen from a dissolved system; a composed segment holds each member to its [someip].peer'
			}
		}
		if n.has_doip {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": `doip` on a [[node]] is lowered by sysgen, which runs only on a dissolved system (one declaring signals, routes, frames or endpoints) — in a composed system author [doip] in the node\'s ecu.toml'
			}
		}
		if n.someip != none || n.someip_bad {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": endpoint `someip` is read by sysgen, which runs only on a dissolved system (one declaring signals, routes, frames or endpoints) — a composed segment member authors its own [someip]'
			}
		}
		for key, v in {
			'nm_demand':     n.nm_demand
			'nm_requesters': if n.nm_requesters.set() { 'set' } else { '' }
			'nm_wakes':      if n.nm_wakes.set() { 'set' } else { '' }
		} {
			if v != '' {
				sub := key.all_after('nm_')
				where := if key == 'nm_demand' {
					'[nm] demand'
				} else {
					'[nm] ${sub} and each [[nm_bus]]\'s ${sub}'
				}
				issues << Issue{
					severity: .error
					req:      'REQ-TOPO-004'
					msg:      'node "${n.name}": `${key}` on a [[node]] is lowered by sysgen, which runs only on a dissolved system (one declaring signals, routes, frames or endpoints) — in a composed system author ${where} in the node\'s ecu.toml'
				}
			}
		}
		if n.has_built {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-004'
				msg:      'node "${n.name}": `built` is read only on a dissolved system (one declaring signals, routes, frames or endpoints) — a composed system builds every node it names'
			}
		}
		if n.diag.has_logical {
			issues << Issue{
				severity: .error
				req:      'REQ-NET-019'
				msg:      'node "${n.name}": diag `logical` is lowered into a DoIP gateway\'s [[doip.route]] by sysgen, which runs only on a dissolved system — in a composed system author the gateway\'s [[doip.route]] in its ecu.toml'
			}
		}
	}
	return issues
}

fn is_someip_bus(s System, name string) bool {
	b := s.bus_by_name(name) or { return false }
	return b.kind == 'someip'
}

// check_endpoint_net: an endpoint's subnet, by tools/netcfg's check (the node gate's rule) — its
// `netmask` and `gateway` dotted quads, the mask contiguous, the gateway on the subnet and neither
// its network nor its broadcast address; and the address a host of it: a DoIP entity's always (on
// the default /24 the old rule, not .0, .1 or .255 — driver/eth/netx_up.c's network, gateway and
// broadcast), any other once its subnet is configured.
fn check_endpoint_net(s System) []Issue {
	mut issues := []Issue{}
	for n in s.nodes {
		if !n.has_endpoint {
			continue
		}
		for key in n.endpoint_not_str {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": endpoint `${key}` must be a string — a dotted IPv4 address'
			}
		}
		if n.has_host && n.endpoint == '' {
			continue // an unresolved `host`: check_subnets says why
		}
		// a plain IP host's address is judged like an entity's — a host of its subnet — since no
		// lowered [bus.eth0] takes it to the node gate; its subnet keys reach nothing unless it is a
		// DoIP entity (check_ip_hosts refuses them), so its address is judged on the segment's mask
		lowered := !n.ip_host() || n.has_doip
		mask := if lowered || n.netmask_from_subnet { n.endpoint_netmask } else { ?string(none) }
		gateway := if lowered { n.endpoint_gateway } else { ?string(none) }
		if mask == none && gateway == none && !n.has_doip && !n.ip_host() {
			continue // nothing configured, nothing brought up as an entity: the defaults stand
		}
		if lowered && ((n.endpoint_netmask != none && !n.netmask_from_subnet)
			|| n.endpoint_gateway != none) && !n.view.is_threadx {
			// the subnet is NetX's (driver/eth/netx_up.c); a host member binds on the host's network
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": its endpoint configures a netmask or gateway, but it is not a threadx target — the subnet is brought up by NetX on the target; a host member binds its address on the host\'s own network, which nothing here configures'
			}
		}
		_, subnet, host := netcfg.check(n.endpoint, mask, gateway, n.has_doip || n.ip_host())
		for w in subnet {
			// a DoIP entity's unparsable address is check_doip's to say, with the rest of its rule
			if n.has_doip && w.starts_with('address ') {
				continue
			}
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      'node "${n.name}": endpoint ${w}'
			}
		}
		for w in host {
			issues << Issue{
				severity: .error
				req:      'REQ-TOPO-005'
				msg:      if n.has_doip {
					'node "${n.name}": its endpoint address "${n.endpoint}" is not a host address DoIP can bring up (${w})'
				} else {
					'node "${n.name}": endpoint ${w}'
				}
			}
		}
	}
	return issues
}
