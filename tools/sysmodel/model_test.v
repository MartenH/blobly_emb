module sysmodel

import os
import toml

// REQ-TOPO-005 is method = "analysis" (the system-sourced-generation architecture,
// argued in docs/multi-node.md) — these validator tests exercise cross-node checks,
// not that generation analysis, so they must NOT claim to verify it by test.
// @verifies REQ-TOPO-001, REQ-TOPO-002, REQ-TOPO-003, REQ-TOPO-004, REQ-TOPO-006, REQ-TOPO-007, REQ-TOPO-011, REQ-TOPO-012

fn issue_msgs(issues []Issue) []string {
	mut out := []string{}
	for i in issues {
		if i.severity == .error {
			out << i.msg
		}
	}
	return out
}

fn reqs_of(issues []Issue, sev Severity) []string {
	mut out := []string{}
	for i in issues {
		if i.severity == sev {
			out << i.req
		}
	}
	return out
}

// a clean two-node/one-bus system: sysnode produces Speed, domain consumes it;
// domain produces Rpm, sysnode consumes it. Distinct identities, same cluster.
fn clean_system() System {
	return System{
		buses: [Bus{
			name:      'compute'
			interface: 'can0'
		}]
		nodes: [
			Node{
				name:         'sysnode'
				buses:        ['compute']
				nm:           0x11
				has_nm_alloc: true
				nm_alloc_ok:  true
				trace:        1
				has_trace:    true
				view:         NodeView{
					produces:    {
						'can0': ['Speed']
					}
					consumes:    {
						'can0': ['Rpm']
					}
					has_nm:      true
					nm_enabled:  true
					nm_node:     0x11
					has_nm_node: true
					nm_node_ok:  true
					alive:       0x511
					has_alive:   true
					peers_lo:    0x500
					peers_hi:    0x53f
					local_buses: ['can0']
				}
			},
			Node{
				name:         'domain'
				buses:        ['compute']
				nm:           0x13
				has_nm_alloc: true
				nm_alloc_ok:  true
				trace:        2
				has_trace:    true
				view:         NodeView{
					produces:    {
						'can0': ['Rpm']
					}
					consumes:    {
						'can0': ['Speed']
					}
					has_nm:      true
					nm_enabled:  true
					nm_node:     0x13
					has_nm_node: true
					nm_node_ok:  true
					alive:       0x513
					has_alive:   true
					peers_lo:    0x500
					peers_hi:    0x53f
					local_buses: ['can0']
				}
			},
		]
	}
}

fn test_clean_system_has_no_errors() {
	issues := validate_system(clean_system())
	assert issue_msgs(issues).len == 0, 'clean system flagged: ${issue_msgs(issues)}'
}

// REQ-TOPO-001: two nodes transmitting the same signal on one bus is a wire
// collision (the real bug the bench h735/h755 demos would hit sharing "Workload").
fn test_two_writers_same_bus_is_error() {
	mut s := clean_system()
	// make domain ALSO transmit Speed
	s.nodes[1].view.produces['can0'] = ['Rpm', 'Speed']
	issues := validate_system(s)
	e := issue_msgs(issues)
	assert e.len == 1, 'expected one collision, got ${e}'
	assert e[0].contains('Speed'), e[0]
	assert e[0].contains('transmitted by 2 nodes'), e[0]
	assert 'REQ-TOPO-001' in reqs_of(issues, .error)
}

// REQ-TOPO-001: a consumer with no producer on its bus (and no route) is an error.
fn test_consumer_without_producer_is_error() {
	mut s := clean_system()
	// domain consumes Torque that nobody transmits
	s.nodes[1].view.consumes['can0'] = ['Speed', 'Torque']
	issues := validate_system(s)
	e := issue_msgs(issues)
	assert e.any(it.contains('Torque') && it.contains('no node transmits')), e.str()
}

// REQ-TOPO-001: a produced cross-node signal with no receiver is an ERROR (every
// transmitted signal must be received by at least one node).
fn test_unconsumed_producer_is_error() {
	mut s := clean_system()
	s.nodes[0].view.produces['can0'] = ['Speed', 'Spare']
	issues := validate_system(s)
	assert issue_msgs(issues).any(it.contains('Spare') && it.contains('no node receives it')), issue_msgs(issues).str()
}

// REQ-TOPO-002: two nodes sharing an NM id is an error.
fn test_shared_nm_id_is_error() {
	mut s := clean_system()
	s.nodes[1].nm = 0x11 // collide with sysnode
	issues := validate_system(s)
	e := issue_msgs(issues)
	assert e.any(it.contains('NM id 0x11') && it.contains('shared')), e.str()
	assert 'REQ-TOPO-002' in reqs_of(issues, .error)
}

// REQ-TOPO-002: shared diagnostic address is an error.
fn test_shared_diag_addr_is_error() {
	mut s := clean_system()
	s.nodes[0].diag = Diag{
		req: 0x7a0
		rsp: 0x7a8
	}
	s.nodes[1].diag = Diag{
		req: 0x7a0
		rsp: 0x7a8
	}
	issues := validate_system(s)
	assert issue_msgs(issues).any(it.contains('diagnostic request id 0x7a0')), issue_msgs(issues).str()
}

// REQ-TOPO-002: shared trace id is an error.
fn test_shared_trace_id_is_error() {
	mut s := clean_system()
	s.nodes[1].trace = 1 // collide with sysnode
	issues := validate_system(s)
	assert issue_msgs(issues).any(it.contains('trace node id 1')), issue_msgs(issues).str()
}

// REQ-TOPO-002: two nodes sharing an alive (on-wire NM) id is an error.
fn test_shared_alive_id_is_error() {
	mut s := clean_system()
	s.nodes[1].view.alive = 0x511 // collide with sysnode's alive
	issues := validate_system(s)
	assert issue_msgs(issues).any(it.contains('alive id 0x511') && it.contains('shared')), issue_msgs(issues).str()
}

// REQ-TOPO-005: a node's own [nm] node id must match the system.toml allocation.
fn test_node_nm_disagreement_is_error() {
	mut s := clean_system()
	s.nodes[0].view.nm_node = 0x22 // ecu.toml says 0x22, system says 0x11
	issues := validate_system(s)
	assert issue_msgs(issues).any(it.contains('disagrees with system.toml')), issue_msgs(issues).str()
	assert 'REQ-TOPO-005' in reqs_of(issues, .error)
}

// REQ-TOPO-004: an alive id outside the cluster range is an error (not the node id).
fn test_alive_outside_range_is_error() {
	mut s := clean_system()
	s.nodes[0].view.alive = 0x600 // outside [0x500,0x53f]
	issues := validate_system(s)
	assert issue_msgs(issues).any(it.contains('alive id 0x600')
		&& it.contains('outside its cluster range')), issue_msgs(issues).str()
}

// REQ-TOPO-004: nodes on one bus must agree on the cluster range.
fn test_nm_cluster_mismatch_is_error() {
	mut s := clean_system()
	s.nodes[1].view.peers_hi = 0x5ff // different range
	issues := validate_system(s)
	assert issue_msgs(issues).any(it.contains('cluster range mismatch')), issue_msgs(issues).str()
	assert 'REQ-TOPO-004' in reqs_of(issues, .error)
}

// REQ-TOPO-006: a route to an undeclared gateway / same bus / both frame+signal.
fn test_route_validity() {
	mut s := clean_system()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	// good route: sysnode is the gateway; but sysnode isn't on edge -> error
	s.routes << Route{
		gateway: 'sysnode'
		frame:   'VehStatus'
		from:    'compute'
		to:      'edge'
	}
	issues := validate_system(s)
	assert issue_msgs(issues).any(it.contains('does not sit on bus "edge"')), issue_msgs(issues).str()

	// same-bus route
	mut s2 := clean_system()
	s2.routes << Route{
		gateway: 'sysnode'
		frame:   'X'
		from:    'compute'
		to:      'compute'
	}
	assert issue_msgs(validate_system(s2)).any(it.contains('from and to are the same bus'))

	// both frame and signal set
	mut s3 := clean_system()
	s3.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	s3.nodes[0].buses = ['compute', 'edge']
	s3.routes << Route{
		gateway: 'sysnode'
		frame:   'F'
		signal:  'S'
		from:    'compute'
		to:      'edge'
	}
	assert issue_msgs(validate_system(s3)).any(it.contains('exactly one of frame'))
}

// a signal produced on one bus and routed to another satisfies a consumer there.
fn test_route_satisfies_cross_bus_consumer() {
	mut s := clean_system()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	s.nodes[0].buses = ['compute', 'edge'] // sysnode gateways
	s.nodes[0].view.local_buses = ['can0', 'can1'] // the gateway opens both interfaces
	// zone consumes Speed on edge; only sysnode produces it on compute
	s.nodes << Node{
		name:         'zone'
		buses:        ['edge']
		nm:           0x20
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        3
		view:         NodeView{
			consumes:    {
				'can1': ['Speed']
			}
			has_nm:      true
			nm_enabled:  true
			nm_node:     0x20
			has_nm_node: true
			nm_node_ok:  true
			alive:       0x520
			has_alive:   true
			peers_lo:    0x500
			peers_hi:    0x53f
			local_buses: ['can1']
		}
	}
	// without a route -> error (no producer on edge)
	assert issue_msgs(validate_system(s)).any(it.contains('Speed') && it.contains('no node transmits'))
	// add the SIGNAL route. In the COMPOSED model it suppresses the raw
	// missing-producer gap (reachability trusts it) BUT the route itself is rejected:
	// a composed system never runs sysgen, so no forwarder would exist (codex #164).
	// Signal-route ACCEPTANCE is a dissolution feature (test_dissolved_multibus_gateway_accepted).
	s.routes << Route{
		gateway: 'sysnode'
		signal:  'Speed'
		from:    'compute'
		to:      'edge'
	}
	e := issue_msgs(validate_system(s))
	assert !e.any(it.contains('Speed') && it.contains('no node transmits')), 'reachability trusts the route: ${e}'
	assert e.any(it.contains('only generated in the dissolution model')), 'composed route rejected: ${e}'
}

// --- codex #141 review fixes ---

// REQ-TOPO-002: a shared diagnostic RESPONSE id collides even with distinct
// request ids (two ECUs answer on the same CAN id).
fn test_shared_diag_response_id_is_error() {
	mut s := clean_system()
	s.nodes[0].diag = Diag{
		req: 0x7a0
		rsp: 0x7a8
	}
	s.nodes[1].diag = Diag{
		req: 0x7b0
		rsp: 0x7a8 // distinct req, SAME rsp
	}
	issues := validate_system(s)
	assert issue_msgs(issues).any(it.contains('response id 0x7a8') && it.contains('collides')), issue_msgs(issues).str()
}

// REQ-TOPO-001/005: a bus a node claims must be declared AND map to a local
// interface in the node's ecu.toml — else the node's traffic is silently dropped.
fn test_bus_membership_errors() {
	mut s := clean_system()
	s.nodes[0].buses = ['nosuchbus'] // undeclared
	assert issue_msgs(validate_system(s)).any(it.contains('bus "nosuchbus" is not declared')), 'undeclared bus'

	mut s2 := clean_system()
	s2.nodes[0].view.local_buses = ['can9'] // ecu.toml doesn't open can0
	assert issue_msgs(validate_system(s2)).any(it.contains('no [bus.can0] interface')), 'missing local interface'
}

// REQ-TOPO-005: system.toml allocates an nm id but the node has no [nm] block.
fn test_missing_local_nm_is_error() {
	mut s := clean_system()
	s.nodes[0].view.has_nm = false // ecu.toml has no [nm]
	issues := validate_system(s)
	assert issue_msgs(issues).any(it.contains('has no [nm] block')), issue_msgs(issues).str()
	assert 'REQ-TOPO-005' in reqs_of(issues, .error)
}

// REQ-TOPO-004: nodes on one bus must agree on the sleep/wake timing.
fn test_nm_timing_mismatch_is_error() {
	mut s := clean_system()
	s.nodes[0].view.nm_timeout_ms = 300
	s.nodes[0].view.nm_has_timeout = true
	s.nodes[1].view.nm_timeout_ms = 500 // both declared, differ
	s.nodes[1].view.nm_has_timeout = true
	issues := validate_system(s)
	assert issue_msgs(issues).any(it.contains('timeout_ms mismatch')), issue_msgs(issues).str()
	// a param only one node declares must NOT false-positive (default vs explicit)
	mut s2 := clean_system()
	s2.nodes[0].view.nm_repeat_ms = 200 // only one declares it
	s2.nodes[0].view.nm_has_repeat = true
	assert !issue_msgs(validate_system(s2)).any(it.contains('repeat_ms mismatch')), 'one-sided default should not flag'
}

// REQ-TOPO-001: two nodes producing DIFFERENT signals that map to the SAME DBC
// message contend for one PDU on the wire — a frame collision each signal's
// single-writer check can't see. Ownership is derived from the produced signals
// resolved to their DBC message, not a [[frame]] tx-config block.
fn test_frame_single_writer_is_error() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_frameown_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	// one message StatusFrame with two signals A (from a) and B (from b)
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""

BU_: a b

BO_ 288 StatusFrame: 8 a
 SG_ A : 0|8@1+ (1,0) [0|255] "" b
 SG_ B : 8|8@1+ (1,0) [0|255] "" a
') or {
		panic(err)
	}
	mut s := System{
		dir:   dir
		buses: [
			Bus{
				name:      'compute'
				interface: 'can0'
				dbc:       'compute.dbc'
			},
		]
		nodes: [
			Node{
				name:  'a'
				buses: ['compute']
				view:  NodeView{
					produces:    {
						'can0': ['A']
					}
					local_buses: ['can0']
				}
			},
			Node{
				name:  'b'
				buses: ['compute']
				view:  NodeView{
					produces:    {
						'can0': ['B']
					}
					local_buses: ['can0']
				}
			},
		]
	}
	assert issue_msgs(check_frame_single_writer(s)).any(it.contains('frame "StatusFrame"')
		&& it.contains('one frame owner')), issue_msgs(check_frame_single_writer(s)).str()
}

// REQ-TOPO-001: a signal route whose SOURCE bus has no producer does not satisfy
// a consumer — the gateway has nothing to forward.
fn test_route_without_source_producer_is_error() {
	mut s := clean_system()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	s.nodes[0].buses = ['compute', 'edge']
	s.nodes[0].view.local_buses = ['can0', 'can1']
	s.nodes << Node{
		name:         'zone'
		buses:        ['edge']
		nm:           0x20
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        3
		view:         NodeView{
			consumes:    {
				'can1': ['Torque']
			}
			has_nm:      true
			nm_enabled:  true
			nm_node:     0x20
			has_nm_node: true
			nm_node_ok:  true
			alive:       0x520
			has_alive:   true
			peers_lo:    0x500
			peers_hi:    0x53f
			local_buses: ['can1']
		}
	}
	// a route for Torque exists, but NOBODY produces Torque on compute
	s.routes << Route{
		gateway: 'sysnode'
		signal:  'Torque'
		from:    'compute'
		to:      'edge'
	}
	assert issue_msgs(validate_system(s)).any(it.contains('Torque') && it.contains('no node transmits')), 'route without a source producer must not satisfy the consumer'
}

// --- codex #141 round-2 fixes ---

// REQ-TOPO-006: two system buses sharing an interface alias one physical channel.
fn test_duplicate_bus_interface_is_error() {
	mut s := clean_system()
	s.buses << Bus{
		name:      'edge'
		interface: 'can0' // same as compute
	}
	assert issue_msgs(validate_system(s)).any(it.contains('share interface "can0"')), 'dup interface'
}

// REQ-TOPO-002: duplicate node names break route/identity lookup.
fn test_duplicate_node_name_is_error() {
	mut s := clean_system()
	s.nodes[1].name = 'sysnode' // collide
	assert issue_msgs(validate_system(s)).any(it.contains('duplicate node name "sysnode"')), 'dup node name'
}

// REQ-TOPO-005: a local interface matching a system bus that the node forgets to
// claim in `buses` would silently drop its traffic — flag it.
fn test_unclaimed_local_interface_is_error() {
	mut s := clean_system()
	s.nodes[0].buses = [] // opens [bus.can0] but claims no bus
	assert issue_msgs(validate_system(s)).any(it.contains('does not claim') && it.contains('unchecked')), 'unclaimed interface'
}

// REQ-TOPO-005: [nm] node = 0 is a valid id; a system nm of 0x11 must still flag
// the disagreement (0 is not "unset" once [nm] declares node).
fn test_local_nm_node_zero_disagrees() {
	mut s := clean_system()
	s.nodes[0].view.nm_node = 0 // declared as 0...
	s.nodes[0].view.has_nm_node = true
	// ...but system.toml allocates 0x11
	assert issue_msgs(validate_system(s)).any(it.contains('disagrees with system.toml')), 'node=0 vs 0x11'
}

// REQ-TOPO-004: with 3 nodes, a param the FIRST omits must still catch a later
// conflict (per-parameter anchor, not the cluster anchor).
fn test_nm_timing_anchor_is_per_param() {
	mut s := clean_system()
	// sysnode omits timeout (0); domain sets 300; add a third at 500
	s.nodes[1].view.nm_timeout_ms = 300
	s.nodes[1].view.nm_has_timeout = true
	s.nodes << Node{
		name:         'third'
		buses:        ['compute']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
		view:         NodeView{
			has_nm:         true
			nm_enabled:     true
			nm_node:        0x15
			has_nm_node:    true
			nm_node_ok:     true
			alive:          0x515
			has_alive:      true
			peers_lo:       0x500
			peers_hi:       0x53f
			local_buses:    ['can0']
			nm_has_timeout: true
			nm_timeout_ms:  500 // conflicts with domain's 300
		}
	}
	assert issue_msgs(validate_system(s)).any(it.contains('timeout_ms mismatch') && it.contains('500')), 'per-param anchor'
}

// REQ-TOPO-005: a node whose ecu.toml can't pass ecucheck can't be a clean
// system — its structural errors surface through syscheck.
fn test_node_config_error_surfaces() {
	mut s := clean_system()
	s.nodes[0].view.config_errors = ['partition "app" is missing `core`']
	issues := validate_system(s)
	assert issue_msgs(issues).any(it.contains('ecu.toml invalid') && it.contains('missing `core`')), 'node config error'
}

// --- codex #141 round-3 fixes (declaration presence + full node gate) ---

// REQ-TOPO-005: a node with a local [nm] the system never allocated is invisible
// to the uniqueness check — every NM identity must be system-allocated.
fn test_unallocated_local_nm_is_error() {
	mut s := clean_system()
	s.nodes[0].has_nm_alloc = false // ecu.toml has [nm] but system.toml omits nm
	issues := validate_system(s)
	assert issue_msgs(issues).any(it.contains('allocates it no `nm`')), issue_msgs(issues).str()
	assert 'REQ-TOPO-005' in reqs_of(issues, .error)
}

// REQ-TOPO-005: an allocated node whose [nm] omits `node` still can't be
// generated (loom2v requires node) — has_nm true but has_nm_node false.
fn test_nm_block_without_node_id_is_error() {
	mut s := clean_system()
	s.nodes[0].view.has_nm_node = false // [nm] present, `node` absent
	issues := validate_system(s)
	assert issue_msgs(issues).any(it.contains('has no `node` id')), issue_msgs(issues).str()
}

// REQ-TOPO-002: alive = 0 is a valid CAN id, so two nodes both declaring it
// collide (0 must not read as "unset").
fn test_alive_zero_declared_collides() {
	mut s := clean_system()
	s.nodes[0].view.alive = 0
	s.nodes[1].view.alive = 0 // both explicitly 0, both has_alive
	issues := validate_system(s)
	assert issue_msgs(issues).any(it.contains('alive id 0x0') && it.contains('shared')), issue_msgs(issues).str()
}

// REQ-TOPO-005 (integration): the FULL per-node gate runs — an unknown key that
// ecumodel.validate alone would miss is caught by shelling to ecucheck.
fn test_full_node_gate_catches_unknown_key() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_gate_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'bad.toml'), '
[bus.can0]
interface = "can0"
fd = false
core = 0
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "t"
totally_unknown_key = 42
') or {
		panic(err)
	}
	view := load_node(os.join_path(dir, 'bad.toml')) or { panic(err) }
	assert view.config_errors.len > 0, 'ecucheck should flag the unknown key'
	assert view.config_errors.any(it.contains('unknown key') || it.contains('totally_unknown_key')), view.config_errors.str()
}

// --- codex #141 round-4 fixes ---

// REQ-TOPO-004: a node that OMITS a timing (runs at loom2v's default) conflicts
// with a peer that explicitly sets a different value.
fn test_nm_timing_effective_default_conflict() {
	mut s := clean_system()
	// node 0 omits timeout_ms (0 -> effective 300); node 1 sets 500
	s.nodes[1].view.nm_timeout_ms = 500
	s.nodes[1].view.nm_has_timeout = true
	issues := validate_system(s)
	assert issue_msgs(issues).any(it.contains('timeout_ms mismatch') && it.contains('300')
		&& it.contains('500')), issue_msgs(issues).str()
}

// REQ-TOPO-004/005: an [nm] enabled = false node is a non-participant — no
// missing-allocation error and no bogus cluster mismatch.
fn test_nm_disabled_node_is_nonparticipant() {
	mut s := clean_system()
	s.nodes[1].view.nm_enabled = false
	s.nodes[1].has_nm_alloc = false // no system nm — fine, it doesn't participate
	s.nodes[1].view.peers_hi = 0x5ff // a different range must NOT flag (it's inactive)
	issues := validate_system(s)
	assert !issue_msgs(issues).any(it.contains('cluster range mismatch')), 'disabled node should not flag: ${issue_msgs(issues)}'
	assert !issue_msgs(issues).any(it.contains('allocates it no')), 'disabled node needs no allocation'
}

// REQ-TOPO-001: an empty / typo'd system (no buses or nodes) is not a clean gate.
fn test_empty_system_rejected() {
	issues := validate_system(System{})
	assert issue_msgs(issues).any(it.contains('no [bus.*] declared'))
	assert issue_msgs(issues).any(it.contains('no [[node]] declared'))
}

// REQ-TOPO-001: an unknown top-level section (e.g. a misspelled [[nodes]]).
fn test_unknown_top_level_section_rejected() {
	mut s := clean_system()
	s.unknown_keys = ['nodes']
	assert issue_msgs(validate_system(s)).any(it.contains('unknown top-level section "nodes"'))
}

// REQ-TOPO-002: a named alive binding (a DBC message name) is NOT range/collision
// checked as a numeric 0 — parse leaves has_alive false for the string form.
fn test_named_alive_binding_not_numeric() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_alive_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'n.toml'), '
[bus.can0]
interface = "can0"
fd = false
core = 0
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "t" # trailing comment terminates the nested [[partition.thread]] parse (vlang/v#27684)
[target]
kind    = "threadx"
tick_ms = 1
[nm]
node  = 0x11
alive = "AliveMsg"
peers = [0x500, 0x53F]
[isotp]
bus   = "can0"
rx_id = 0x101
tx_id = 0x102
') or {
		panic(err)
	}
	view := load_node(os.join_path(dir, 'n.toml')) or { panic(err) }
	assert view.has_nm
	assert !view.has_alive, 'a named alive binding is not a numeric id'
	assert view.alive == 0
}

// --- codex #141 round-5 fixes ---

// REQ-TOPO-004: alive OMITTED -> loom2v derives peers_lo + node; validate that.
fn test_derived_default_alive() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_dalive_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'n.toml'), '
[bus.can0]
interface = "can0"
fd = false
core = 0
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "t" # trailing comment (vlang/v#27684)
[nm]
node  = 0x40
peers = [0x500, 0x53F]
') or {
		panic(err)
	}
	view := load_node(os.join_path(dir, 'n.toml')) or { panic(err) }
	assert view.has_alive, 'an omitted alive derives peers_lo + node'
	assert view.alive == 0x540, 'derived alive should be 0x500 + 0x40 = 0x540, got 0x${view.alive.hex()}'
}

// REQ-TOPO-002: a disabled [nm] node does not collide with an active one.
fn test_disabled_node_no_nm_collision() {
	mut s := clean_system()
	s.nodes[1].nm = 0x11 // same as sysnode...
	s.nodes[1].view.nm_enabled = false // ...but disabled -> non-participant, no collision
	assert !issue_msgs(validate_system(s)).any(it.contains('NM id 0x11') && it.contains('shared')), 'disabled node should not collide'
}

// REQ-TOPO-004: an EXPLICIT timeout_ms = 0 is preserved (not normalized to the
// default), so it conflicts with a peer running the default.
fn test_explicit_zero_timing_conflict() {
	mut s := clean_system()
	s.nodes[0].view.nm_timeout_ms = 0 // explicit 0
	s.nodes[0].view.nm_has_timeout = true
	// node 1 omits timeout -> loom2v default 300; 0 vs 300 conflict
	assert issue_msgs(validate_system(s)).any(it.contains('timeout_ms mismatch') && it.contains('300')), 'explicit 0 vs default 300 must conflict'
}

// REQ-TOPO-005: a node matched to a system bus by INTERFACE, not the [bus] key —
// [bus.can0] interface = "can1" is a different channel than compute (can0).
fn test_bus_matched_by_interface() {
	mut s := clean_system()
	s.nodes[0].view.local_buses = ['can1'] // its [bus].interface is can1, not can0
	assert issue_msgs(validate_system(s)).any(it.contains('has no [bus.can0] interface')), 'membership is by interface'
}

// REQ-TOPO-004: NM coherence scoped to the node's nm.bus — a gateway with
// nm.bus = compute is not compared against the edge cluster.
fn test_nm_bus_scoping() {
	mut s := clean_system()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	// sysnode gateways compute+edge but runs NM only on compute
	s.nodes[0].buses = ['compute', 'edge']
	s.nodes[0].view.local_buses = ['can0', 'can1']
	s.nodes[0].view.nm_bus = 'can0' // its NM is on compute only
	// an edge-only node with a DIFFERENT cluster range must not clash with the gateway
	s.nodes << Node{
		name:         'zone'
		buses:        ['edge']
		nm:           0x21
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        3
		view:         NodeView{
			has_nm:      true
			nm_enabled:  true
			nm_node:     0x21
			has_nm_node: true
			nm_node_ok:  true
			nm_bus:      'can1'
			alive:       0x521
			has_alive:   true
			peers_lo:    0x510
			peers_hi:    0x5ff // a different range than compute's [0x500,0x53f]
			local_buses: ['can1']
		}
	}
	// the gateway (nm.bus=compute) must NOT be compared against edge's range
	assert !issue_msgs(validate_system(s)).any(it.contains('cluster range mismatch')), 'nm.bus scopes coherence: ${issue_msgs(validate_system(s))}'
}

// --- codex #141 round-6 fixes ---

// REQ-TOPO-004: NM TIMING coherence is scoped to nm.bus too (not just range/alive).
fn test_nm_bus_scoping_timing() {
	mut s := clean_system()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	s.nodes[0].buses = ['compute', 'edge']
	s.nodes[0].view.local_buses = ['can0', 'can1']
	s.nodes[0].view.nm_bus = 'can0' // NM on compute only
	s.nodes << Node{
		name:         'zone'
		buses:        ['edge']
		nm:           0x21
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        3
		view:         NodeView{
			has_nm:         true
			nm_enabled:     true
			nm_node:        0x21
			has_nm_node:    true
			nm_node_ok:     true
			nm_bus:         'can1'
			alive:          0x521
			has_alive:      true
			peers_lo:       0x500
			peers_hi:       0x53f
			local_buses:    ['can1']
			nm_has_timeout: true
			nm_timeout_ms:  999 // a different timeout than the gateway's default
		}
	}
	assert !issue_msgs(validate_system(s)).any(it.contains('timeout_ms mismatch')), 'nm.bus scopes timing: ${issue_msgs(validate_system(s))}'
}

// REQ-TOPO-002/005: a non-threadx target disables NM (loom2v emits none), so the
// node is a non-participant — no allocation/collision errors.
fn test_non_threadx_disables_nm() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_tgt_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'n.toml'), '
[bus.can0]
interface = "can0"
fd = false
core = 0
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "t" # (vlang/v#27684)
[nm]
node  = 0x11
peers = [0x500, 0x53F]
[target]
kind = "baremetal"
') or {
		panic(err)
	}
	view := load_node(os.join_path(dir, 'n.toml')) or { panic(err) }
	assert view.has_nm, 'the [nm] table is present'
	assert !view.nm_enabled, 'a non-threadx target disables NM (loom2v emits none)'
}

// REQ-TOPO-002: a system nm id outside 0..255 (a negative would cast to a huge u32).
fn test_system_nm_out_of_range() {
	mut s := clean_system()
	s.nodes[0].nm_alloc_ok = false // system.toml nm was out of range (e.g. -1 or 0x100)
	assert issue_msgs(validate_system(s)).any(it.contains('outside the 0..255 node-id range'))
}

// REQ-TOPO-005: a local [nm] node outside 0..255 (loom2v rejects it).
fn test_local_nm_node_out_of_range() {
	mut s := clean_system()
	s.nodes[0].view.nm_node_ok = false // e.g. node = -1 or node = 300
	assert issue_msgs(validate_system(s)).any(it.contains('outside the 0..255 range loom2v requires'))
}

// --- codex #141 round-7 fixes ---

// REQ-TOPO-006: a route missing an endpoint (only `from`, no `to`).
fn test_route_missing_endpoint() {
	mut s := clean_system()
	s.routes << Route{
		gateway: 'sysnode'
		frame:   'Status'
		from:    'compute'
		// no `to`
	}
	assert issue_msgs(validate_system(s)).any(it.contains('needs both `from` and `to`'))
}

// REQ-TOPO-002: two active nodes naming the same alive DBC binding collide.
fn test_named_alive_binding_collision() {
	mut s := clean_system()
	s.nodes[0].view.has_alive = false
	s.nodes[0].view.alive_binding = 'AliveMsg'
	s.nodes[1].view.has_alive = false
	s.nodes[1].view.alive_binding = 'AliveMsg' // same message name
	assert issue_msgs(validate_system(s)).any(it.contains('alive binding "AliveMsg"')
		&& it.contains('resolves to one CAN id'))
}

// REQ-TOPO-004: an omitted [nm].peers defaults to loom2v's 0x500..0x53f (so the
// derived alive is in range) — a load round-trip confirms the default.
fn test_omitted_peers_defaults() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_peers_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'n.toml'), '
[bus.can0]
interface = "can0"
fd = false
core = 0
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "t" # (vlang/v#27684)
[nm]
node = 0x11
[target]
kind = "threadx"
[telemetry]
enabled = true
bus = "can0"
id = 0x7E0
detail_id = 0x7E1
period_ms = 500
') or {
		panic(err)
	}
	view := load_node(os.join_path(dir, 'n.toml')) or { panic(err) }
	assert view.peers_lo == 0x500 && view.peers_hi == 0x53f, 'omitted peers -> loom2v default'
	assert view.alive == 0x511, 'derived alive = 0x500 + 0x11'
}

// REQ-TOPO-004: a gateway with NO [nm].bus runs NM on its telemetry bus.
fn test_implicit_nm_bus_is_telemetry() {
	mut s := clean_system()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	s.nodes[0].buses = ['compute', 'edge']
	s.nodes[0].view.local_buses = ['can0', 'can1']
	s.nodes[0].view.nm_bus = 'can0' // resolved from telemetry bus (no explicit nm.bus)
	s.nodes << Node{
		name:         'zone'
		buses:        ['edge']
		nm:           0x21
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        3
		view:         NodeView{
			has_nm:      true
			nm_enabled:  true
			nm_node:     0x21
			has_nm_node: true
			nm_node_ok:  true
			nm_bus:      'can1'
			alive:       0x521
			has_alive:   true
			peers_lo:    0x510
			peers_hi:    0x5ff
			local_buses: ['can1']
		}
	}
	// the gateway's NM runs on compute (its telemetry bus), so edge's different
	// range must NOT clash with it
	assert !issue_msgs(validate_system(s)).any(it.contains('cluster range mismatch')), 'implicit nm.bus = telemetry bus'
}

// parse_system + load_node round-trip on a written system.toml + node ecu.toml.
fn test_parse_and_load_roundtrip() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_test_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'node_a.toml'), '
[bus.can0]
[[signal]]
name = "Speed"
from = "app"
to   = "can0"
[[signal]]
name = "Rpm"
from = "can0"
to   = "app"
[nm]
node  = 0x11
peers = [0x500, 0x53F]
') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'system.toml'), '
[bus.compute]
interface = "can0"
fd = true
bitrate = 500000
dbc = "compute.dbc"
[[node]]
name = "a"
ecu = "node_a.toml"
buses = ["compute"]
nm = 0x11
diag = { req = 0x7A0, rsp = 0x7A8 }
trace = 1
') or {
		panic(err)
	}
	mut sys := parse_system(os.join_path(dir, 'system.toml')) or { panic(err) }
	assert sys.buses.len == 1
	assert sys.buses[0].interface == 'can0'
	assert sys.buses[0].fd
	assert sys.buses[0].bitrate == 500000
	assert sys.nodes.len == 1
	assert sys.nodes[0].nm == 0x11
	assert sys.nodes[0].diag.req == 0x7a0
	assert sys.nodes[0].diag.rsp == 0x7a8
	load_errs := sys.load_nodes()
	assert load_errs.len == 0, load_errs.str()
	// no array literal: V3 built `== ['Speed']` here as an int array (invalid C)
	produced := sys.nodes[0].view.produces['can0']
	consumed := sys.nodes[0].view.consumes['can0']
	assert produced.len == 1 && produced[0] == 'Speed'
	assert consumed.len == 1 && consumed[0] == 'Rpm'
	assert sys.nodes[0].view.has_nm
	assert sys.nodes[0].view.peers_lo == 0x500
	assert sys.nodes[0].view.peers_hi == 0x53f
}

// --- codex #141 round-8 fixes ---

// REQ-TOPO-002: a NAMED [nm].alive binding resolves through the bus DBC to a
// numeric on-wire id during load, so it flows through the SAME uniqueness check
// as a literal — a name and a literal that hit the same id must not slip past in
// separate maps. Here "AliveMsg" is 0x511 in the DBC; after load_nodes the view
// carries alive = 0x511 (not a raw string), and the binding is cleared.
fn test_named_alive_resolves_via_dbc() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_ralive_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""

BU_: a

BO_ 1297 AliveMsg: 8 a
 SG_ Alive : 0|8@1+ (1,0) [0|255] "" a
') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'node_a.toml'), '
[bus.can0]
[telemetry]
bus = "can0"
[target]
kind    = "threadx"
tick_ms = 1
[nm]
node  = 0x11
alive = "AliveMsg"
peers = [0x500, 0x53F]
[isotp]
bus   = "can0"
rx_id = 0x101
tx_id = 0x102
') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'system.toml'), '
[bus.compute]
interface = "can0"
dbc = "compute.dbc"
[[node]]
name = "a"
ecu = "node_a.toml"
buses = ["compute"]
nm = 0x11
trace = 1
') or {
		panic(err)
	}
	mut sys := parse_system(os.join_path(dir, 'system.toml')) or { panic(err) }
	load_errs := sys.load_nodes()
	assert load_errs.len == 0, load_errs.str()
	assert sys.nodes[0].view.has_alive, 'named alive should resolve to a numeric id'
	assert sys.nodes[0].view.alive == 0x511, 'AliveMsg is 0x511 in the DBC, got 0x${sys.nodes[0].view.alive.hex()}'
	assert sys.nodes[0].view.alive_binding == '', 'a resolved binding is cleared'
}

// A named [nm].alive whose message is absent from the bus DBC is a load error
// (loom2v would fail to resolve it too).
fn test_named_alive_unknown_message_errors() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_ualive_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""

BU_: a

BO_ 1297 OtherMsg: 8 a
 SG_ X : 0|8@1+ (1,0) [0|255] "" a
') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'node_a.toml'), '
[bus.can0]
[telemetry]
bus = "can0"
[target]
kind    = "threadx"
tick_ms = 1
[nm]
node  = 0x11
alive = "AliveMsg"
peers = [0x500, 0x53F]
[isotp]
bus   = "can0"
rx_id = 0x101
tx_id = 0x102
') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'system.toml'), '
[bus.compute]
interface = "can0"
dbc = "compute.dbc"
[[node]]
name = "a"
ecu = "node_a.toml"
buses = ["compute"]
nm = 0x11
trace = 1
') or {
		panic(err)
	}
	mut sys := parse_system(os.join_path(dir, 'system.toml')) or { panic(err) }
	load_errs := sys.load_nodes()
	assert load_errs.any(it.contains('no such message')), load_errs.str()
}

// --- codex #141 round-9 fixes ---

// REQ-TOPO-004: loom2v runs NM on the TELEMETRY bus (nm.bus only labels the
// manifest), so an explicit [nm].bus other than [telemetry].bus is rejected —
// otherwise coherence is scoped to a bus the node doesn't physically run NM on.
fn test_nm_bus_must_match_telemetry() {
	mut s := clean_system()
	s.nodes[0].view.is_threadx = true
	s.nodes[0].view.comm_thread_on = true
	s.nodes[0].view.has_telemetry = true
	s.nodes[0].view.telem_bus = 'can0'
	s.nodes[0].view.nm_bus = 'can1' // differs from the telemetry bus
	assert issue_msgs(validate_system(s)).any(it.contains('[nm].bus "can1"')
		&& it.contains('[telemetry].bus "can0"')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-001: a local interface no system bus declares, carrying bus-facing
// signals, has no system contract — its traffic must not silently pass unchecked.
fn test_undeclared_interface_with_signals_is_error() {
	mut s := clean_system()
	s.nodes[0].view.local_buses = ['can0', 'can1'] // can1 is not a system bus
	s.nodes[0].view.produces['can1'] = ['Extra'] // ...yet it transmits there
	assert issue_msgs(validate_system(s)).any(it.contains('[bus.can1]')
		&& it.contains('no system contract')), issue_msgs(validate_system(s)).str()
}

// The per-node gate runs ecucheck via run_capture, which uses an ARGUMENT VECTOR
// rather than a shell string — so an untrusted path (an `ecu = "$(...)"` a
// system.toml names) is passed literally and cannot run code (regression).
fn test_run_capture_does_not_shell() {
	if !os.exists('/bin/echo') {
		return
	}
	dir := os.join_path(os.temp_dir(), 'sysmodel_argv_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	marker := os.join_path(dir, 'pwned')
	// were this exec'd through a shell, `$(touch <marker>)` would create the
	// marker; through an argv it is just a literal string echo prints back.
	out, _ := run_capture('/bin/echo', ['\$(touch ${marker})'])
	assert !os.exists(marker), 'run_capture executed a shell command substitution'
	assert out.contains('touch'), 'echo should print the arg literally: ${out}'
}

// --- codex #141 round-10 fixes ---

// REQ-TOPO-002: two threadx nodes with the same [telemetry].id on one bus both
// transmit that CAN id — a telemetry-frame multi-writer the [[frame]] single-
// writer check can't see (telemetry ids live in [telemetry], not [[frame]]).
fn test_telemetry_id_collision_is_error() {
	mut s := clean_system()
	for i in 0 .. 2 {
		s.nodes[i].view.is_threadx = true
		s.nodes[i].view.comm_thread_on = true
		s.nodes[i].view.has_telemetry = true
		s.nodes[i].view.telem_bus = 'can0'
		s.nodes[i].view.nm_bus = 'can0'
	}
	s.nodes[0].view.telem_id = 0x7e0
	s.nodes[1].view.telem_id = 0x7e0 // same telemetry id on the same bus
	assert issue_msgs(validate_system(s)).any(it.contains('telemetry id 0x7e0')
		&& it.contains('single-writer')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-002: an OMITTED telemetry id defaults to 0 and CpuLoad is always sent,
// so two id-less threadx nodes both transmit at CAN id 0.
fn test_omitted_telemetry_ids_collide_at_zero() {
	mut s := clean_system()
	for i in 0 .. 2 {
		s.nodes[i].view.is_threadx = true
		s.nodes[i].view.comm_thread_on = true
		s.nodes[i].view.has_telemetry = true
		s.nodes[i].view.telem_bus = 'can0'
		s.nodes[i].view.nm_bus = 'can0'
		s.nodes[i].view.telem_id = 0 // both omit -> effective 0
	}
	assert issue_msgs(validate_system(s)).any(it.contains('telemetry id 0x0')
		&& it.contains('single-writer')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-004: a named [nm].alive binding whose bus has no DBC cannot be
// resolved to a CAN id — a load error, not a silent clean fall-through.
fn test_named_alive_without_dbc_is_error() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_nodbc_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'n.toml'), '
[bus.can0]
interface = "can0"
fd = false
core = 0
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "t" # trailing comment (vlang/v#27684)
[telemetry]
bus = "can0"
[target]
kind    = "threadx"
tick_ms = 1
[nm]
node  = 0x11
alive = "AliveMsg"
peers = [0x500, 0x53F]
[isotp]
bus   = "can0"
rx_id = 0x101
tx_id = 0x102
') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'system.toml'), '
[bus.compute]
interface = "can0"
[[node]]
name = "a"
ecu = "n.toml"
buses = ["compute"]
nm = 0x11
trace = 1
') or {
		panic(err)
	}
	mut sys := parse_system(os.join_path(dir, 'system.toml')) or { panic(err) }
	load_errs := sys.load_nodes()
	assert load_errs.any(it.contains('no `dbc` to resolve')), load_errs.str()
}

// --- codex #141 round-11 fixes ---

// REQ-TOPO-005: loom2v's parse_telemetry defaults an omitted `enabled` to false,
// so [telemetry] with a bus but no enabled key does NOT give a threadx node its
// telemetry channel — it fails the same way a missing [telemetry] does.
fn test_telemetry_enabled_defaults_false() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_tenon_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'n.toml'), '
[bus.can0]
interface = "can0"
fd = false
core = 0
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "t" # trailing comment (vlang/v#27684)
[target]
kind    = "threadx"
tick_ms = 1
[telemetry]
bus = "can0"
') or {
		panic(err)
	}
	view := load_node(os.join_path(dir, 'n.toml')) or { panic(err) }
	assert !view.has_telemetry, 'omitted [telemetry].enabled must default to false (loom2v parse_telemetry)'
}

// REQ-TOPO-001: a threadx node whose telemetry interface is a local bus no system
// bus declares transmits telemetry on an undeclared channel — flagged even with
// no application signal on it.
fn test_undeclared_telemetry_interface_is_error() {
	mut s := clean_system()
	s.nodes[0].view.is_threadx = true
	s.nodes[0].view.comm_thread_on = true
	s.nodes[0].view.has_telemetry = true
	s.nodes[0].view.telem_bus = 'can9' // not a system bus interface
	s.nodes[0].view.nm_bus = 'can9'
	s.nodes[0].view.local_buses = ['can0', 'can9']
	assert issue_msgs(validate_system(s)).any(it.contains('[bus.can9]') && it.contains('telemetry')), issue_msgs(validate_system(s)).str()
}

// --- codex #141 round-12 fixes ---

// REQ-TOPO-006: any route in a COMPOSED system is rejected — sysgen lowers routes
// only in the dissolution model, so a composed route would validate clean with no
// forwarder at runtime (codex #164). (Dissolved: both signal routes (P2a) and frame
// routes (P2b) are accepted — see the dissolved route + frame-contract tests.)
fn test_composed_route_rejected() {
	mut s := clean_system()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	s.nodes[0].buses = ['compute', 'edge']
	s.nodes[0].view.local_buses = ['can0', 'can1']
	s.routes << Route{
		gateway: 'sysnode'
		frame:   'VehFrame'
		from:    'compute'
		to:      'edge'
	}
	assert issue_msgs(validate_system(s)).any(it.contains('only generated in the dissolution model')), issue_msgs(validate_system(s)).str()
}

// frame_route_system builds a 2-bus dissolved system with a gateway raw-forwarding
// frame "DiagFrame" compute->edge, backed by the two per-bus DBC bodies given.
fn frame_route_system(tag string, compute_dbc string, edge_dbc string) (string, System) {
	dir := os.join_path(os.temp_dir(), 'sysmodel_${tag}_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	os.write_file(os.join_path(dir, 'compute.dbc'), compute_dbc) or { panic(err) }
	os.write_file(os.join_path(dir, 'edge.dbc'), edge_dbc) or { panic(err) }
	s := System{
		dir:    dir
		buses:  [
			Bus{
				name:      'compute'
				interface: 'can0'
				dbc:       'compute.dbc'
			},
			Bus{
				name:      'edge'
				interface: 'can1'
				dbc:       'edge.dbc'
			},
		]
		nodes:  [
			Node{
				name:  'gw'
				buses: ['compute', 'edge']
				view:  NodeView{
					local_buses: ['can0', 'can1']
				}
			},
		]
		routes: [
			Route{
				gateway: 'gw'
				frame:   'DiagFrame'
				from:    'compute'
				to:      'edge'
			},
		]
	}
	return dir, s
}

// a cyclic (GenMsgCycleTime 100) DiagFrame — a raw frame route requires a cyclic frame.
const diag_compute = 'VERSION ""\nBU_: prod gw\nBO_ 1024 DiagFrame: 8 prod\n SG_ Code : 0|32@1+ (1,0) [0|4294967295] "" gw\nBA_DEF_ BO_ "GenMsgCycleTime" INT 0 100000;\nBA_ "GenMsgCycleTime" BO_ 1024 100;\n'
const diag_edge = 'VERSION ""\nBU_: gw cons\nBO_ 1024 DiagFrame: 8 gw\n SG_ Code : 0|32@1+ (1,0) [0|4294967295] "" cons\nBA_DEF_ BO_ "GenMsgCycleTime" INT 0 100000;\nBA_ "GenMsgCycleTime" BO_ 1024 100;\n'

// REQ-TOPO-007: a raw frame forward is VALID when both buses define the frame with
// an identical wire contract (only the sender/receiver node names differ).
fn test_frame_route_identical_contract_ok() {
	// same wire, different receiver node (cons vs gw) — the topology is not compared.
	dir, s := frame_route_system('frok', diag_compute, diag_edge)
	defer {
		os.rmdir_all(dir) or {}
	}
	assert issue_msgs(check_route_dbc(s)).len == 0, issue_msgs(check_route_dbc(s)).str()
}

// REQ-TOPO-007: an EVENT frame (no GenMsgCycleTime) can't be raw-forwarded — under
// backpressure the forwarder samples the freshest PDU, which drops events.
fn test_frame_route_event_frame_rejected() {
	compute := 'VERSION ""\nBU_: prod gw\nBO_ 1024 DiagFrame: 8 prod\n SG_ Code : 0|32@1+ (1,0) [0|4294967295] "" gw\n'
	edge := 'VERSION ""\nBU_: gw cons\nBO_ 1024 DiagFrame: 8 gw\n SG_ Code : 0|32@1+ (1,0) [0|4294967295] "" cons\n'
	dir, s := frame_route_system('frevt', compute, edge)
	defer {
		os.rmdir_all(dir) or {}
	}
	assert issue_msgs(check_route_dbc(s)).any(it.contains('not cyclic')), issue_msgs(check_route_dbc(s)).str()
}

// REQ-TOPO-007: a signal-semantics mismatch (differing factor => a different
// physical value from the same raw bits) forces a signal route, not a raw forward.
fn test_frame_route_factor_mismatch_rejected() {
	edge := 'VERSION ""\nBU_: gw cons\nBO_ 1024 DiagFrame: 8 gw\n SG_ Code : 0|32@1+ (0.1,0) [0|429496729.5] "" cons\n'
	dir, s := frame_route_system('frfac', diag_compute, edge)
	defer {
		os.rmdir_all(dir) or {}
	}
	assert issue_msgs(check_route_dbc(s)).any(it.contains('factor') && it.contains('signal route')), issue_msgs(check_route_dbc(s)).str()
}

// REQ-TOPO-007: the destination bus must define the forwarded frame — else there is
// no contract to agree with.
fn test_frame_route_missing_on_dest_rejected() {
	edge := 'VERSION ""\nBU_: gw cons\nBO_ 1025 OtherFrame: 8 gw\n SG_ X : 0|8@1+ (1,0) [0|255] "" cons\n'
	dir, s := frame_route_system('frmiss', diag_compute, edge)
	defer {
		os.rmdir_all(dir) or {}
	}
	assert issue_msgs(check_route_dbc(s)).any(it.contains('not defined in destination')), issue_msgs(check_route_dbc(s)).str()
}

// REQ-TOPO-007: an EXTENDED-id frame CAN be raw-forwarded now (the driver Frame carries
// an ext flag) as long as both buses agree on the id width. 1024 | 0x80000000 sets the
// EFF bit, so candb reports ext = true (id 0x400).
fn test_frame_route_extended_id_matching_ok() {
	body := fn (recv string) string {
		return 'VERSION ""\nBU_: gw ${recv}\nBO_ 2147484672 DiagFrame: 8 gw\n SG_ Code : 0|32@1+ (1,0) [0|4294967295] "" ${recv}\nBA_DEF_ BO_ "GenMsgCycleTime" INT 0 100000;\nBA_ "GenMsgCycleTime" BO_ 2147484672 100;\n'
	}
	dir, s := frame_route_system('frextok', body('gw'), body('cons'))
	defer {
		os.rmdir_all(dir) or {}
	}
	assert issue_msgs(check_route_dbc(s)).len == 0, issue_msgs(check_route_dbc(s)).str()
}

// REQ-TOPO-007: a std<->ext width MISMATCH can't be raw-forwarded (the forward can't
// change the id width) — must be a signal route.
fn test_frame_route_id_width_mismatch_rejected() {
	compute := 'VERSION ""\nBU_: prod gw\nBO_ 2147484672 DiagFrame: 8 prod\n SG_ Code : 0|32@1+ (1,0) [0|4294967295] "" gw\nBA_DEF_ BO_ "GenMsgCycleTime" INT 0 100000;\nBA_ "GenMsgCycleTime" BO_ 2147484672 100;\n' // ext
	edge := 'VERSION ""\nBU_: gw cons\nBO_ 1024 DiagFrame: 8 gw\n SG_ Code : 0|32@1+ (1,0) [0|4294967295] "" cons\nBA_DEF_ BO_ "GenMsgCycleTime" INT 0 100000;\nBA_ "GenMsgCycleTime" BO_ 1024 100;\n' // std
	dir, s := frame_route_system('frwidth', compute, edge)
	defer {
		os.rmdir_all(dir) or {}
	}
	assert issue_msgs(check_route_dbc(s)).any(it.contains('id width differs')), issue_msgs(check_route_dbc(s)).str()
}

// REQ-TOPO-007: an unflagged id above the 11-bit standard range can't be raw-forwarded
// (the standard-id send omits CAN_EFF_FLAG). 2048 = 0x800, one past the standard range.
fn test_frame_route_id_above_standard_rejected() {
	compute := 'VERSION ""\nBU_: prod gw\nBO_ 2048 DiagFrame: 8 prod\n SG_ Code : 0|32@1+ (1,0) [0|4294967295] "" gw\n'
	edge := 'VERSION ""\nBU_: gw cons\nBO_ 2048 DiagFrame: 8 gw\n SG_ Code : 0|32@1+ (1,0) [0|4294967295] "" cons\n'
	dir, s := frame_route_system('frbig', compute, edge)
	defer {
		os.rmdir_all(dir) or {}
	}
	assert issue_msgs(check_route_dbc(s)).any(it.contains('standard range')), issue_msgs(check_route_dbc(s)).str()
}

// REQ-TOPO-007: the two buses must share the fd mode — Channel.send picks classic vs
// FD from the destination, and Frame carries no received-format flag, so a mixed pair
// would silently reframe the PDU.
fn test_frame_route_fd_mismatch_rejected() {
	edge := 'VERSION ""\nBU_: gw cons\nBO_ 1024 DiagFrame: 8 gw\n SG_ Code : 0|32@1+ (1,0) [0|4294967295] "" cons\n'
	dir, mut s := frame_route_system('frfd', diag_compute, edge)
	defer {
		os.rmdir_all(dir) or {}
	}
	s.buses[1].fd = true // edge is FD, compute is classic
	assert issue_msgs(check_route_dbc(s)).any(it.contains('CAN-FD')), issue_msgs(check_route_dbc(s)).str()
}

// REQ-TOPO-001/007: a frame route carries EVERY signal of its frame, so it satisfies
// a cross-bus consumer of a signal that frame contains (when the signal is produced
// on the source bus) — reachability trusts the raw forward, like a signal route.
fn test_frame_route_satisfies_reachability() {
	compute := 'VERSION ""\nBU_: prod gw\nBO_ 1024 DiagFrame: 8 prod\n SG_ Temp : 0|8@1+ (1,0) [0|255] "" gw\n'
	edge := 'VERSION ""\nBU_: gw cons\nBO_ 1024 DiagFrame: 8 gw\n SG_ Temp : 0|8@1+ (1,0) [0|255] "" cons\n'
	dir, mut s := frame_route_system('frreach', compute, edge)
	defer {
		os.rmdir_all(dir) or {}
	}
	s.signals << SysSignal{
		name:     'Temp'
		bus:      'compute'
		producer: 'prod'
		frame:    'DiagFrame'
	}
	assert signal_routed_to(s, 'Temp', 'edge'), 'frame route carries Temp onto edge'
	// a signal the frame does NOT contain is not satisfied by the route
	assert !signal_routed_to(s, 'Missing', 'edge')
}

// REQ-TOPO-012: the destination DBC must name the gateway (or a placeholder) as the
// frame's transmitter — another named sender would be a second on-wire writer.
fn test_frame_route_wrong_dest_sender_rejected() {
	edge := 'VERSION ""\nBU_: evil cons\nBO_ 1024 DiagFrame: 8 evil\n SG_ Code : 0|32@1+ (1,0) [0|4294967295] "" cons\n'
	dir, s := frame_route_system('frsend', diag_compute, edge)
	defer {
		os.rmdir_all(dir) or {}
	}
	assert issue_msgs(check_route_dbc(s)).any(it.contains('not the gateway')), issue_msgs(check_route_dbc(s)).str()
}

// REQ-TOPO-012: a raw frame route is the SOLE writer of the PDU — two raw routes onto
// the same destination frame collide even when the SAME gateway owns both (unlike
// composing signal routes).
fn test_two_raw_routes_same_gateway_collide() {
	edge := 'VERSION ""\nBU_: gw cons\nBO_ 1024 DiagFrame: 8 gw\n SG_ Code : 0|32@1+ (1,0) [0|4294967295] "" cons\n'
	dir, mut s := frame_route_system('frdup', diag_compute, edge)
	defer {
		os.rmdir_all(dir) or {}
	}
	s.routes << Route{
		gateway: 'gw'
		frame:   'DiagFrame'
		from:    'compute'
		to:      'edge'
	}
	assert issue_msgs(check_routes(s, true)).any(it.contains('sole writer')), issue_msgs(check_routes(s,
		true)).str()
}

// REQ-TOPO-007: a sub-tick cadence (< 10 ms comm-bridge tick) can't be preserved.
fn test_frame_route_subtick_cadence_rejected() {
	body := fn (recv string) string {
		return 'VERSION ""\nBU_: gw ${recv}\nBO_ 1024 DiagFrame: 8 gw\n SG_ Code : 0|32@1+ (1,0) [0|4294967295] "" ${recv}\nBA_DEF_ BO_ "GenMsgCycleTime" INT 0 100000;\nBA_ "GenMsgCycleTime" BO_ 1024 5;\n'
	}
	dir, s := frame_route_system('frtick', body('gw'), body('cons'))
	defer {
		os.rmdir_all(dir) or {}
	}
	assert issue_msgs(check_route_dbc(s)).any(it.contains('below the 10 ms')), issue_msgs(check_route_dbc(s)).str()
}

// REQ-TOPO-007: a multiplexed frame is not raw-forwarded (candb can't model SG_MUL_VAL_).
fn test_frame_route_multiplexed_rejected() {
	mux := 'VERSION ""\nBU_: prod gw\nBO_ 1024 DiagFrame: 8 prod\n SG_ Sel M : 0|8@1+ (1,0) [0|255] "" gw\n SG_ A m0 : 8|8@1+ (1,0) [0|255] "" gw\nBA_DEF_ BO_ "GenMsgCycleTime" INT 0 100000;\nBA_ "GenMsgCycleTime" BO_ 1024 100;\n'
	dir, s := frame_route_system('frmux', mux, mux.replace('prod', 'x').replace('"" gw', '"" cons'))
	defer {
		os.rmdir_all(dir) or {}
	}
	assert issue_msgs(check_route_dbc(s)).any(it.contains('multiplexed')), issue_msgs(check_route_dbc(s)).str()
}

// REQ-TOPO-007: a duplicate SG_ name makes the contract comparison ambiguous.
fn test_frame_route_duplicate_signal_rejected() {
	dup := 'VERSION ""\nBU_: prod gw\nBO_ 1024 DiagFrame: 8 prod\n SG_ Code : 0|16@1+ (1,0) [0|65535] "" gw\n SG_ Code : 16|16@1+ (1,0) [0|65535] "" gw\nBA_DEF_ BO_ "GenMsgCycleTime" INT 0 100000;\nBA_ "GenMsgCycleTime" BO_ 1024 100;\n'
	dir, s := frame_route_system('frdupsig', dup, dup.replace('prod', 'x').replace('"" gw', '"" cons'))
	defer {
		os.rmdir_all(dir) or {}
	}
	assert issue_msgs(check_route_dbc(s)).any(it.contains('more than once')), issue_msgs(check_route_dbc(s)).str()
}

// REQ-TOPO-007: raw forwarding keeps the SOURCE rate, so the two buses must agree on
// the frame cadence — else the destination's rx-deadline monitor trips.
fn test_frame_route_cadence_mismatch_rejected() {
	compute := 'VERSION ""\nBU_: prod gw\nBO_ 1024 DiagFrame: 8 prod\n SG_ Code : 0|32@1+ (1,0) [0|4294967295] "" gw\nBA_DEF_ BO_ "GenMsgCycleTime" INT 0 100000;\nBA_ "GenMsgCycleTime" BO_ 1024 100;\n'
	edge := 'VERSION ""\nBU_: gw cons\nBO_ 1024 DiagFrame: 8 gw\n SG_ Code : 0|32@1+ (1,0) [0|4294967295] "" cons\nBA_DEF_ BO_ "GenMsgCycleTime" INT 0 100000;\nBA_ "GenMsgCycleTime" BO_ 1024 200;\n'
	dir, s := frame_route_system('frcyc', compute, edge)
	defer {
		os.rmdir_all(dir) or {}
	}
	assert issue_msgs(check_route_dbc(s)).any(it.contains('cadence differs')), issue_msgs(check_route_dbc(s)).str()
}

// REQ-TOPO-002: a telemetry id equal to ANOTHER node's alive id collides on the
// wire — checked against every active NM participant, not just the sender's range.
fn test_telemetry_id_aliases_other_node_alive() {
	mut s := clean_system()
	// node 0 has NO NM of its own but transmits telemetry at 0x513 = node 1's alive
	s.nodes[0].view.is_threadx = true
	s.nodes[0].view.comm_thread_on = true
	s.nodes[0].view.has_telemetry = true
	s.nodes[0].view.telem_bus = 'can0'
	s.nodes[0].view.nm_bus = 'can0'
	s.nodes[0].view.has_nm = false
	s.nodes[0].view.nm_enabled = false
	s.nodes[0].view.telem_id = 0x513 // == node 1's alive id
	// node 1 is an active NM participant with alive 0x513 (from clean_system)
	s.nodes[1].view.nm_bus = 'can0'
	assert issue_msgs(validate_system(s)).any(it.contains('telemetry id 0x513')
		&& it.contains('NM alive id of "domain"')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-002: a threadx node's exec-hook trace record frame (default 0x7e5)
// must not collide with another trace/telemetry frame on the same bus.
fn test_trace_record_id_collision_is_error() {
	mut s := clean_system()
	for i in 0 .. 2 {
		s.nodes[i].view.is_threadx = true
		s.nodes[i].view.comm_thread_on = true
		s.nodes[i].view.has_telemetry = true
		s.nodes[i].view.telem_bus = 'can0'
		s.nodes[i].view.nm_bus = 'can0'
		s.nodes[i].view.telem_id = u32(0x7a0 + i) // distinct telemetry ids
		s.nodes[i].view.trace_on = true
		s.nodes[i].view.trace_record_id = 0x7e5 // both default -> collide
	}
	assert issue_msgs(validate_system(s)).any(it.contains('trace record id 0x7e5')
		&& it.contains('single-writer')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-004: a DISABLED [nm] block with a named alive binding needs no DBC —
// loom2v resolves no binding for an inactive NM, so it must not be a load error.
fn test_named_alive_inactive_nm_no_dbc_ok() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_inactnm_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	// no [target] threadx -> nm_enabled = false, so the named alive is inert
	os.write_file(os.join_path(dir, 'n.toml'), '
[bus.can0]
interface = "can0"
fd = false
core = 0
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "t" # trailing comment (vlang/v#27684)
[nm]
node  = 0x11
alive = "AliveMsg"
peers = [0x500, 0x53F]
[isotp]
bus   = "can0"
rx_id = 0x101
tx_id = 0x102
') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'system.toml'), '
[bus.compute]
interface = "can0"
[[node]]
name = "a"
ecu = "n.toml"
buses = ["compute"]
nm = 0x11
trace = 1
') or {
		panic(err)
	}
	mut sys := parse_system(os.join_path(dir, 'system.toml')) or { panic(err) }
	load_errs := sys.load_nodes()
	assert !load_errs.any(it.contains('alive')), 'inactive NM named alive must not require a DBC: ${load_errs}'
}

// --- codex #141 round-13 fixes ---

// REQ-TOPO-002: two nodes physically using the same ISO-TP diagnostic id collide
// on the wire even when their system.toml diag allocations differ.
fn test_isotp_id_collision_is_error() {
	mut s := clean_system()
	s.nodes[0].view.isotp_conns = [IsotpConn{
		iface: 'can0'
		rx_id: 0x700
	}]
	s.nodes[1].view.isotp_conns = [IsotpConn{
		iface: 'can0'
		rx_id: 0x700
	}] // same on-wire diag id
	assert issue_msgs(validate_system(s)).any(it.contains('[isotp] diagnostic id 0x700')
		&& it.contains('collides')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-002: a host (non-threadx) node with telemetry still transmits CpuLoad,
// so two host telemetry nodes sharing an id collide.
fn test_host_telemetry_id_collision() {
	mut s := clean_system()
	for i in 0 .. 2 {
		s.nodes[i].view.is_threadx = false // host target
		s.nodes[i].view.has_telemetry = true
		s.nodes[i].view.telem_bus = 'can0'
		s.nodes[i].view.telem_id = 0x7e0 // same id
	}
	assert issue_msgs(validate_system(s)).any(it.contains('telemetry id 0x7e0')
		&& it.contains('single-writer')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-002: a threadx node's shell.out response frame (default 0x7f1) is a
// real tx frame that must not collide with another node's telemetry/shell frame.
fn test_shell_out_id_collision_is_error() {
	mut s := clean_system()
	for i in 0 .. 2 {
		s.nodes[i].view.is_threadx = true
		s.nodes[i].view.comm_thread_on = true
		s.nodes[i].view.has_telemetry = true
		s.nodes[i].view.telem_bus = 'can0'
		s.nodes[i].view.nm_bus = 'can0'
		s.nodes[i].view.telem_id = u32(0x7a0 + i) // distinct telemetry ids
		s.nodes[i].view.shell_on = true
		s.nodes[i].view.shell_out_id = 0x7f1 // both default -> collide
	}
	assert issue_msgs(validate_system(s)).any(it.contains('shell out id 0x7f1')
		&& it.contains('single-writer')), issue_msgs(validate_system(s)).str()
}

// --- codex #141 round-14 fixes ---

// REQ-TOPO-002: the TraceModule transmits command RESPONSES (rsp_id, default
// 0x7e3) too, not just records — two nodes sharing a trace rsp id collide.
fn test_trace_rsp_id_collision() {
	mut s := clean_system()
	for i in 0 .. 2 {
		s.nodes[i].view.is_threadx = true
		s.nodes[i].view.comm_thread_on = true
		s.nodes[i].view.has_telemetry = true
		s.nodes[i].view.telem_bus = 'can0'
		s.nodes[i].view.nm_bus = 'can0'
		s.nodes[i].view.telem_id = u32(0x7a0 + i) // distinct telemetry
		s.nodes[i].view.trace_on = true
		s.nodes[i].view.trace_record_id = u32(0x7b0 + i) // distinct records
		s.nodes[i].view.trace_rsp_id = 0x7e3 // same rsp -> collide
	}
	assert issue_msgs(validate_system(s)).any(it.contains('trace rsp id 0x7e3')
		&& it.contains('single-writer')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-002: a host node can trace on [trace].bus with telemetry DISABLED, so
// two such nodes with colliding record ids must still be caught.
fn test_host_trace_without_telemetry_collision() {
	mut s := clean_system()
	for i in 0 .. 2 {
		s.nodes[i].view.is_threadx = false // host target
		s.nodes[i].view.has_telemetry = false // telemetry off
		s.nodes[i].view.trace_on = true
		s.nodes[i].view.trace_bus = 'can0' // trace rides the compute bus
		s.nodes[i].view.trace_record_id = 0x7e5 // same record id -> collide
		// host trace generates only for the single-partition, no-COM-bridge shape
		s.nodes[i].view.partition_count = 1
		s.nodes[i].view.produces = map[string][]string{}
		s.nodes[i].view.consumes = map[string][]string{}
	}
	assert issue_msgs(validate_system(s)).any(it.contains('trace record id 0x7e5')
		&& it.contains('single-writer')), issue_msgs(validate_system(s)).str()
}

// --- codex #141 round-15 fixes ---

// REQ-TOPO-002: a module endpoint BOUND to a DBC message name is that frame by
// design (loom2v supports it) — it must NOT be flagged as aliasing an application
// frame. Here trace.record binds to the DBC message; expect no alias error.
fn test_bound_endpoint_not_dbc_alias() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_bound_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""

BU_: a

BO_ 288 TraceRecord: 8 a
 SG_ X : 0|8@1+ (1,0) [0|255] "" a
') or {
		panic(err)
	}
	mut s := System{
		dir:   dir
		buses: [
			Bus{
				name:      'compute'
				interface: 'can0'
				dbc:       'compute.dbc'
			},
		]
		nodes: [
			Node{
				name:  'a'
				buses: ['compute']
				view:  NodeView{
					is_threadx:        true
					comm_thread_on:    true
					has_telemetry:     true
					telem_bus:         'can0'
					trace_on:          true
					trace_record_name: 'trace_record' // snake of "TraceRecord" -> 0x120
					trace_rsp_id:      0x7e3
				}
			},
		]
	}
	// the bound record resolves to 0x120 (=TraceRecord) but must NOT be an alias error
	assert !issue_msgs(check_telemetry_frames(s)).any(it.contains('aliases DBC application frame')), issue_msgs(check_telemetry_frames(s)).str()
}

// REQ-TOPO-002: a node's module RECEIVE id (trace cmd, default 0x7e2) is reserved
// — another node transmitting telemetry there would be misrouted into on_cmd.
fn test_module_rx_id_reserved() {
	mut s := clean_system()
	// node 0 traces: distinct tx ids + the default rx ids (0x7e2 cmd, 0x7e6 dump_fc)
	s.nodes[0].view.is_threadx = true
	s.nodes[0].view.comm_thread_on = true
	s.nodes[0].view.has_telemetry = true
	s.nodes[0].view.telem_bus = 'can0'
	s.nodes[0].view.nm_bus = 'can0'
	s.nodes[0].view.telem_id = 0x7a0
	s.nodes[0].view.trace_on = true
	s.nodes[0].view.trace_record_id = 0x7a1
	s.nodes[0].view.trace_rsp_id = 0x7a2
	s.nodes[0].view.trace_cmd_id = 0x7e2 // reserved rx
	s.nodes[0].view.trace_dump_fc_id = 0x7e6 // reserved rx
	s.nodes[1].view.is_threadx = true
	s.nodes[1].view.comm_thread_on = true
	s.nodes[1].view.has_telemetry = true
	s.nodes[1].view.telem_bus = 'can0'
	s.nodes[1].view.nm_bus = 'can0'
	s.nodes[1].view.telem_id = 0x7e2 // transmits at node 0's reserved trace cmd id
	assert issue_msgs(validate_system(s)).any(it.contains('telemetry id 0x7e2')
		&& it.contains('trace cmd (rx) id of "sysnode"')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-002: a named binding resolves the way loom2v does (snake-normalized),
// so record = "trace_record" hits DBC "TraceRecord" — two nodes both binding it
// (to the same id) collide.
fn test_named_binding_snake_normalized() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_snake_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""

BU_: a b

BO_ 300 TraceRecord: 8 a
 SG_ X : 0|8@1+ (1,0) [0|255] "" b
') or {
		panic(err)
	}
	mut s := System{
		dir:   dir
		buses: [
			Bus{
				name:      'compute'
				interface: 'can0'
				dbc:       'compute.dbc'
			},
		]
		nodes: [
			Node{
				name:  'a'
				buses: ['compute']
				view:  NodeView{
					is_threadx:        true
					comm_thread_on:    true
					has_telemetry:     true
					telem_bus:         'can0'
					telem_id:          0x7a0
					trace_on:          true
					trace_record_name: 'trace_record' // -> 0x12c
					trace_rsp_id:      0x7a1
				}
			},
			Node{
				name:  'b'
				buses: ['compute']
				view:  NodeView{
					is_threadx:        true
					comm_thread_on:    true
					has_telemetry:     true
					telem_bus:         'can0'
					telem_id:          0x7a2
					trace_on:          true
					trace_record_name: 'TraceRecord' // same PDU, different spelling -> 0x12c
					trace_rsp_id:      0x7a3
				}
			},
		]
	}
	assert issue_msgs(check_telemetry_frames(s)).any(it.contains('trace record id 0x12c')
		&& it.contains('single-writer')), issue_msgs(check_telemetry_frames(s)).str()
}

// REQ-TOPO-004: an active NM alive id above 0x7ff is masked to 11 bits by the
// FDCAN backend, so it must be rejected (0x811 goes out as 0x11).
fn test_active_nm_alive_over_11bit_is_error() {
	mut s := clean_system()
	s.nodes[0].view.peers_lo = 0x800
	s.nodes[0].view.peers_hi = 0x83f
	s.nodes[0].view.alive = 0x811
	s.nodes[1].view.peers_lo = 0x800
	s.nodes[1].view.peers_hi = 0x83f
	s.nodes[1].view.alive = 0x813
	assert issue_msgs(validate_system(s)).any(it.contains('exceeds 0x7ff') && it.contains('11-bit')), issue_msgs(validate_system(s)).str()
}

// --- codex #141 round-16 fixes ---

// REQ-TOPO-005: a node's local [bus.X].fd must match the system bus contract.
fn test_fd_mode_mismatch_is_error() {
	mut s := clean_system()
	s.buses[0].fd = false // system bus is classic
	s.nodes[0].view.local_bus_fd = {
		'can0': true
	} // but the node opens it as FD
	assert issue_msgs(validate_system(s)).any(it.contains('fd = true')
		&& it.contains('one CAN mode per wire')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-002: shell.fc (default 0x7f2) is a reserved RX id — another node
// transmitting there is misrouted into g_sh.on_fc.
fn test_shell_fc_id_reserved() {
	mut s := clean_system()
	s.nodes[0].view.is_threadx = true
	s.nodes[0].view.comm_thread_on = true
	s.nodes[0].view.has_telemetry = true
	s.nodes[0].view.telem_bus = 'can0'
	s.nodes[0].view.nm_bus = 'can0'
	s.nodes[0].view.telem_id = 0x7a0
	s.nodes[0].view.shell_on = true
	s.nodes[0].view.shell_out_id = 0x7f1
	s.nodes[0].view.shell_in_id = 0x7f0
	s.nodes[0].view.shell_fc_id = 0x7f2 // reserved rx
	s.nodes[1].view.is_threadx = true
	s.nodes[1].view.comm_thread_on = true
	s.nodes[1].view.has_telemetry = true
	s.nodes[1].view.telem_bus = 'can0'
	s.nodes[1].view.nm_bus = 'can0'
	s.nodes[1].view.telem_id = 0x7f2 // transmits at node 0's reserved shell fc id
	assert issue_msgs(validate_system(s)).any(it.contains('telemetry id 0x7f2')
		&& it.contains('shell fc (rx) id of "sysnode"')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-002: a named module binding that resolves to no DBC message fails
// loom2v generation, so syscheck must reject it (not silently use the default id).
fn test_unresolved_named_binding_is_error() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_unres_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""

BU_: a

BO_ 288 Other: 8 a
 SG_ X : 0|32@1+ (1,0) [0|4294967295] "" a
') or {
		panic(err)
	}
	mut s := System{
		dir:   dir
		buses: [
			Bus{
				name:      'compute'
				interface: 'can0'
				dbc:       'compute.dbc'
			},
		]
		nodes: [
			Node{
				name:  'a'
				buses: ['compute']
				view:  NodeView{
					is_threadx:        true
					comm_thread_on:    true
					has_telemetry:     true
					telem_bus:         'can0'
					telem_id:          0x7a0
					trace_on:          true
					trace_record_name: 'NoSuchMessage' // not in the DBC
					trace_rsp_id:      0x7a1
				}
			},
		]
	}
	assert issue_msgs(validate_system(s)).any(it.contains('NoSuchMessage')
		&& it.contains('does not exist')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-002: a MULTI-partition host node builds WITHOUT trace, so its trace
// ids are not on the wire and must not be reserved/collision-checked.
fn test_multipartition_host_trace_not_reserved() {
	mut s := clean_system()
	// two host nodes, each multi-partition, both "trace" at 0x7e5 — but neither
	// actually generates trace, so there must be NO collision reported.
	for i in 0 .. 2 {
		s.nodes[i].view.is_threadx = false
		s.nodes[i].view.has_telemetry = false
		s.nodes[i].view.trace_on = true
		s.nodes[i].view.trace_bus = 'can0'
		s.nodes[i].view.trace_record_id = 0x7e5
		s.nodes[i].view.partition_count = 3 // multi-partition -> no host trace
		s.nodes[i].view.produces = map[string][]string{}
		s.nodes[i].view.consumes = map[string][]string{}
	}
	assert !issue_msgs(validate_system(s)).any(it.contains('trace record id 0x7e5')), issue_msgs(validate_system(s)).str()
}

// --- codex #141 round-17: run the real loom2v per node ---

// REQ-TOPO-005: a node that passes ecucheck (valid schema) but that loom2v cannot
// generate (here a threadx [trace].level the exec-hook recorder can't produce) is
// caught by the loom2v gate, so a clean syscheck implies a generatable node. This
// one covers the whole family of round-17 target constraints at once.
fn test_node_generatable_gate_catches_loom2v_panic() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_gen_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""

BU_: a

BO_ 288 VehSpeedFrame: 8 a
 SG_ VehicleSpeed : 0|32@1+ (1,0) [0|4294967295] "" a
') or {
		panic(err)
	}
	// a schema-valid threadx node whose [trace].level = "fb" loom2v rejects
	os.write_file(os.join_path(dir, 'n.toml'), '
[bus.can0]
interface = "can0"
fd = false
core = 0
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "t" # trailing comment (vlang/v#27684)
[target]
kind    = "threadx"
tick_ms = 1
[telemetry]
enabled   = true
bus       = "can0"
id        = 0x7E0
[trace]
enabled = true
bus     = "can0"
level   = "fb"
') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'system.toml'), '
[bus.compute]
interface = "can0"
dbc = "compute.dbc"
[[node]]
name = "a"
ecu = "n.toml"
buses = ["compute"]
nm = 0x11
trace = 1
') or {
		panic(err)
	}
	mut sys := parse_system(os.join_path(dir, 'system.toml')) or { panic(err) }
	sys.load_nodes()
	assert issue_msgs(validate_system(sys)).any(it.contains('not generatable')), issue_msgs(validate_system(sys)).str()
}

// --- codex #141 round-18 fixes ---

// REQ-TOPO-002: dump_fc reserves an rx id ONLY when explicitly bound — an unbound
// node (the normal case) has no dump_fc receiver, so a peer at 0x7e6 is fine.
fn test_unbound_dump_fc_not_reserved() {
	mut s := clean_system()
	s.nodes[0].view.is_threadx = true
	s.nodes[0].view.comm_thread_on = true
	s.nodes[0].view.has_telemetry = true
	s.nodes[0].view.telem_bus = 'can0'
	s.nodes[0].view.nm_bus = 'can0'
	s.nodes[0].view.telem_id = 0x7a0
	s.nodes[0].view.trace_on = true
	s.nodes[0].view.trace_record_id = 0x7a1
	s.nodes[0].view.trace_rsp_id = 0x7a2
	s.nodes[0].view.trace_cmd_id = 0x7e2
	s.nodes[0].view.trace_dump_fc_id = 0x7e6
	s.nodes[0].view.trace_dump_fc_bound = false // NOT bound -> no receiver
	s.nodes[1].view.is_threadx = true
	s.nodes[1].view.comm_thread_on = true
	s.nodes[1].view.has_telemetry = true
	s.nodes[1].view.telem_bus = 'can0'
	s.nodes[1].view.nm_bus = 'can0'
	s.nodes[1].view.telem_id = 0x7e6 // == node 0's unbound dump_fc id -> should be OK
	assert !issue_msgs(validate_system(s)).any(it.contains('0x7e6')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-002: bound dump_fc IS reserved.
fn test_bound_dump_fc_reserved() {
	mut s := clean_system()
	s.nodes[0].view.is_threadx = true
	s.nodes[0].view.comm_thread_on = true
	s.nodes[0].view.has_telemetry = true
	s.nodes[0].view.telem_bus = 'can0'
	s.nodes[0].view.nm_bus = 'can0'
	s.nodes[0].view.telem_id = 0x7a0
	s.nodes[0].view.trace_on = true
	s.nodes[0].view.trace_record_id = 0x7a1
	s.nodes[0].view.trace_rsp_id = 0x7a2
	s.nodes[0].view.trace_cmd_id = 0x7e2
	s.nodes[0].view.trace_dump_fc_id = 0x7e6
	s.nodes[0].view.trace_dump_fc_bound = true // bound -> reserved
	s.nodes[1].view.is_threadx = true
	s.nodes[1].view.comm_thread_on = true
	s.nodes[1].view.has_telemetry = true
	s.nodes[1].view.telem_bus = 'can0'
	s.nodes[1].view.nm_bus = 'can0'
	s.nodes[1].view.telem_id = 0x7e6 // collides with node 0's bound dump_fc rx id
	assert issue_msgs(validate_system(s)).any(it.contains('telemetry id 0x7e6') && it.contains('dump_fc')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-002: a single-partition HOST trace runner sends inline CpuLoad only,
// never LoadDetail — a peer using that detail id is not a collision.
fn test_host_trace_detail_not_counted() {
	mut s := clean_system()
	s.nodes[0].view.is_threadx = false // host trace runner
	s.nodes[0].view.has_telemetry = true
	s.nodes[0].view.telem_bus = 'can0'
	s.nodes[0].view.telem_id = 0x7a0
	s.nodes[0].view.telem_detail_id = 0x7a1 // NOT sent by the host trace runner
	s.nodes[0].view.trace_on = true
	s.nodes[0].view.trace_bus = 'can0'
	s.nodes[0].view.trace_record_id = 0x7a2
	s.nodes[0].view.trace_rsp_id = 0x7a3
	s.nodes[0].view.partition_count = 1
	s.nodes[0].view.produces = map[string][]string{}
	s.nodes[0].view.consumes = map[string][]string{}
	s.nodes[1].view.telem_id = 0x7a1 // == node 0's (unsent) detail id -> OK
	s.nodes[1].view.is_threadx = false
	s.nodes[1].view.has_telemetry = true
	s.nodes[1].view.telem_bus = 'can0'
	assert !issue_msgs(validate_system(s)).any(it.contains('0x7a1')), issue_msgs(validate_system(s)).str()
}

// P3c-0: a traced BARE-METAL node keeps its own superloop, LoadDetail included — unlike the
// host runner above, its detail id IS on the wire and a peer reusing it collides.
fn test_baremetal_trace_detail_is_counted() {
	mut s := clean_system()
	s.nodes[0].view.is_threadx = false
	s.nodes[0].view.is_baremetal = true
	s.nodes[0].view.has_telemetry = true
	s.nodes[0].view.telem_bus = 'can0'
	s.nodes[0].view.telem_id = 0x7a0
	s.nodes[0].view.telem_detail_id = 0x7a1 // SENT by the superloop
	s.nodes[0].view.trace_on = true
	s.nodes[0].view.trace_level = 'fb'
	s.nodes[0].view.trace_bus = 'can0'
	s.nodes[0].view.trace_record_id = 0x7a2
	s.nodes[0].view.trace_rsp_id = 0x7a3
	s.nodes[0].view.partition_count = 1
	s.nodes[0].view.produces = map[string][]string{}
	s.nodes[0].view.consumes = map[string][]string{}
	assert trace_generated(s.nodes[0], s), 'the one-partition bare-metal shape is generated'
	assert !is_trace_host(s.nodes[0], s)
	s.nodes[1].view.telem_id = 0x7a1 // == node 0's detail id -> a real collision
	s.nodes[1].view.is_threadx = false
	s.nodes[1].view.has_telemetry = true
	s.nodes[1].view.telem_bus = 'can0'
	assert issue_msgs(validate_system(s)).any(it.contains('0x7a1')), issue_msgs(validate_system(s)).str()
}

// ...and syscheck agrees with loom2v about what the superloop refuses (the shared shape policy):
// a level it cannot record, or a trace bus other than the one channel it owns, reserves nothing.
fn test_baremetal_trace_refusals_match_loom2v() {
	mut s := clean_system()
	s.nodes[0].view.is_threadx = false
	s.nodes[0].view.is_baremetal = true
	s.nodes[0].view.has_telemetry = true
	s.nodes[0].view.telem_bus = 'can0'
	s.nodes[0].view.trace_on = true
	s.nodes[0].view.trace_level = 'thread+fb'
	s.nodes[0].view.partition_count = 1
	s.nodes[0].view.produces = map[string][]string{}
	s.nodes[0].view.consumes = map[string][]string{}
	assert !trace_generated(s.nodes[0], s), 'level thread+fb is refused on bare metal'
	s.nodes[0].view.trace_level = 'fb'
	assert trace_generated(s.nodes[0], s)
	s.nodes[0].view.trace_bus = 'can1'
	assert !trace_generated(s.nodes[0], s), 'the trace must ride the telemetry bus'
}

// REQ-TOPO-002: a DBC application frame in an active NM peer range is misread as
// an alive frame by the NM receiver.
fn test_app_frame_in_nm_range_is_error() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_appnm_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	// SpeedFrame id 0x511 sits inside the cluster range [0x500,0x53f]
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""

BU_: a

BO_ 1312 SpeedFrame: 8 a
 SG_ Speed : 0|32@1+ (1,0) [0|4294967295] "" a
') or {
		panic(err)
	}
	mut s := System{
		dir:   dir
		buses: [
			Bus{
				name:      'compute'
				interface: 'can0'
				dbc:       'compute.dbc'
			},
		]
		nodes: [
			Node{
				name:  'a'
				buses: ['compute']
				view:  NodeView{
					has_nm:      true
					nm_enabled:  true
					nm_bus:      'can0'
					peers_lo:    0x500
					peers_hi:    0x53f
					alive:       0x511
					has_alive:   true
					local_buses: ['can0']
				}
			},
		]
	}
	assert issue_msgs(check_telemetry_frames(s)).any(it.contains('SpeedFrame')
		&& it.contains('NM peer range')), issue_msgs(check_telemetry_frames(s)).str()
}

// --- codex #141 round-20 fixes ---

// REQ-TOPO-002: a DBC message BOUND as [nm].alive IS the alive frame, so it must
// NOT be flagged as an application frame in the NM peer range.
fn test_alive_bound_frame_not_flagged_as_app() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_alivebind_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	// AliveMsg at 0x511 (inside the cluster range) is the alive frame, not an app frame
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""

BU_: a

BO_ 1297 AliveMsg: 8 a
 SG_ X : 0|8@1+ (1,0) [0|255] "" a
') or {
		panic(err)
	}
	mut s := System{
		dir:   dir
		buses: [
			Bus{
				name:      'compute'
				interface: 'can0'
				dbc:       'compute.dbc'
			},
		]
		nodes: [
			Node{
				name:  'a'
				buses: ['compute']
				view:  NodeView{
					has_nm:             true
					nm_enabled:         true
					nm_bus:             'can0'
					peers_lo:           0x500
					peers_hi:           0x53f
					alive:              0x511 // resolved from the AliveMsg binding
					has_alive:          true
					alive_from_binding: true // AliveMsg is explicitly the alive frame
					local_buses:        ['can0']
				}
			},
		]
	}
	assert !issue_msgs(check_telemetry_frames(s)).any(it.contains('AliveMsg')
		&& it.contains('NM peer range')), issue_msgs(check_telemetry_frames(s)).str()
}

// REQ-TOPO-001: two differently-NAMED DBC messages at the SAME CAN id are one wire
// frame — two nodes each producing into one of them collide (ownership keyed by id).
fn test_frame_owner_keyed_by_can_id() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_dupframe_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	// FrameA and FrameB both at CAN id 0x120
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""

BU_: a b

BO_ 288 FrameA: 8 a
 SG_ A : 0|8@1+ (1,0) [0|255] "" b

BO_ 288 FrameB: 8 b
 SG_ B : 0|8@1+ (1,0) [0|255] "" a
') or {
		panic(err)
	}
	mut s := System{
		dir:   dir
		buses: [
			Bus{
				name:      'compute'
				interface: 'can0'
				dbc:       'compute.dbc'
			},
		]
		nodes: [
			Node{
				name:  'a'
				buses: ['compute']
				view:  NodeView{
					produces:    {
						'can0': ['A']
					}
					local_buses: ['can0']
				}
			},
			Node{
				name:  'b'
				buses: ['compute']
				view:  NodeView{
					produces:    {
						'can0': ['B']
					}
					local_buses: ['can0']
				}
			},
		]
	}
	assert issue_msgs(check_frame_single_writer(s)).any(it.contains('one frame owner')
		&& it.contains('288')), issue_msgs(check_frame_single_writer(s)).str()
}

// REQ-TOPO-002: a host node with a node-local [[route]] builds WITHOUT trace
// (loom2v trace_host needs routes.len == 0), so its trace ids are not reserved.
fn test_a_routed_node_without_dump_fc_reserves_nothing() {
	mut s := clean_system()
	for i in 0 .. 2 {
		s.nodes[i].view.is_threadx = false
		s.nodes[i].view.has_telemetry = false
		s.nodes[i].view.trace_on = true
		s.nodes[i].view.trace_bus = 'can0'
		s.nodes[i].view.trace_record_id = 0x7e5
		s.nodes[i].view.partition_count = 1
		s.nodes[i].view.has_route = true // a node-local route: the P3b bridge-owner shape
		s.nodes[i].view.produces = map[string][]string{}
		s.nodes[i].view.consumes = map[string][]string{}
	}
	// A bridged node traces TWO lanes (the bridge and its app partition), and loom2v refuses
	// that without dump_fc — only the ISO-TP block path carries a per-window header. So no
	// runner exists and syscheck must not reserve ids for one (emb#191 P3b).
	assert !issue_msgs(validate_system(s)).any(it.contains('trace record id 0x7e5')), issue_msgs(validate_system(s)).str()
}

// ...and WITH dump_fc it is a real bridge-owner runner, so the ids are reserved and two nodes
// claiming 0x7e5 on one interface collide — which is what a reservation is for.
fn test_a_routed_node_with_dump_fc_reserves_its_ids() {
	mut s := clean_system()
	for i in 0 .. 2 {
		s.nodes[i].view.is_threadx = false
		s.nodes[i].view.has_telemetry = false
		s.nodes[i].view.trace_on = true
		s.nodes[i].view.trace_bus = 'can0'
		s.nodes[i].view.trace_record_id = 0x7e5
		s.nodes[i].view.trace_dump_fc_bound = true
		s.nodes[i].view.partition_count = 1
		s.nodes[i].view.has_route = true
		s.nodes[i].view.produces = map[string][]string{}
		s.nodes[i].view.consumes = map[string][]string{}
	}
	assert issue_msgs(validate_system(s)).any(it.contains('trace record id 0x7e5')), issue_msgs(validate_system(s)).str()
}

// --- codex #141 round-21 fixes ---

// REQ-TOPO-002: a NUMERIC alive id does NOT exempt a same-id application frame —
// only a named-binding alive frame is legal in the range.
fn test_numeric_alive_does_not_exempt_app_frame() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_numalive_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""

BU_: a

BO_ 1297 SpeedFrame: 8 a
 SG_ Speed : 0|32@1+ (1,0) [0|4294967295] "" a
') or {
		panic(err)
	}
	mut s := System{
		dir:   dir
		buses: [
			Bus{
				name:      'compute'
				interface: 'can0'
				dbc:       'compute.dbc'
			},
		]
		nodes: [
			Node{
				name:  'a'
				buses: ['compute']
				view:  NodeView{
					has_nm:             true
					nm_enabled:         true
					nm_bus:             'can0'
					peers_lo:           0x500
					peers_hi:           0x53f
					alive:              0x511 // NUMERIC alive, not a DBC binding
					has_alive:          true
					alive_from_binding: false
					local_buses:        ['can0']
				}
			},
		]
	}
	// SpeedFrame at 0x511 is a real app frame colliding with the numeric alive id
	assert issue_msgs(check_telemetry_frames(s)).any(it.contains('SpeedFrame')
		&& it.contains('NM peer range')), issue_msgs(check_telemetry_frames(s)).str()
}

// REQ-TOPO-003: a declared bus DBC that cannot be parsed is a system error, not a
// silently-absent contract.
fn test_unreadable_bus_dbc_is_error() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_baddbc_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := System{
		dir:   dir
		buses: [
			Bus{
				name:      'compute'
				interface: 'can0'
				dbc:       'missing.dbc' // declared but does not exist
			},
		]
		nodes: [
			Node{
				name:  'a'
				buses: ['compute']
				view:  NodeView{
					local_buses: ['can0']
				}
			},
		]
	}
	assert issue_msgs(validate_system(s)).any(it.contains('cannot load declared DBC')
		&& it.contains('missing.dbc')), issue_msgs(validate_system(s)).str()
}

// --- codex #141 round-22 fixes ---

// REQ-TOPO-002: ISO-TP rx/tx ids include 0 (loom2v emits them as configured) —
// two nodes both defaulting/using rx_id = 0 collide on the wire.
fn test_isotp_id_zero_collides() {
	mut s := clean_system()
	s.nodes[0].view.isotp_conns = [
		IsotpConn{
			iface: 'can0'
			rx_id: 0
			tx_id: 0x701
		},
	]
	s.nodes[1].view.isotp_conns = [
		IsotpConn{
			iface: 'can0'
			rx_id: 0
			tx_id: 0x702
		},
	] // both rx at 0
	assert issue_msgs(validate_system(s)).any(it.contains('[isotp] diagnostic id 0x0')
		&& it.contains('collides')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-002: an ISO-TP rx id is reserved on its bus — a telemetry frame at the
// same id is misdelivered to the ISO-TP/UDS receiver.
fn test_isotp_rx_reserved_vs_telemetry() {
	mut s := clean_system()
	// node 0 is a host node with an isotp rx at 0x7e0 on can0
	s.nodes[0].view.isotp_conns = [
		IsotpConn{
			iface: 'can0'
			rx_id: 0x7e0
			tx_id: 0x7e1
		},
	]
	// node 1 transmits telemetry at 0x7e0 -> misrouted into the ISO-TP receiver
	s.nodes[1].view.has_telemetry = true
	s.nodes[1].view.telem_bus = 'can0'
	s.nodes[1].view.telem_id = 0x7e0
	assert issue_msgs(validate_system(s)).any(it.contains('telemetry id 0x7e0')
		&& it.contains('isotp rx (rx) id of "sysnode"')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-002: an ISO-TP FUNCTIONAL id is reserved against transmitters too (a frame there
// is read as a UDS request), while two servers listening on it is not a collision.
fn test_isotp_functional_id_reserved_but_shared() {
	mut s := clean_system()
	for i in 0 .. 2 {
		s.nodes[i].view.isotp_conns = [
			IsotpConn{
				iface:         'can0'
				rx_id:         u32(0x700 + 2 * i)
				tx_id:         u32(0x701 + 2 * i)
				functional_id: 0x7df
			},
		]
	}
	assert !issue_msgs(validate_system(s)).any(it.contains('0x7df')), issue_msgs(validate_system(s)).str()
	s.nodes[1].view.has_telemetry = true
	s.nodes[1].view.telem_bus = 'can0'
	s.nodes[1].view.telem_id = 0x7df
	assert issue_msgs(validate_system(s)).any(it.contains('telemetry id 0x7df')
		&& it.contains('isotp functional (rx) id')), issue_msgs(validate_system(s)).str()
}

// REQ-TOPO-002: two nodes explicitly allocated trace = 0 share a trace id (0 is a
// valid, declared trace node id — tracked by presence, not != 0).
fn test_trace_id_zero_collides() {
	mut s := clean_system()
	s.nodes[0].trace = 0
	s.nodes[0].has_trace = true
	s.nodes[1].trace = 0
	s.nodes[1].has_trace = true
	assert issue_msgs(validate_system(s)).any(it.contains('trace node id 0') && it.contains('shared')), issue_msgs(validate_system(s)).str()
}

// --- codex #141 round-23 fixes ---

// REQ-TOPO-002: a produced application frame at a module RECEIVE id (here a trace
// node's cmd id 0x7e2) is routed into that module — reject it.
fn test_app_frame_on_module_rx_id_is_error() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_apprx_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	// SpeedFrame at 0x7e2 (== the default trace cmd rx id)
	os.write_file(os.join_path(dir, 'compute.dbc'), 'VERSION ""

BU_: a b

BO_ 2018 SpeedFrame: 8 b
 SG_ Speed : 0|32@1+ (1,0) [0|4294967295] "" a
') or {
		panic(err)
	}
	mut s := System{
		dir:   dir
		buses: [
			Bus{
				name:      'compute'
				interface: 'can0'
				dbc:       'compute.dbc'
			},
		]
		nodes: [
			Node{
				name:  'tracer'
				buses: ['compute']
				view:  NodeView{
					is_threadx:      true
					comm_thread_on:  true
					has_telemetry:   true
					telem_bus:       'can0'
					telem_id:        0x7a0
					trace_on:        true
					trace_record_id: 0x7a1
					trace_rsp_id:    0x7a2
					trace_cmd_id:    0x7e2 // reserved rx
					consumes:        {
						'can0': ['Speed']
					}
					local_buses:     ['can0']
				}
			},
			Node{
				name:  'b'
				buses: ['compute']
				view:  NodeView{
					produces:    {
						'can0': ['Speed'] // SpeedFrame is at 0x7e2
					}
					local_buses: ['can0']
				}
			},
		]
	}
	assert issue_msgs(check_telemetry_frames(s)).any(it.contains('application frame "SpeedFrame"')
		&& it.contains('trace cmd (rx) id of "tracer"')), issue_msgs(check_telemetry_frames(s)).str()
}

// REQ-TOPO-002: a host node with ZERO partitions gets no trace (loom2v trace_host
// needs exactly one), so its trace ids are not reserved.
fn test_zero_partition_host_no_trace() {
	mut s := clean_system()
	for i in 0 .. 2 {
		s.nodes[i].view.is_threadx = false
		s.nodes[i].view.has_telemetry = false
		s.nodes[i].view.trace_on = true
		s.nodes[i].view.trace_bus = 'can0'
		s.nodes[i].view.trace_record_id = 0x7e5
		s.nodes[i].view.partition_count = 0 // zero partitions -> no host trace
		s.nodes[i].view.produces = map[string][]string{}
		s.nodes[i].view.consumes = map[string][]string{}
	}
	assert !issue_msgs(validate_system(s)).any(it.contains('trace record id 0x7e5')), issue_msgs(validate_system(s)).str()
}

// --- codex #141 round-24 fixes ---

// REQ-TOPO-002: host trace eligibility counts FB-BEARING partitions (loom2v's
// m.part.by_part), so a second partition with no FB does not disqualify trace.
fn test_partition_count_is_fb_bearing() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_fbpart_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	// two partitions; only "app" hosts an FB -> FB-partition count = 1
	os.write_file(os.join_path(dir, 'n.toml'), '
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "ctrl"
[[partition]]
name = "idle"
core = 0
  [[partition.thread]]
  name = "spin" # trailing comment (vlang/v#27684)
[[fb]]
name   = "Dashboard"
thread = "ctrl" # trailing comment (vlang/v#27684)
') or {
		panic(err)
	}
	view := load_node(os.join_path(dir, 'n.toml')) or { panic(err) }
	assert view.partition_count == 1, 'only the FB-bearing partition counts, got ${view.partition_count}'
}

// REQ-TOPO-002: an empty `route = []` is NOT a trace blocker (loom2v uses
// m.routes.len > 0).
fn test_empty_route_not_a_trace_blocker() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_emptyroute_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'n.toml'), '
route = []
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "ctrl" # trailing comment (vlang/v#27684)
') or {
		panic(err)
	}
	view := load_node(os.join_path(dir, 'n.toml')) or { panic(err) }
	assert !view.has_route, 'an empty route array is not a route'
}

// ===== DISSOLUTION model tests (merged from #142) =====

// a clean dissolved system: two cross-node signals declared at system scope,
// nodes carry only FB read/write intent. `a` produces Speed + reads Rpm; `b`
// produces Rpm + reads Speed.
fn clean_dissolved() System {
	// a bus carrying cross-node signals needs a DBC; write one that matches the
	// signals (SpeedFrame from a, RpmFrame from b) to a stable temp path.
	dir := os.join_path(os.temp_dir(), 'sysmodel_clean_dissolved')
	os.mkdir_all(dir) or {}
	os.write_file(os.join_path(dir, 'compute.dbc'), good_dbc) or {}
	return System{
		dir:     dir
		buses:   [
			Bus{
				name:           'compute'
				interface:      'can0'
				dbc:            'compute.dbc'
				has_nm_cluster: true
				nm_peers_lo:    0x500
				nm_peers_hi:    0x53f
			},
		]
		signals: [
			SysSignal{
				name:     'Speed'
				producer: 'a'
				bus:      'compute'
				frame:    'SpeedFrame'
				fields:   {
					'kph': 'u16'
				}
			},
			SysSignal{
				name:     'Rpm'
				producer: 'b'
				bus:      'compute'
				frame:    'RpmFrame'
				fields:   {
					'rpm': 'u16'
				}
			},
		]
		nodes:   [
			Node{
				name:         'a'
				buses:        ['compute']
				nm:           0x11
				has_nm_alloc: true
				trace:        1
				view:         NodeView{
					fb_writes:     ['Speed']
					fb_reads:      ['Rpm']
					is_threadx:    true
					has_telemetry: true
					telem_bus:     'can0'
					telem_id:      0x7e0 // CpuLoad is always sent; a real id avoids the effective-0 clash
				}
			},
			Node{
				name:         'b'
				buses:        ['compute']
				nm:           0x13
				has_nm_alloc: true
				trace:        2
				view:         NodeView{
					fb_writes:     ['Rpm']
					fb_reads:      ['Speed']
					is_threadx:    true
					has_telemetry: true
					telem_bus:     'can0'
					telem_id:      0x7e2
				}
			},
		]
	}
}

// dissolved_with_dbc writes a compute.dbc whose two frames match clean_dissolved
// (SpeedFrame from a, RpmFrame from b) and points the system at it.
fn dissolved_with_dbc(dir string, dbc string) System {
	os.mkdir_all(dir) or { panic(err) }
	os.write_file(os.join_path(dir, 'compute.dbc'), dbc) or { panic(err) }
	mut s := clean_dissolved()
	s.dir = dir
	s.buses[0].dbc = 'compute.dbc'
	return s
}

const good_dbc = 'VERSION ""

BU_: a b

BO_ 288 SpeedFrame: 8 a
 SG_ Speed : 0|16@1+ (1,0) [0|65535] "" b

BO_ 289 RpmFrame: 8 b
 SG_ Rpm : 0|16@1+ (1,0) [0|65535] "" a
'

// REQ-TOPO-003: a DBC signal name that appears in more than one frame is
// ambiguous — loom2v resolves by name to the first match.
fn test_dbc_ambiguous_signal_name() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_dbc_amb_${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	// "Speed" appears in BOTH SpeedFrame and OtherFrame
	amb := 'VERSION ""\nBU_: a b\nBO_ 288 SpeedFrame: 8 a\n SG_ Speed : 0|16@1+ (1,0) [0|65535] "" b\nBO_ 290 OtherFrame: 8 a\n SG_ Speed : 0|16@1+ (1,0) [0|65535] "" b\nBO_ 289 RpmFrame: 8 b\n SG_ Rpm : 0|16@1+ (1,0) [0|65535] "" a\n'
	s := dissolved_with_dbc(dir, amb)
	assert issue_msgs(check_dbc_conformance(s)).any(it.contains('appears in 2 frames'))
}

fn test_dbc_conformance_clean() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_dbc_ok_${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	s := dissolved_with_dbc(dir, good_dbc)
	issues := check_dbc_conformance(s)
	assert issue_msgs(issues).len == 0, 'clean DBC flagged: ${issue_msgs(issues)}'
}

// REQ-TOPO-003: a signal whose fields overflow the DBC frame's payload.
fn test_dbc_fields_overflow() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_dbc_ovf_${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := dissolved_with_dbc(dir, good_dbc)
	// widen Speed to 9x u64 = 576 bits, past the 8-byte (64-bit) frame
	s.signals[0].fields = {
		'a': 'u64'
		'b': 'u64'
		'c': 'u64'
		'd': 'u64'
		'e': 'u64'
		'f': 'u64'
		'g': 'u64'
		'h': 'u64'
		'i': 'u64'
	}
	assert issue_msgs(check_dbc_conformance(s)).any(it.contains('need') && it.contains('only 8 bytes'))
}

// REQ-TOPO-003: an application DBC frame id inside the NM peer range would be
// consumed as an NM frame (loom2v arms the whole range as the NM receiver).
fn test_dbc_frame_id_in_nm_range() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_dbc_nm_${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	// SpeedFrame id 0x510 falls in the cluster's peers range [0x500,0x53f]
	bad := 'VERSION ""\nBU_: a b\nBO_ 1296 SpeedFrame: 8 a\n SG_ Speed : 0|16@1+ (1,0) [0|65535] "" b\nBO_ 289 RpmFrame: 8 b\n SG_ Rpm : 0|16@1+ (1,0) [0|65535] "" a\n'
	s := dissolved_with_dbc(dir, bad) // clean_dissolved's bus has peers [0x500,0x53f]
	assert issue_msgs(check_dbc_conformance(s)).any(it.contains('falls in the NM peer range'))
}

// REQ-TOPO-003: a signal whose frame is not defined in the bus DBC.
fn test_dbc_frame_missing() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_dbc_miss_${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	// DBC has only SpeedFrame; RpmFrame is absent
	s := dissolved_with_dbc(dir,
		'VERSION ""\nBU_: a b\nBO_ 288 SpeedFrame: 8 a\n SG_ Speed : 0|16@1+ (1,0) [0|65535] "" b\n')
	assert issue_msgs(check_dbc_conformance(s)).any(it.contains('frame "RpmFrame" is not defined'))
}

// REQ-TOPO-003: a multiplexed DBC SG_ has no codec support in this model.
fn test_dbc_multiplexed_signal_rejected() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_dbc_mux_${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	// Speed is multiplexed (m0) in SpeedFrame
	mux := 'VERSION ""\nBU_: a b\nBO_ 288 SpeedFrame: 8 a\n SG_ Mode M : 16|8@1+ (1,0) [0|255] "" b\n SG_ Speed m0 : 0|16@1+ (1,0) [0|65535] "" b\nBO_ 289 RpmFrame: 8 b\n SG_ Rpm : 0|16@1+ (1,0) [0|65535] "" a\n'
	s := dissolved_with_dbc(dir, mux)
	assert issue_msgs(check_dbc_conformance(s)).any(it.contains('is multiplexed'))
}

// REQ-TOPO-003: the DBC transmitter disagreeing with the declared producer.
fn test_dbc_sender_mismatch() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_dbc_snd_${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	// SpeedFrame sender is 'b' in the DBC but producer is 'a' in system.toml
	bad := 'VERSION ""\nBU_: a b\nBO_ 288 SpeedFrame: 8 b\n SG_ Speed : 0|16@1+ (1,0) [0|65535] "" a\nBO_ 289 RpmFrame: 8 b\n SG_ Rpm : 0|16@1+ (1,0) [0|65535] "" a\n'
	s := dissolved_with_dbc(dir, bad)
	assert issue_msgs(check_dbc_conformance(s)).any(it.contains('transmitted by "b"')
		&& it.contains('producer "a"'))
}

// REQ-TOPO-003: a BO_ sender that is not in the DBC's own BU_ roster — a dangling
// node reference (an invalid DBC). This is the "renamed the node ONLY in BU_"
// slip: the sender still equals the producer, so the mismatch check above passes,
// but the BU_ list no longer declares it.
fn test_dbc_sender_not_in_bu() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_dbc_bu_${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	// SpeedFrame sender 'a' still matches producer 'a', but BU_ lists only 'b'.
	bad := 'VERSION ""\nBU_: b\nBO_ 288 SpeedFrame: 8 a\n SG_ Speed : 0|16@1+ (1,0) [0|65535] "" b\nBO_ 289 RpmFrame: 8 b\n SG_ Rpm : 0|16@1+ (1,0) [0|65535] "" b\n'
	s := dissolved_with_dbc(dir, bad)
	assert issue_msgs(check_dbc_conformance(s)).any(it.contains('transmitted by "a"')
		&& it.contains('BU_ list'))
}

// REQ-TOPO-003: an SG_ receiver node not in BU_ — the RX-side twin of the sender
// case. candb keeps the SG_ receiver list, so a dangling receiver is caught even
// though blobly derives consumers from FB reads (the DBC RX list is otherwise
// informational).
fn test_dbc_receiver_not_in_bu() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_dbc_rx_${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	// Speed's receiver 'z' is in no BU_ entry (BU_ lists a b); senders are valid.
	bad := 'VERSION ""\nBU_: a b\nBO_ 288 SpeedFrame: 8 a\n SG_ Speed : 0|16@1+ (1,0) [0|65535] "" z\nBO_ 289 RpmFrame: 8 b\n SG_ Rpm : 0|16@1+ (1,0) [0|65535] "" a\n'
	s := dissolved_with_dbc(dir, bad)
	assert issue_msgs(check_dbc_conformance(s)).any(it.contains('received by "z"')
		&& it.contains('BU_ list'))
}

// REQ-TOPO-003: a signal whose name is not an SG_ in its DBC frame.
fn test_dbc_signal_not_in_frame() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_dbc_sg_${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	// SpeedFrame carries SG_ "Velocity", not "Speed"
	bad := 'VERSION ""\nBU_: a b\nBO_ 288 SpeedFrame: 8 a\n SG_ Velocity : 0|16@1+ (1,0) [0|65535] "" b\nBO_ 289 RpmFrame: 8 b\n SG_ Rpm : 0|16@1+ (1,0) [0|65535] "" a\n'
	s := dissolved_with_dbc(dir, bad)
	assert issue_msgs(check_dbc_conformance(s)).any(it.contains('has no SG_ named "Speed"'))
}

// REQ-TOPO-003: a signal whose field width disagrees with the DBC SG_ width.
fn test_dbc_signal_width_mismatch() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_dbc_w_${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	// Speed's field is u16 (16 bits) but the DBC SG_ is 8 bits
	bad := 'VERSION ""\nBU_: a b\nBO_ 288 SpeedFrame: 8 a\n SG_ Speed : 0|8@1+ (1,0) [0|255] "" b\nBO_ 289 RpmFrame: 8 b\n SG_ Rpm : 0|16@1+ (1,0) [0|65535] "" a\n'
	s := dissolved_with_dbc(dir, bad)
	assert issue_msgs(check_dbc_conformance(s)).any(it.contains('16 bits') && it.contains('8 bits'))
}

// REQ-TOPO-003: a u16 field on a SIGNED DBC SG_ (or vice versa).
fn test_dbc_signedness_mismatch() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_dbc_sgn_${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	// SpeedFrame's SG_ is SIGNED (@1-) but the field is u16
	bad := 'VERSION ""\nBU_: a b\nBO_ 288 SpeedFrame: 8 a\n SG_ Speed : 0|16@1- (1,0) [0|65535] "" b\nBO_ 289 RpmFrame: 8 b\n SG_ Rpm : 0|16@1+ (1,0) [0|65535] "" a\n'
	s := dissolved_with_dbc(dir, bad)
	assert issue_msgs(check_dbc_conformance(s)).any(it.contains('field is unsigned but DBC SG_')
		&& it.contains('signed'))
}

// REQ-TOPO-004: a node whose derived alive id (peers base + nm) falls outside
// the cluster range would be ignored by NM.
fn test_dissolved_alive_out_of_range() {
	mut s := clean_dissolved()
	s.nodes[0].nm = 0x40 // 0x500 + 0x40 = 0x540, outside [0x500,0x53f]
	assert issue_msgs(validate_system_gen(s)).any(it.contains('outside the cluster range'))
}

// REQ-TOPO-003: a bus carrying cross-node signals must declare a DBC.
fn test_dissolved_bus_without_dbc() {
	mut s := clean_dissolved()
	s.buses[0].dbc = '' // no DBC, but it carries Speed/Rpm
	assert issue_msgs(check_dbc_conformance(s)).any(it.contains('carries cross-node signals but declares no `dbc`'))
}

fn test_dissolved_clean() {
	issues := validate_system_gen(clean_dissolved())
	assert issue_msgs(issues).len == 0, 'clean dissolved system flagged: ${issue_msgs(issues)}'
}

// REQ-TOPO-001: a consumer that reads a signal but isn't on its bus.
fn test_dissolved_consumer_off_bus() {
	mut s := clean_dissolved()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	s.nodes[1].buses = ['edge'] // b reads Speed (on compute) but sits on edge
	assert issue_msgs(validate_system_gen(s)).any(it.contains('consumer "b"')
		&& it.contains('not on its bus'))
}

// REQ-TOPO-001: a cross-node RX signal read from two partitions (SPSC violation).
fn test_dissolved_cross_partition_reader() {
	mut s := clean_dissolved()
	// domain (b) reads Speed from two partitions
	s.nodes[1].view.read_partitions = {
		'Speed': ['ctlA', 'ctlB']
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('read from 2 partitions'))
}

// REQ-TOPO-001: one reader on the owner image plus one on a satellite image is allowed.
fn test_dissolved_owner_and_satellite_readers() {
	mut s := clean_dissolved()
	s.nodes[1].view.read_partitions = {
		'Speed': ['ctl', 'sat']
	}
	s.nodes[1].view.image_partitions = {
		'sat': true
	}
	assert !issue_msgs(validate_system_gen(s)).any(it.contains('single reader partition'))
}

// REQ-TOPO-001: two readers on the owner image stay refused beside a satellite reader.
fn test_dissolved_two_owner_readers_beside_satellite() {
	mut s := clean_dissolved()
	s.nodes[1].view.read_partitions = {
		'Speed': ['ctlA', 'sat', 'ctlB']
	}
	s.nodes[1].view.image_partitions = {
		'sat': true
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('read from 3 partitions')
		&& it.contains('single reader partition'))
}

// the image of a partition is read from the node file: `image =` or `external = true`.
fn test_parse_node_view_image_partitions() {
	doc := toml.parse_text('[[partition]]\nname = "own"\nthread = [{ name = "t0" }]\n\n[[partition]]\nname = "sat"\nimage = "../m4"\nthread = [{ name = "t1" }]\n\n[[partition]]\nname = "ext"\nexternal = true\nthread = [{ name = "t2" }]\n') or {
		panic(err)
	}
	v := parse_node_view(doc)
	assert v.image_partitions == {
		'sat': true
		'ext': true
	}
}

// REQ-TOPO-003: a bus DBC with two BO_ sharing one CAN id is ambiguous — the
// generator would emit both transmitters under one wire id.
fn test_dissolved_dbc_duplicate_frame_id_is_error() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_dupid_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	// SpeedFrame and Shadow both at id 288
	dup := 'VERSION ""

BU_: a b

BO_ 288 SpeedFrame: 8 a
 SG_ Speed : 0|16@1+ (1,0) [0|65535] "" b

BO_ 288 Shadow: 8 b
 SG_ Ghost : 0|16@1+ (1,0) [0|65535] "" a

BO_ 289 RpmFrame: 8 b
 SG_ Rpm : 0|16@1+ (1,0) [0|65535] "" a
'
	s := dissolved_with_dbc(dir, dup)
	assert issue_msgs(check_dbc_conformance(s)).any(it.contains('share CAN id 0x120')), issue_msgs(check_dbc_conformance(s)).str()
}

// REQ-TOPO-001: a cross-node signal declared twice.
fn test_dissolved_duplicate_signal_name() {
	mut s := clean_dissolved()
	s.signals << SysSignal{
		name:     'Speed'
		producer: 'a'
		bus:      'compute'
		frame:    'SpeedFrame'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('declared more than once'))
}

// REQ-TOPO-001: two signals sharing a frame disagree on cycle_ms.
fn test_dissolved_frame_cycle_conflict() {
	mut s := clean_dissolved()
	// make Rpm ride the same frame as Speed, same producer, but a different cycle
	s.signals[0].producer = 'a'
	s.signals[0].cycle_ms = 100
	s.signals[1].producer = 'a'
	s.signals[1].frame = 'SpeedFrame'
	s.signals[1].cycle_ms = 50
	s.nodes[0].view.fb_writes = ['Speed', 'Rpm'] // a produces both
	s.nodes[1].view.fb_writes = []
	assert issue_msgs(validate_system_gen(s)).any(it.contains('disagree on cycle'))
}

// REQ-TOPO-001: a shared frame where one signal omits cycle_ms (defaults to 100)
// and another sets 50 — the effective cadences conflict.
fn test_dissolved_frame_effective_cycle_conflict() {
	mut s := clean_dissolved()
	s.signals[0].producer = 'a'
	s.signals[0].cycle_ms = 0 // -> effective 100
	s.signals[1].producer = 'a'
	s.signals[1].frame = 'SpeedFrame'
	s.signals[1].cycle_ms = 50
	s.nodes[0].view.fb_writes = ['Speed', 'Rpm']
	s.nodes[1].view.fb_writes = []
	assert issue_msgs(validate_system_gen(s)).any(it.contains('disagree on cycle')
		&& it.contains('effective'))
}

// REQ-TOPO-001: a receive deadline is whole milliseconds in range and longer than the cycle, or
// it fires between healthy frames; 300 on a 100 ms frame is accepted.
fn test_dissolved_receive_deadline_is_checked() {
	cases := [
		RxDeadlineCase{0, '0', true, 'rx_timeout_ms 0 is not a deadline in ms'},
		RxDeadlineCase{3000000, '3000000', true, 'is not a deadline in ms'},
		RxDeadlineCase{300, '300.5', false, 'rx_timeout_ms 300.5 is not a deadline in ms'},
		RxDeadlineCase{100, '100', true, 'is not longer than its cycle (100 ms)'},
		RxDeadlineCase{300, '300', true, ''},
	]
	for c in cases {
		mut s := clean_dissolved()
		s.signals[0].has_rx_timeout = true
		s.signals[0].rx_timeout_raw = c.raw
		s.signals[0].rx_timeout_int = c.is_int
		s.signals[0].rx_timeout_text = c.text
		s.signals[0].rx_timeout_ms = int(c.raw)
		msgs := issue_msgs(validate_system_gen(s)).filter(it.contains('rx_timeout_ms'))
		if c.want == '' {
			assert msgs.len == 0, '${c}: ${msgs}'
		} else {
			assert msgs.any(it.contains(c.want)), '${c}: ${msgs}'
		}
	}
	// a routed signal, or one whose frame a route carries, is refused
	for r in [Route{
		gateway: 'a'
		signal:  'Speed'
		from:    'compute'
		to:      'edge'
	}, Route{
		gateway: 'a'
		frame:   'SpeedFrame'
		from:    'compute'
		to:      'edge'
	}] {
		mut s := clean_dissolved()
		s.signals[0].has_rx_timeout = true
		s.signals[0].rx_timeout_raw = 300
		s.signals[0].rx_timeout_ms = 300
		s.routes << r
		assert issue_msgs(validate_system_gen(s)).any(it.contains('rx_timeout_ms on a routed signal is not lowered')), '${r}'
	}
	// a threadx reader judges a deadline on its telemetry bus only
	mut s := clean_dissolved()
	s.signals[0].has_rx_timeout = true
	s.signals[0].rx_timeout_raw = 300
	s.signals[0].rx_timeout_ms = 300
	reader := s.nodes.filter('Speed' in it.view.fb_reads && it.name != s.signals[0].producer)[0].name
	for mut n in s.nodes {
		if n.name == reader {
			n.view.is_threadx = true
			n.view.telem_bus = 'can7'
		}
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('node "${reader}" receives it on can0, but a threadx node runs its receive deadline on [telemetry].bus "can7" only')), issue_msgs(validate_system_gen(s)).str()
}

struct RxDeadlineCase {
	raw    i64
	text   string
	is_int bool
	want   string
}

// REQ-TOPO-001: signals sharing a frame share its receive deadline, its absence included.
fn test_dissolved_frame_deadline_conflict() {
	mut s := clean_dissolved()
	s.signals[0].producer = 'a'
	s.signals[1].producer = 'a'
	s.signals[1].frame = 'SpeedFrame'
	s.signals[1].has_rx_timeout = true
	s.signals[1].rx_timeout_raw = 300
	s.signals[1].rx_timeout_ms = 300
	s.nodes[0].view.fb_writes = ['Speed', 'Rpm']
	s.nodes[1].view.fb_writes = []
	assert issue_msgs(validate_system_gen(s)).any(it.contains('disagree on rx_timeout_ms (0 vs 300')), issue_msgs(validate_system_gen(s)).str()
	s.signals[0].has_rx_timeout = true
	s.signals[0].rx_timeout_raw = 300
	s.signals[0].rx_timeout_ms = 300
	assert !issue_msgs(validate_system_gen(s)).any(it.contains('rx_timeout_ms')), issue_msgs(validate_system_gen(s)).str()
}

// REQ-TOPO-001: two signals in one DBC frame from different producers contend.
fn test_dissolved_frame_owner_collision() {
	mut s := clean_dissolved()
	s.signals[1].frame = 'SpeedFrame' // Rpm(prod b) shares SpeedFrame with Speed(prod a)
	assert issue_msgs(validate_system_gen(s)).any(it.contains('one frame owner per bus'))
}

// REQ-TOPO-004: a host (non-threadx) node on an NM cluster gets a dead [nm].
fn test_dissolved_host_node_nm_dead() {
	mut s := clean_dissolved()
	s.nodes[0].view.is_threadx = false // a host node
	assert issue_msgs(validate_system_gen(s)).any(it.contains('not a threadx target')
		&& it.contains('no runtime'))
}

// REQ-TOPO-006: a multi-bus node that gateways NO route is rejected (its extra
// buses would be silently unwired). A multi-bus node is only legal as a gateway.
fn test_dissolved_multibus_nongateway_rejected() {
	mut s := clean_dissolved()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	s.nodes[0].buses = ['compute', 'edge']
	assert issue_msgs(validate_system_gen(s)).any(it.contains('gateways no route'))
}

// REQ-TOPO-006: a multi-bus node IS accepted when it is a declared route gateway
// (P2a). Here sysnode gateways the signal `kph`... — a signal route compute->edge.
fn test_dissolved_multibus_gateway_accepted() {
	mut s := clean_dissolved()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	s.nodes[0].buses = ['compute', 'edge'] // sysnode is the gateway
	// a consumer on edge so the route is well-formed end to end
	s.nodes << Node{
		name:         'zone'
		buses:        ['edge']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
		view:         NodeView{
			fb_reads: [s.signals[0].name]
		}
	}
	s.routes << Route{
		gateway: s.nodes[0].name
		signal:  s.signals[0].name
		from:    'compute'
		to:      'edge'
	}
	e := issue_msgs(validate_system_gen(s))
	assert !e.any(it.contains('gateways no route')), 'a route gateway is allowed multi-bus: ${e}'
	assert !e.any(it.contains('exactly one bus')), e.str()
}

// REQ-TOPO-012: the routed cell has a single writer. A node on the destination bus
// whose FB also writes the routed signal is a second writer — rejected.
fn test_route_dest_double_writer_rejected() {
	mut s := clean_dissolved()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	s.nodes[0].buses = ['compute', 'edge'] // 'a' gateways Speed
	s.nodes << Node{
		name:         'zone'
		buses:        ['edge']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
		view:         NodeView{
			fb_writes: ['Speed'] // a SECOND writer of the routed signal on edge
		}
	}
	s.routes << Route{
		gateway: 'a'
		signal:  'Speed'
		from:    'compute'
		to:      'edge'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('single writer')
		|| it.contains('single-writer') || it.contains('one writer'))
}

// REQ-TOPO-006 (codex #164): a gateway that ALSO reads/writes a system signal via
// an FB is rejected — its own signal wiring is not emitted in P2a (it may only
// route), so the FB would reference undeclared ports.
fn test_gateway_with_system_fb_rejected() {
	mut s := clean_dissolved()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	// make a gateway node that also reads the system signal 'Speed'
	s.nodes << Node{
		name:         'gw'
		buses:        ['compute', 'edge']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
		view:         NodeView{
			fb_reads: ['Speed']
		}
	}
	s.routes << Route{
		gateway: 'gw'
		signal:  'Speed'
		from:    'compute'
		to:      'edge'
	}
	// it has no comm thread on compute ([telemetry]), so not even its primary bus is its own
	assert issue_msgs(validate_system_gen(s)).any(it.contains('gateway "gw" reads/writes system signal "Speed"'))
}

// A gateway with its comm thread on its primary bus may send and receive its own signals on a bus
// it routes on, where the comm thread opens a channel; on a bus it routes nothing on it may not.
fn test_gateway_own_signal_on_its_route_bus() {
	mut s := clean_dissolved()
	for bn in ['edge', 'body'] {
		s.buses << Bus{
			name:      bn
			interface: if bn == 'edge' { 'can1' } else { 'can2' }
		}
	}
	s.nodes << Node{
		name:         'gw'
		buses:        ['compute', 'edge', 'body']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
		view:         NodeView{
			has_telemetry: true
			telem_bus:     'can0'
			fb_writes:     ['ModeE']
			fb_reads:      ['Speed', 'Door']
		}
	}
	s.signals << SysSignal{
		name:     'ModeE'
		producer: 'gw'
		bus:      'edge'
		fields:   {
			'mode': 'u32'
		}
	}
	s.signals << SysSignal{
		name:     'Door'
		producer: 'zone'
		bus:      'body'
		fields:   {
			'open': 'u32'
		}
	}
	s.routes << Route{
		gateway: 'gw'
		signal:  'Rpm'
		from:    'compute'
		to:      'edge'
	}
	e := issue_msgs(validate_system_gen(s)).filter(it.contains('gateway "gw" reads/writes'))
	assert !e.any(it.contains('"ModeE"')), e.str()
	assert !e.any(it.contains('"Speed"')), e.str()
	assert e.any(it.contains('"Door" on bus "body"') && it.contains('the buses it routes on')), e.str()
	// without its comm thread on the primary bus, none of them
	s.nodes[s.nodes.len - 1].view.has_telemetry = false
	e2 := issue_msgs(validate_system_gen(s)).filter(it.contains('gateway "gw" reads/writes'))
	assert e2.any(it.contains('"ModeE"') && it.contains('[telemetry] enabled')), e2.str()
}

// A DoIP route opens the gateway's channel on the one bus it reaches the routed node on, its
// diagnostic server's bus, and on no other bus that node is on.
fn test_a_doip_route_bus_is_the_routed_nodes_diagnostic_bus() {
	mut s := clean_dissolved()
	for i, bn in ['edge', 'body'] {
		s.buses << Bus{
			name:      bn
			kind:      'can'
			interface: 'can${i + 1}'
		}
	}
	gw := Node{
		name:        'gw'
		buses:       ['compute', 'edge', 'body']
		doip_routes: ['z']
	}
	s.nodes << gw
	s.nodes << Node{
		name:  'z'
		buses: ['edge', 'body']
		view:  NodeView{
			isotp_conns: [IsotpConn{
				iface: 'can1'
			}]
		}
	}
	assert gateway_route_bus(s, gw, 'edge')
	assert !gateway_route_bus(s, gw, 'body')
}

// REQ-TOPO-003 (P2a.2b): a route now TRANSCODES the physical value through the
// destination producer, so a differing destination SG_ WIDTH is accepted (the raw-
// copy width-equality requirement is gone; range containment is checked loom2v-side).
fn test_route_dest_width_transcode_accepted() {
	mut s := clean_dissolved()
	// Speed is 16-bit at source (good_dbc); make the destination SG_ 32-bit.
	os.write_file(os.join_path(s.dir, 'edge.dbc'), 'VERSION ""\nBU_: gw zone\nBO_ 512 Speed_E: 8 gw\n SG_ Speed : 0|32@1+ (1,0) [0|0] "" zone\n') or {
		panic(err)
	}
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
		dbc:       'edge.dbc'
	}
	s.nodes << Node{
		name:         'gw'
		buses:        ['compute', 'edge'] // dedicated gateway (does not produce/consume)
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
	}
	s.nodes << Node{
		name:         'zone'
		buses:        ['edge']
		nm:           0x16
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        5
		view:         NodeView{
			fb_reads: ['Speed']
		}
	}
	s.routes << Route{
		gateway: 'gw'
		signal:  'Speed'
		from:    'compute'
		to:      'edge'
	}
	assert !issue_msgs(validate_system_gen(s)).any(it.contains('bits but destination DBC')), issue_msgs(validate_system_gen(s)).str()
}

// REQ-TOPO-003 (codex #164 r7): a destination frame with an unrouted sibling SG_
// is rejected — the gateway composes the WHOLE frame, but a P2a gateway can't
// produce its own signals, so the sibling would be sent uninitialised.
fn test_route_dest_frame_partial_rejected() {
	mut s := clean_dissolved()
	os.write_file(os.join_path(s.dir, 'edge.dbc'), 'VERSION ""\nBU_: gw zone\nBO_ 512 Speed_E: 8 gw\n SG_ Speed : 0|16@1+ (1,0) [0|0] "" zone\n SG_ Extra : 16|16@1+ (1,0) [0|0] "" zone\n') or {
		panic(err)
	}
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
		dbc:       'edge.dbc'
	}
	s.nodes << Node{
		name:         'gw'
		buses:        ['compute', 'edge']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
	}
	s.routes << Route{
		gateway: 'gw'
		signal:  'Speed'
		from:    'compute'
		to:      'edge'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('partially populated')), issue_msgs(validate_system_gen(s)).str()
}

// REQ-TOPO-003 (P2a.2b): a destination SG_ with a non-trivial factor/offset is now
// ACCEPTED — the route transcodes the physical value (the raw-copy trivial-scale
// requirement is gone). NOTE renamed intent below.
// (was: non-trivial factor/offset rejected)
// is rejected — the codec routes raw values, so scaling would change the quantity.
fn test_route_dest_factor_transcode_accepted() {
	mut s := clean_dissolved()
	os.write_file(os.join_path(s.dir, 'edge.dbc'), 'VERSION ""\nBU_: gw zone\nBO_ 512 Speed_E: 8 gw\n SG_ Speed : 0|16@1+ (0.1,0) [0|0] "" zone\n') or {
		panic(err)
	}
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
		dbc:       'edge.dbc'
	}
	s.nodes << Node{
		name:         'gw'
		buses:        ['compute', 'edge']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
	}
	s.routes << Route{
		gateway: 'gw'
		signal:  'Speed'
		from:    'compute'
		to:      'edge'
	}
	assert !issue_msgs(validate_system_gen(s)).any(it.contains('factor/offset')), issue_msgs(validate_system_gen(s)).str()
}

// REQ-TOPO-004 (codex #164 r7): a gateway with an NM cluster on its primary bus but
// [telemetry] on a secondary bus is rejected — NM runs on the telemetry bus, so
// its alive frames would otherwise go to the wrong network.
fn test_gateway_nm_telemetry_bus_mismatch_rejected() {
	mut s := clean_dissolved()
	s.buses[0].has_nm_cluster = true
	s.buses[0].nm_peers_lo = 0x500
	s.buses[0].nm_peers_hi = 0x53f
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	s.nodes << Node{
		name:         'gw'
		buses:        ['compute', 'edge']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
		view:         NodeView{
			is_threadx:    true
			has_telemetry: true
			telem_bus:     'can1' // telemetry on the SECONDARY bus, NM cluster on primary
		}
	}
	s.routes << Route{
		gateway: 'gw'
		signal:  'Speed'
		from:    'compute'
		to:      'edge'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('NM runs on the telemetry bus'))
}

// REQ-TOPO-003 (codex #164 r6): a big-endian (Motorola) destination SG_ is
// rejected — the dissolution codec re-encodes little-endian signals only.
fn test_route_dest_big_endian_rejected() {
	mut s := clean_dissolved()
	os.write_file(os.join_path(s.dir, 'edge.dbc'), 'VERSION ""\nBU_: gw zone\nBO_ 512 Speed_E: 8 gw\n SG_ Speed : 7|16@0+ (1,0) [0|0] "" zone\n') or {
		panic(err)
	}
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
		dbc:       'edge.dbc'
	}
	s.nodes << Node{
		name:         'gw'
		buses:        ['compute', 'edge']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
	}
	s.routes << Route{
		gateway: 'gw'
		signal:  'Speed'
		from:    'compute'
		to:      'edge'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('big-endian')), issue_msgs(validate_system_gen(s)).str()
}

// REQ-TOPO-003 (codex #164 r5): the destination SG_'s OCCUPIED bit range (not just
// its width) must fit the frame — a 16-bit SG_ at bit 56 of an 8-byte frame has a
// width that fits (16 <= 64) but overflows the payload (56+16 = 72 > 64).
fn test_route_dest_sg_position_overflow_rejected() {
	mut s := clean_dissolved()
	os.write_file(os.join_path(s.dir, 'edge.dbc'), 'VERSION ""\nBU_: gw zone\nBO_ 512 Speed_E: 8 gw\n SG_ Speed : 56|16@1+ (1,0) [0|0] "" zone\n') or {
		panic(err)
	}
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
		dbc:       'edge.dbc'
	}
	s.nodes << Node{
		name:         'gw'
		buses:        ['compute', 'edge']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
	}
	s.routes << Route{
		gateway: 'gw'
		signal:  'Speed'
		from:    'compute'
		to:      'edge'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('occupies up to bit 72')), issue_msgs(validate_system_gen(s)).str()
}

// REQ-TOPO-006 (codex #164 r4): a gateway listing a bus twice is rejected — it
// would emit that [bus.*] table twice.
fn test_gateway_duplicate_bus_rejected() {
	mut s := clean_dissolved()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	s.nodes << Node{
		name:         'gw'
		buses:        ['compute', 'edge', 'edge']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
	}
	s.routes << Route{
		gateway: 'gw'
		signal:  'Speed'
		from:    'compute'
		to:      'edge'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('listed more than once'))
}

// REQ-TOPO-003 (codex #164 r4): a signal route to a bus with no `dbc` is rejected
// in syscheck (sysgen would otherwise fail only mid-generation).
fn test_route_dest_bus_no_dbc_rejected() {
	mut s := clean_dissolved()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	} // no dbc
	s.nodes << Node{
		name:         'gw'
		buses:        ['compute', 'edge']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
	}
	s.routes << Route{
		gateway: 'gw'
		signal:  'Speed'
		from:    'compute'
		to:      'edge'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('has no `dbc`'))
}

// REQ-TOPO-003 (codex #164 r4): the routed signal must fit the destination FRAME's
// DLC, not just the SG_ width (a wide SG_ in a short BO_ truncates on the wire).
fn test_route_dest_dlc_overflow_rejected() {
	mut s := clean_dissolved()
	// Speed is 16-bit at source; destination frame is only 1 byte.
	os.write_file(os.join_path(s.dir, 'edge.dbc'), 'VERSION ""\nBU_: gw zone\nBO_ 512 Speed_E: 1 gw\n SG_ Speed : 0|16@1+ (1,0) [0|0] "" zone\n') or {
		panic(err)
	}
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
		dbc:       'edge.dbc'
	}
	s.nodes << Node{
		name:         'gw'
		buses:        ['compute', 'edge']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
	}
	s.routes << Route{
		gateway: 'gw'
		signal:  'Speed'
		from:    'compute'
		to:      'edge'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('only 1 bytes')), issue_msgs(validate_system_gen(s)).str()
}

// REQ-TOPO-006 (codex #164 r3): a signal route whose `signal` is not a declared
// system [[signal]] is rejected — there is no typed field contract to check.
fn test_route_undeclared_signal_rejected() {
	mut s := clean_dissolved()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	s.nodes << Node{
		name:         'gw'
		buses:        ['compute', 'edge']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
	}
	s.routes << Route{
		gateway: 'gw'
		signal:  'Ghost'
		from:    'compute'
		to:      'edge'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('not a declared system'))
}

// REQ-TOPO-006 (codex #164 r3): a signal route from a bus that does not PRODUCE
// the signal is rejected — the gateway would decode the wrong source contract.
fn test_route_source_not_producing_rejected() {
	mut s := clean_dissolved()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	s.nodes << Node{
		name:         'gw'
		buses:        ['compute', 'edge']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
	}
	// Speed is produced on compute; route it FROM edge (where it isn't produced).
	s.routes << Route{
		gateway: 'gw'
		signal:  'Speed'
		from:    'edge'
		to:      'compute'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('not produced on its source bus'))
}

// REQ-TOPO-003 (codex #164 r3): a multiplexed destination SG_ is rejected — the
// dissolution codec has no selector support (same as the source-side check).
fn test_route_dest_multiplexed_rejected() {
	mut s := clean_dissolved()
	os.write_file(os.join_path(s.dir, 'edge.dbc'), 'VERSION ""\nBU_: gw zone\nBO_ 512 Speed_E: 8 gw\n SG_ Sel M : 0|8@1+ (1,0) [0|0] "" zone\n SG_ Speed m0 : 8|16@1+ (1,0) [0|0] "" zone\n') or {
		panic(err)
	}
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
		dbc:       'edge.dbc'
	}
	s.nodes << Node{
		name:         'gw'
		buses:        ['compute', 'edge']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
	}
	s.nodes << Node{
		name:         'zone'
		buses:        ['edge']
		nm:           0x16
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        5
		view:         NodeView{
			fb_reads: ['Speed']
		}
	}
	s.routes << Route{
		gateway: 'gw'
		signal:  'Speed'
		from:    'compute'
		to:      'edge'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('multiplexed')), issue_msgs(validate_system_gen(s)).str()
}

// gw_two_clusters: gateway `a` routing compute -> edge, both buses NM clusters, zone a member of edge
fn gw_two_clusters() System {
	mut s := clean_dissolved()
	s.buses << Bus{
		name:           'edge'
		interface:      'can1'
		has_nm_cluster: true
		nm_peers_lo:    0x600
		nm_peers_hi:    0x63f
	}
	s.nodes[0].buses = ['compute', 'edge']
	s.nodes << Node{
		name:         'zone'
		buses:        ['edge']
		nm:           0x15
		has_nm_alloc: true
		nm_alloc_ok:  true
		trace:        4
		view:         NodeView{
			fb_reads:      ['Speed']
			is_threadx:    true
			has_telemetry: true
			telem_bus:     'can1'
			telem_id:      0x7e4
		}
	}
	s.routes << Route{
		gateway: 'a'
		signal:  'Speed'
		from:    'compute'
		to:      'edge'
	}
	return s
}

fn secondary_nm_issues(s System) []string {
	return validate_system_gen(s).filter(it.req == 'REQ-TOPO-004').map(it.msg)
}

// REQ-TOPO-004: a gateway's SECONDARY bus may declare an NM cluster — sysgen gives it an instance
// of its own ([[nm_bus]]) on the route bus's channel.
fn test_gateway_secondary_nm_cluster_accepted() {
	s := gw_two_clusters()
	assert secondary_nm_issues(s) == []
	// the membership sysgen writes as [[nm_bus]] and syscheck holds the bus's frames to
	assert gateway_nm_memberships(s, s.nodes[0]) == [
		NmMembership{
			bus:   'edge'
			alive: 0x600 + s.nodes[0].nm
			lo:    0x600
			hi:    0x63f
		},
	]
	assert gateway_nm_memberships(s, s.nodes[1]) == [] // a leaf: its one cluster is its [nm]
}

// ... on a bus it routes on, with its primary bus a cluster too, and its alive id in range
fn test_gateway_secondary_nm_cluster_rules() {
	mut no_route := gw_two_clusters()
	no_route.routes.clear()
	no_route.routes << Route{
		gateway: 'a'
		signal:  'Speed'
		from:    'compute'
		to:      'third'
	}
	no_route.buses << Bus{
		name:      'third'
		interface: 'can2'
	}
	no_route.nodes[0].buses = ['compute', 'edge', 'third']
	assert secondary_nm_issues(no_route).any(it.contains('carries none of its routes'))

	mut no_prim := gw_two_clusters()
	no_prim.buses[0].has_nm_cluster = false
	assert secondary_nm_issues(no_prim).any(it.contains('primary bus "compute" has none'))

	mut narrow := gw_two_clusters()
	narrow.buses[1].nm_peers_hi = 0x610 // 0x600 + 0x11 = 0x611 lands past it
	assert secondary_nm_issues(narrow).any(it.contains('outside its cluster range'))
}

// REQ-TOPO-011: routes that form a bus cycle for one signal are rejected (the
// value would recirculate forever).
fn test_route_cycle_rejected() {
	mut s := clean_dissolved()
	s.buses << Bus{
		name:      'edge'
		interface: 'can1'
	}
	s.nodes[0].buses = ['compute', 'edge']
	s.routes << Route{
		gateway: 'a'
		signal:  'Speed'
		from:    'compute'
		to:      'edge'
	}
	s.routes << Route{
		gateway: 'a'
		signal:  'Speed'
		from:    'edge'
		to:      'compute'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('cycle'))
}

// REQ-TOPO-001: a cross-node signal must carry EXACTLY ONE field (loom2v's
// bridge serializes only the first value field per DBC signal).
fn test_dissolved_multifield_signal() {
	mut s := clean_dissolved()
	s.signals[0].fields = {
		'kph': 'u16'
		'mph': 'u16'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('value fields')
		&& it.contains('carries exactly one'))
}

// REQ-TOPO-004/005: a NON-GENERATED node with no NM allocation is simply not an NM node (a
// tester, a declaration-only member) — no [nm] is generated for it and no NM check names it.
fn test_dissolved_node_without_nm_alloc() {
	mut s := clean_dissolved()
	s.nodes[0].has_nm_alloc = false
	s.nodes[0].view.has_nm = false
	s.nodes[0].view.is_threadx = false // a declaration-only node, not a generated member
	s.nodes[0].view.has_telemetry = false
	for e in issue_msgs(validate_system_gen(s)) {
		assert !e.contains('nm'), e
	}
}

// REQ-TOPO-004: a GENERATED (threadx) member of an NM-managed bus may NOT skip `nm` — its
// cyclic producers would be emitted without the nm_up gate (REQ-COM-007) and transmit into a
// sleeping cluster (codex on #264).
fn test_dissolved_threadx_node_without_nm_alloc_is_error() {
	mut s := clean_dissolved()
	s.nodes[0].has_nm_alloc = false
	s.nodes[0].view.has_nm = false
	issues := validate_system_gen(s)
	assert issue_msgs(issues).any(it.contains('must allocate `nm`')), issue_msgs(issues).str()
	assert 'REQ-TOPO-004' in reqs_of(issues, .error)
}

// REQ-TOPO-001: a signal field must be a fixed scalar type (no heap types).
fn test_dissolved_non_scalar_field() {
	mut s := clean_dissolved()
	s.signals[0].fields = {
		'kph': 'string'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('unsupported type "string"'))
	// an array is for a SOME/IP event, and this one is on CAN
	s.signals[0].fields = {
		'kph': '[2]u8'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('unsupported type "[2]u8"')
		&& it.contains('only in a SOME/IP event'))
}

// REQ-TOPO-001: a NON-producer node writing a declared signal.
fn test_dissolved_nonproducer_write_rejected() {
	mut s := clean_dissolved()
	s.nodes[1].view.fb_writes = ['Rpm', 'Speed'] // b writes Speed, but a is the producer
	assert issue_msgs(validate_system_gen(s)).any(it.contains('only the producer may write'))
}

// REQ-TOPO-002: an OMITTED telemetry id defaults to 0 and the CpuLoad frame is
// always sent, so two id-less threadx nodes both transmit at CAN id 0 — the
// effective ids collide even though neither authored one.
fn test_dissolved_omitted_telemetry_ids_collide_at_zero() {
	mut s := clean_dissolved()
	s.nodes[0].view.telem_id = 0
	s.nodes[1].view.telem_id = 0
	assert issue_msgs(validate_system_gen(s)).any(it.contains('telemetry id 0x0')
		&& it.contains('single-writer')), issue_msgs(validate_system_gen(s)).str()
}

// REQ-TOPO-005: a [[route]] authored in a partial is uncheckable wiring.
fn test_dissolved_partial_authors_route() {
	mut s := clean_dissolved()
	s.nodes[0].view.authored_routes = true
	assert issue_msgs(validate_system_gen(s)).any(it.contains('authors bus wiring')
		&& it.contains('[[route]]'))
}

// REQ-TOPO-005: so is an [[nm_bus]] authored in a partial — sysgen writes the gateway's own.
fn test_dissolved_partial_authors_nm_bus() {
	mut s := clean_dissolved()
	s.nodes[0].view.authored_nm_bus = true
	assert issue_msgs(validate_system_gen(s)).any(it.contains('authors bus wiring')
		&& it.contains('[[nm_bus]]'))
}

// REQ-TOPO-005: a partial node that authors bus wiring (bypasses the checks).
fn test_dissolved_partial_authors_wiring() {
	mut s := clean_dissolved()
	s.nodes[0].view.local_buses = ['can0'] // authored a [bus.can0]
	assert issue_msgs(validate_system_gen(s)).any(it.contains('authors bus wiring'))
}

// REQ-TOPO-005: a partial authoring a bus-endpoint [[signal]] with NO [bus.*].
fn test_dissolved_partial_signal_without_bus_table() {
	mut s := clean_dissolved()
	s.nodes[0].view.authored_signals = true // authored a [[signal]] (no [bus])
	assert issue_msgs(validate_system_gen(s)).any(it.contains('authors bus wiring')
		&& it.contains('[[signal]]'))
}

// REQ-TOPO-005: the producer's FBs must actually write the signal.
fn test_dissolved_producer_doesnt_write() {
	mut s := clean_dissolved()
	s.nodes[0].view.fb_writes = [] // 'a' declared producer of Speed but writes nothing
	assert issue_msgs(validate_system_gen(s)).any(it.contains('has no FB that writes it'))
}

// REQ-TOPO-001: a signal whose producer isn't a declared node.
fn test_dissolved_producer_not_a_node() {
	mut s := clean_dissolved()
	s.signals[0].producer = 'ghost'
	assert issue_msgs(validate_system_gen(s)).any(it.contains('producer "ghost" is not a declared node'))
}

// REQ-TOPO-001: the producer must sit on the signal's bus.
fn test_dissolved_producer_off_bus() {
	mut s := clean_dissolved()
	s.nodes[0].buses = [] // 'a' produces Speed on compute but isn't on it
	assert issue_msgs(validate_system_gen(s)).any(it.contains('does not sit on its bus'))
}

// REQ-TOPO-001: a producer that also reads its own bus-published signal.
fn test_dissolved_producer_reads_own_signal() {
	mut s := clean_dissolved()
	s.nodes[0].view.fb_reads = ['Rpm', 'Speed'] // a produces Speed AND reads it
	assert issue_msgs(validate_system_gen(s)).any(it.contains('also reads it'))
}

// REQ-TOPO-001: a signal declared with no fields (loom2v rejects an empty map).
fn test_dissolved_signal_no_fields() {
	mut s := clean_dissolved()
	s.signals[0].fields = map[string]string{}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('has no value field'))
}

// REQ-TOPO-004: a threadx+telemetry cluster member that produces/consumes NO
// system signal has no bridge, so loom2v emits no comm thread — its generated
// [nm] never runs (dead NM). Telemetry alone is not a bridge.
fn test_dissolved_signalless_cluster_member_is_error() {
	mut s := clean_dissolved()
	s.nodes << Node{
		name:         'c'
		buses:        ['compute']
		nm:           0x15
		has_nm_alloc: true
		trace:        3
		view:         NodeView{
			is_threadx:    true
			has_telemetry: true
			// no fb_reads / fb_writes: not a producer, reads nothing -> no bridge
		}
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('node "c"')
		&& it.contains('produces/consumes no system signal')), issue_msgs(validate_system_gen(s)).str()
}

// REQ-TOPO-001: receive metadata alone has no value for the bridge to serialize, and a `valid`
// field is refused (loom2v refuses it on a received signal).
fn test_dissolved_metadata_only_and_valid_rejected() {
	mut s := clean_dissolved()
	s.signals[0].fields = {
		'status': 'RxStatus'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('has no value field'))
	s.signals[0].fields = {
		'kph':   'u16'
		'valid': 'bool'
	}
	assert issue_msgs(validate_system_gen(s)).any(it.contains('`valid` field is not carried'))
}

// REQ-TOPO-002: a telemetry id equal to a DBC application frame aliases two
// different frames on the wire.
fn test_dissolved_telemetry_aliases_dbc_frame_is_error() {
	mut s := clean_dissolved()
	s.nodes[0].view.telem_id = 0x120 // == SpeedFrame (288) in good_dbc
	assert issue_msgs(validate_system_gen(s)).any(it.contains('aliases DBC application frame "SpeedFrame"')), issue_msgs(validate_system_gen(s)).str()
}

// REQ-TOPO-002: two nodes with the same explicit telemetry id on one bus are an
// unowned multi-writer (the comm threads both transmit that frame).
fn test_dissolved_telemetry_id_collision_is_error() {
	mut s := clean_dissolved()
	s.nodes[0].view.telem_id = 0x7e0
	s.nodes[1].view.telem_id = 0x7e0 // same id as node a
	assert issue_msgs(validate_system_gen(s)).any(it.contains('telemetry id 0x7e0')
		&& it.contains('single-writer')), issue_msgs(validate_system_gen(s)).str()
}

// REQ-TOPO-002: a node's telemetry id and detail_id must differ.
fn test_dissolved_telemetry_id_equals_detail_is_error() {
	mut s := clean_dissolved()
	s.nodes[0].view.telem_id = 0x7e0
	s.nodes[0].view.telem_detail_id = 0x7e0 // same as its own id
	assert issue_msgs(validate_system_gen(s)).any(it.contains('collides with its own')), issue_msgs(validate_system_gen(s)).str()
}

// REQ-TOPO-001: the producer writing a signal from two FBs (two publishers).
fn test_dissolved_two_writers_rejected() {
	mut s := clean_dissolved()
	s.nodes[0].view.fb_writes = ['Speed', 'Speed'] // two handlers write Speed
	assert issue_msgs(validate_system_gen(s)).any(it.contains('writes it from 2 FBs'))
}

// REQ-TOPO-001: a node whose bus is not declared in system.toml.
fn test_dissolved_undeclared_bus() {
	mut s := clean_dissolved()
	s.nodes[0].buses = ['ghostbus']
	s.signals[0].bus = 'ghostbus' // so membership passes textually
	assert issue_msgs(validate_system_gen(s)).any(it.contains('bus "ghostbus" is not declared'))
}

// REQ-TOPO-001: an FB reading a signal the system never declared.
fn test_dissolved_unknown_read_is_error() {
	mut s := clean_dissolved()
	s.nodes[0].view.fb_reads = ['Rpm', 'Ghost']
	assert issue_msgs(validate_system_gen(s)).any(it.contains('reads "Ghost"')
		&& it.contains('neither a system signal nor a node-local'))
}

// REQ-TOPO-005/001: a NODE-LOCAL signal (an io point) is the node's application,
// not bus wiring — an FB may read/write it, and it does NOT trip the internals-only
// or unknown-signal checks (a gpio/adc/pwm node in the dissolution).
fn test_dissolved_local_io_signal_accepted() {
	mut s := clean_dissolved()
	s.nodes[0].view.local_signals = ['UserButton', 'LedGreen']
	s.nodes[0].view.fb_reads = ['Rpm', 'UserButton'] // Rpm = system, UserButton = local io
	s.nodes[0].view.fb_writes = ['LedGreen'] // a local io output
	// neither the local read nor the local write is an error
	assert !issue_msgs(validate_system_gen(s)).any(it.contains('UserButton'))
	assert !issue_msgs(validate_system_gen(s)).any(it.contains('LedGreen'))
}

// routine_node: node a's view parsed from an ecu.toml whose [[routine]] "SelfTest" is served by
// handlers reading and writing the given names
fn routine_node(handlers string) NodeView {
	doc := toml.parse_text('[[routine]]\nid = 0x0201\nname = "SelfTest"\n\n[[fb]]\nname = "Checker"\nthread = "t0"\nhandler = [${handlers}]\n') or {
		panic(err)
	}
	mut v := parse_node_view(doc)
	v.fb_reads << 'Rpm'
	v.fb_writes << 'Speed'
	v.is_threadx = true
	v.has_telemetry = true
	v.telem_bus = 'can0'
	v.telem_id = 0x7e0
	return v
}

// REQ-TOPO-001: a [[routine]]'s request and result (docs/diagnostics.md §3.1) are the node's own —
// its FB reads one and writes the other — while a name that is no routine's still fails.
fn test_dissolved_routine_ports_accepted() {
	mut s := clean_dissolved()
	s.nodes[0].view = routine_node('{ name = "run", period_ms = 10, reads = ["SelfTestRequest"], writes = ["SelfTestResult"] }')
	assert !issue_msgs(validate_system_gen(s)).any(it.contains('SelfTest')), issue_msgs(validate_system_gen(s)).str()
	assert !issue_msgs(validate_system(s)).any(it.contains('SelfTest'))
	s.nodes[0].view.fb_reads << 'OtherRequest'
	assert issue_msgs(validate_system_gen(s)).any(it.contains('reads "OtherRequest"'))
}

// @verifies REQ-DIAG-087
// A routine's request is only READ by its FB and its result only WRITTEN by it: an FB writing the
// request (the server's cell) or reading the result, a second writer of the result, or no reader of
// the request is refused by a dissolved system in the words loom2v refuses the node by.
fn test_routine_request_and_result_directions_are_refused() {
	for c in [
		['{ name = "run", reads = ["SelfTestRequest"], writes = ["SelfTestResult", "SelfTestRequest"] }',
			'`SelfTestRequest` is written by [\'Checker.run\'] — the diagnostic server alone writes a routine\'s request'],
		['{ name = "run", reads = ["SelfTestRequest", "SelfTestResult"], writes = ["SelfTestResult"] }',
			'`SelfTestResult` is read by [\'Checker.run\'] — the diagnostic server alone reads a routine\'s result'],
		['{ name = "run", reads = ["SelfTestRequest"], writes = ["SelfTestResult"] }, { name = "aux", writes = ["SelfTestResult"] }',
			'`SelfTestResult` must be written by the handler that reads `SelfTestRequest` (Checker.run) and by no other'],
		['{ name = "run", writes = ["SelfTestResult"] }',
			'`SelfTestRequest` must be read by exactly one FB handler (the one that runs it), not 0'],
	] {
		mut s := clean_dissolved()
		s.nodes[0].view = routine_node(c[0])
		msgs := issue_msgs(validate_system_gen(s))
		want := 'node "a": [[routine]] "SelfTest": ${c[1]}'
		assert msgs.any(it.starts_with(want)), '${c[0]}: ${msgs}'
		assert !msgs.any(it.contains('neither a system signal')), '${c[0]}: ${msgs}'
		// a composed system says it once, through loom2v (check_node_generatable, which needs the
		// node's file), and nothing of its own
		assert !issue_msgs(validate_system(s)).any(it.contains('[[routine]]')), '${c[0]}'
	}
}

// REQ-TOPO-001: a signal no other node reads is a warning, not an error.
fn test_dissolved_unread_signal_is_warning() {
	mut s := clean_dissolved()
	s.nodes[1].view.fb_reads = [] // nobody reads Speed anymore
	issues := validate_system_gen(s)
	assert issue_msgs(issues).len == 0
	assert issues.any(it.severity == .warning && it.msg.contains('Speed')
		&& it.msg.contains('read by no other node'))
}

// REQ-TOPO-001: receive metadata (status / lost) is not lowered from system.toml — the node
// declares it — so a system signal carrying either is refused, whatever its bus or endpoints.
fn test_dissolved_receive_metadata_refused() {
	mut s := clean_dissolved()
	for meta in ['status', 'lost'] {
		s.signals[0].fields = {
			'kph': 'u16'
			meta:  if meta == 'status' { 'RxStatus' } else { 'u16' }
		}
		assert issue_msgs(validate_system_gen(s)).any(it.contains('is not authored in system.toml')), issue_msgs(validate_system_gen(s)).str()
	}
}

// codex #142 round 10: loom2v spawns partition_telem() on the HOST target too
// (not just threadx), so two host telemetry nodes sharing an id collide.
fn test_host_telemetry_id_collision_gen() {
	mut s := clean_dissolved()
	for i in 0 .. 2 {
		s.nodes[i].view.is_threadx = false // host target
		s.nodes[i].view.telem_id = 0x7e0 // same id on the same bus
	}
	assert issue_msgs(check_telemetry_frames(s)).any(it.contains('telemetry id 0x7e0')
		&& it.contains('single-writer')), issue_msgs(check_telemetry_frames(s)).str()
}

// codex parity (#141 round 11): loom2v's parse_telemetry defaults an omitted
// `enabled` to FALSE — [telemetry] with a bus but no enabled key does not give a
// threadx node its telemetry channel.
fn test_telemetry_enabled_defaults_false_gen() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_tenon_gen_${os.getpid()}')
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
bus = "can0"
') or {
		panic(err)
	}
	doc := toml.parse_file(os.join_path(dir, 'n.toml')) or { panic(err) }
	view := parse_node_view(doc)
	assert !view.has_telemetry, 'omitted [telemetry].enabled must default to false (loom2v parse_telemetry)'
}

// ===== SOME/IP carrier (#248) =====
//
// A bus carries a KIND. `can` matches a node to a bus by shared `interface` — every
// node literally says "can0". A `someip` bus carries a SERVICE, and each eth node has
// its OWN address, so interface equality cannot express "on the same segment": a node
// joins by NAMING the bus, and its local [someip] endpoint is what that claim resolves
// to. These pin the rules that differ from CAN — and the ones that must NOT.

// a clean someip system: telem (.51) and sysnode (.50) on one service, each producing
// what the other consumes. Their interfaces differ ON PURPOSE — that is the carrier.
fn clean_someip() System {
	return System{
		buses: [
			Bus{
				name:        'backbone'
				kind:        'someip'
				service:     0x0100
				has_service: true
				version:     1
			},
		]
		nodes: [
			Node{
				name:      'telem'
				buses:     ['backbone']
				trace:     1
				has_trace: true
				view:      NodeView{
					produces:       {
						'192.168.0.51': ['BenchLoad']
					}
					consumes:       {
						'192.168.0.51': ['LampCmd']
					}
					local_buses:    ['192.168.0.51']
					has_someip:     true
					someip_iface:   '192.168.0.51'
					someip_service: 0x0100
					someip_version: 1
					someip_peer:    '192.168.0.50:30490'
					someip_port:    30490
					sig_frame_id:   {
						'192.168.0.51|BenchLoad': u32(0x8001)
						'192.168.0.51|LampCmd':   u32(0x8010)
					}
					sig_fields:     {
						'192.168.0.51|BenchLoad': 'load:u8'
						'192.168.0.51|LampCmd':   'level:u8'
					}
					sig_payload:    {
						'192.168.0.51|BenchLoad': 'signals=BenchLoad;e2e=data_id=33,ctr=7,crc=8'
						'192.168.0.51|LampCmd':   'signals=LampCmd;e2e=none'
					}
				}
			},
			Node{
				name:      'sysnode'
				buses:     ['backbone']
				trace:     2
				has_trace: true
				view:      NodeView{
					produces:       {
						'192.168.0.50': ['LampCmd']
					}
					consumes:       {
						'192.168.0.50': ['BenchLoad']
					}
					local_buses:    ['192.168.0.50']
					has_someip:     true
					someip_iface:   '192.168.0.50'
					someip_service: 0x0100
					someip_version: 1
					someip_peer:    '192.168.0.51:30490'
					someip_port:    30490
					sig_frame_id:   {
						'192.168.0.50|BenchLoad': u32(0x8001)
						'192.168.0.50|LampCmd':   u32(0x8010)
					}
					sig_fields:     {
						'192.168.0.50|BenchLoad': 'load:u8'
						'192.168.0.50|LampCmd':   'level:u8'
					}
					sig_payload:    {
						'192.168.0.50|BenchLoad': 'signals=BenchLoad;e2e=data_id=33,ctr=7,crc=8'
						'192.168.0.50|LampCmd':   'signals=LampCmd;e2e=none'
					}
				}
			},
		]
	}
}

fn test_someip_clean_system_has_no_errors() {
	issues := validate_system(clean_someip())
	assert issue_msgs(issues).len == 0, 'clean someip system flagged: ${issue_msgs(issues)}'
}

// the membership claim is only honoured against a real local endpoint: a node that
// names a someip bus but has no [someip] block has nothing to join it with.
fn test_someip_claim_without_endpoint_is_error() {
	mut s := clean_someip()
	s.nodes[0].view.has_someip = false
	s.nodes[0].view.someip_iface = ''
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('claims someip bus "backbone"') && it.contains('no [someip] endpoint')), e.str()
}

// [someip].bus must name one of the node's OWN [bus.*] tables — otherwise the
// endpoint the membership resolves to is not an interface the node ever opens.
fn test_someip_endpoint_must_be_a_local_bus() {
	mut s := clean_someip()
	s.nodes[0].view.someip_iface = 'eth9'
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('[someip].bus resolves to "eth9"')), e.str()
}

// the service contract is the system's, not the node's: a member built for another
// service is dropped by the receive envelope, so the two are silently deaf.
fn test_someip_service_mismatch_is_error() {
	mut s := clean_someip()
	s.nodes[1].view.someip_service = 0x0200
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('service 0x200') && it.contains('declares 0x100')), e.str()
}

fn test_someip_version_mismatch_is_error() {
	mut s := clean_someip()
	s.nodes[1].view.someip_version = 2
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('interface version 2') && it.contains('declares 1')), e.str()
}

// the exemption is ENDPOINT-scoped, not node-scoped: claiming a someip bus must not
// buy a node silence for every OTHER undeclared interface it opens (codex #248).
fn test_someip_exemption_does_not_cover_other_interfaces() {
	mut s := clean_someip()
	s.nodes[0].view.local_buses << 'can9'
	s.nodes[0].view.produces['can9'] = ['Stray']
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('[bus.can9]') && it.contains('not declared by any system bus')), e.str()
}

// ownership resolves THROUGH the endpoint: producers_on/consumers_on key on the
// node's own address, not the bus's interface, or every collision on a someip bus
// would pass silently (codex #248).
fn test_someip_two_writers_is_error() {
	mut s := clean_someip()
	s.nodes[1].view.produces['192.168.0.50'] = ['LampCmd', 'BenchLoad']
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('"BenchLoad" transmitted by 2 nodes')), e.str()
}

fn test_someip_producer_without_consumer_is_error() {
	mut s := clean_someip()
	s.nodes[1].view.consumes['192.168.0.50'] = []
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('"BenchLoad"') && it.contains('no node receives it')), e.str()
}

// the carrier is an enum: a typo must fail here, not silently fall back to CAN.
fn test_unknown_bus_kind_is_error() {
	mut s := clean_someip()
	s.buses[0].kind = 'somepi'
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('unknown kind "somepi"')), e.str()
}

// the contract fields follow the carrier — a `dbc` on a someip bus (or a service on
// a CAN bus) is read by nothing and would be silently ignored.
fn test_contract_fields_must_match_the_carrier() {
	mut s := clean_someip()
	s.buses[0].dbc = 'backbone.dbc'
	assert issue_msgs(validate_system(s)).any(it.contains('carries a service, not DBC frames')), 'someip bus with a dbc must be rejected'
	mut c := clean_system()
	c.buses[0].has_service = true
	assert issue_msgs(validate_system(c)).any(it.contains('a CAN bus carries DBC frames')), 'can bus with a service must be rejected'
}

// REQ-TOPO-003: a someip bus's contract is its SERVICE — the DBC requirement must
// not reject it (the signal rides an event), and the service must be declared.
fn test_someip_bus_contract_is_the_service() {
	mut s := System{
		buses:   [
			Bus{
				name:        'backbone'
				kind:        'someip'
				service:     0x0100
				has_service: true
			},
		]
		signals: [
			SysSignal{
				name:     'BenchLoad'
				producer: 'telem'
				bus:      'backbone'
			},
		]
	}
	// no "bus has no `dbc`" error: a someip signal has no DBC frame to conform to
	assert !issue_msgs(check_dbc_conformance(s)).any(it.contains('no `dbc`')), issue_msgs(check_dbc_conformance(s)).str()
	s.buses[0].has_service = false
	e := issue_msgs(check_topology_wellformed(s))
	assert e.any(it.contains('kind = "someip" needs a `service`')), e.str()
}

// DISSOLUTION lowers a system-scope signal into CAN wiring; there is no SOME/IP
// lowering yet, so the combination must fail the gate rather than be generated as a
// A someip signal must name the EVENT that carries it: the system owns that layout, because a
// someip bus has no DBC to own it (#245). Before, any signal on a someip bus was refused
// outright ("not lowered from system.toml yet") — the lowering exists now, so what is checked
// is the contract, not the carrier.
fn test_someip_signal_without_a_frame_is_error() {
	mut s := clean_someip()
	s.signals = [
		SysSignal{
			name:     'BenchLoad'
			producer: 'telem'
			bus:      'backbone'
			fields:   {
				'load': 'u8'
			}
		},
	]
	e := issue_msgs(check_signals_dissolved(s))
	assert e.any(it.contains('no [[frame]] carries it')), e.str()
}

fn test_someip_signal_with_its_event_is_accepted() {
	mut s := clean_someip()
	s.nodes[0].view.fb_writes = ['BenchLoad'] // the producing FB, as a real node has
	s.signals = [
		SysSignal{
			name:     'BenchLoad'
			producer: 'telem'
			bus:      'backbone'
			fields:   {
				'load': 'u8'
			}
		},
	]
	s.signals[0].frame = 'BenchTelem' // a someip signal names its event, like a CAN one names its frame
	s.frames = [
		SysFrame{
			name:    'BenchTelem'
			bus:     'backbone'
			id:      0x8001
			id_raw:  0x8001
			has_id:  true
			signals: ['BenchLoad']
		},
	]
	assert issue_msgs(check_signals_dissolved(s)).len == 0, issue_msgs(check_signals_dissolved(s)).str()
}

// two events sharing an id is a SILENT mis-delivery: the receive envelope dispatches on the id.
fn test_two_someip_events_sharing_an_id_is_error() {
	mut s := clean_someip()
	s.frames = [
		SysFrame{
			name:    'A'
			bus:     'backbone'
			id:      0x8001
			id_raw:  0x8001
			has_id:  true
			signals: ['BenchLoad']
		},
		SysFrame{
			name:    'B'
			bus:     'backbone'
			id:      0x8001
			id_raw:  0x8001
			has_id:  true
			signals: ['BenchLoad']
		},
	]
	e := issue_msgs(check_signals_dissolved(s))
	assert e.any(it.contains('both use event id 0x8001')), e.str()
}

// a system [[frame]] declares a SOME/IP event; a CAN frame's layout comes from its bus's dbc.
fn test_a_system_frame_on_a_can_bus_is_error() {
	mut s := clean_someip()
	s.buses << Bus{
		name: 'compute'
		kind: 'can'
	}
	s.frames = [
		SysFrame{
			name:    'VehSpeedFrame'
			bus:     'compute'
			id:      0x120
			id_raw:  0x120
			has_id:  true
			signals: ['BenchLoad']
		},
	]
	e := issue_msgs(check_signals_dissolved(s))
	assert e.any(it.contains('is kind = "can"')), e.str()
}

// a node has ONE [someip] block, so it offers ONE service — two claimed someip
// buses would validate both contracts against the same endpoint.
fn test_node_claiming_two_someip_buses_is_error() {
	mut s := clean_someip()
	s.buses << Bus{
		name:        'backbone2'
		kind:        'someip'
		service:     0x0200
		has_service: true
	}
	s.nodes[0].buses << 'backbone2'
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('claims 2 someip buses')), e.str()
}

// the node's [someip] endpoint is parsed from its ecu.toml with the bus key RESOLVED
// to its interface — the node's address, which is what membership lines up against.
fn test_parse_node_view_extracts_the_someip_endpoint() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_someip_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'n.toml'), '
[bus.eth0]
kind      = "eth"
interface = "192.168.0.51"
[someip]
bus     = "eth0"
service = 0x0100
version = 1
') or {
		panic(err)
	}
	doc := toml.parse_file(os.join_path(dir, 'n.toml')) or { panic(err) }
	view := parse_node_view(doc)
	assert view.has_someip
	assert view.someip_iface == '192.168.0.51', 'the [someip].bus key must resolve to the interface, got "${view.someip_iface}"'
	assert view.someip_service == 0x0100
	assert view.someip_version == 1
}

// --- what MEMBERSHIP alone does not give you (codex #248 r4) ---
//
// There is no service discovery on the target: the generated bridge talks ONLY to
// its static peer and dispatches a received payload on the EVENT id. So two nodes
// naming the same bus are not thereby connected, and syscheck must not credit
// reachability across them until the wiring actually lines up.

// each member's peer must be the OTHER member's endpoint, or both send into the void
// (e.g. both pointing at the off-system bench tool at .190).
fn test_someip_peers_must_be_reciprocal() {
	mut s := clean_someip()
	s.nodes[0].view.someip_peer = '192.168.0.190:30491' // the bench tool, not the peer node
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('[someip].peer is "192.168.0.190:30491"')
		&& it.contains('never exchange a datagram')), e.str()
}

fn test_someip_peer_port_mismatch_is_error() {
	mut s := clean_someip()
	s.nodes[0].view.someip_peer = '192.168.0.50:30999' // right node, wrong port
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('never exchange a datagram')), e.str()
}

// a static peer is point-to-point: a third member cannot be wired at all today.
fn test_someip_third_member_is_error() {
	mut s := clean_someip()
	mut third := s.nodes[1]
	third.name = 'hmi'
	third.trace = 3
	third.view.someip_iface = '192.168.0.52'
	third.view.local_buses = ['192.168.0.52']
	s.nodes << third
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('3 members') && it.contains('point-to-point')), e.str()
}

// two members bringing up the SAME address on one segment is an ARP conflict.
fn test_someip_duplicate_endpoint_address_is_error() {
	mut s := clean_someip()
	s.nodes[1].view.someip_iface = '192.168.0.51' // same as telem
	s.nodes[1].view.local_buses = ['192.168.0.51']
	s.nodes[1].view.produces = {
		'192.168.0.51': ['LampCmd']
	}
	s.nodes[1].view.consumes = {
		'192.168.0.51': ['BenchLoad']
	}
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('both use endpoint address "192.168.0.51"')), e.str()
}

// the receive bridge dispatches on the EVENT id — matching signal NAMES are not
// enough, so a producer at 0x8001 and a consumer at 0x8002 must be rejected.
fn test_someip_event_id_mismatch_is_error() {
	mut s := clean_someip()
	s.nodes[1].view.sig_frame_id['192.168.0.50|BenchLoad'] = u32(0x8002)
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('event 0x8001 on "telem"') && it.contains('0x8002 on "sysnode"')), e.str()
}

fn test_someip_signal_without_an_event_id_is_error() {
	mut s := clean_someip()
	s.nodes[0].view.sig_frame_id.delete('192.168.0.51|BenchLoad')
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('transmits signal "BenchLoad"') && it.contains('no [[frame]] id')), e.str()
}

// service 0x0000 is a legal id (the per-node schema takes the full u16 range), so
// the bus check must reject an OMITTED key, not the value zero.
fn test_someip_service_zero_is_a_legal_id() {
	mut s := clean_someip()
	s.buses[0].service = 0
	s.buses[0].has_service = true
	s.nodes[0].view.someip_service = 0
	s.nodes[1].view.someip_service = 0
	e := issue_msgs(validate_system(s))
	assert !e.any(it.contains('needs a `service`')), 'service = 0x0000 is a declared id, not an omission: ${e}'
}

// the endpoint's peer/port and each signal's event id come from the node's ecu.toml
// (a RECEIVE frame binds its event just as much as a transmit one).
fn test_parse_node_view_extracts_peer_and_event_ids() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_someip_ev_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'n.toml'), '
[bus.eth0]
kind      = "eth"
interface = "192.168.0.51"
[someip]
bus     = "eth0"
service = 0x0100
port    = 30490
peer    = "192.168.0.190:30491"
[[frame]]
name    = "BenchTelem"
bus     = "eth0"
id      = 0x8001
signals = ["BenchLoad"]
tx      = { mode = "cyclic", cycle_ms = 300 }
[[frame]]
name    = "BenchCmd"
bus     = "eth0"
id      = 0x8010
signals = ["LampCmd"]
') or {
		panic(err)
	}
	doc := toml.parse_file(os.join_path(dir, 'n.toml')) or { panic(err) }
	view := parse_node_view(doc)
	assert view.someip_peer == '192.168.0.190:30491'
	assert view.someip_port == 30490
	assert view.sig_frame_id['192.168.0.51|BenchLoad'] or { 0 } == u32(0x8001)
	assert view.sig_frame_id['192.168.0.51|LampCmd'] or { 0 } == u32(0x8010), 'a RECEIVE frame binds its event id too'
}

// --- one event, one payload contract (codex #248 r5) ---
//
// The same event id is not enough: the receiver enforces its own payload length and
// unpacks its own DERIVED layout. That layout comes from the signal's fields, the
// frame's signal list (packing order) and its E2E parameters — comparing those inputs
// is exact, because one generator derives both ends from them.

fn test_someip_field_mismatch_is_error() {
	mut s := clean_someip()
	s.nodes[1].view.sig_fields['192.168.0.50|BenchLoad'] = 'load:u32'
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('fields {load:u8} on "telem"') && it.contains('{load:u32} on "sysnode"')), e.str()
}

// signal ORDER inside the event sets the packing, so the same set in another order is
// a different wire layout.
fn test_someip_packing_order_mismatch_is_error() {
	mut s := clean_someip()
	s.nodes[0].view.sig_payload['192.168.0.51|BenchLoad'] = 'signals=BenchTicks,BenchLoad;e2e=data_id=33,ctr=7,crc=8'
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('one event, one payload contract')), e.str()
}

// E2E is part of the contract: a receiver checking a counter/CRC the sender never
// wrote fails every frame.
fn test_someip_e2e_mismatch_is_error() {
	mut s := clean_someip()
	s.nodes[1].view.sig_payload['192.168.0.50|BenchLoad'] = 'signals=BenchLoad;e2e=none'
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('one event, one payload contract')), e.str()
}

// two spellings of ONE address are one host: ecucheck accepts both dotted quads and
// they resolve identically, so the duplicate-address guard must not be bypassed.
fn test_someip_duplicate_address_across_spellings_is_error() {
	mut s := clean_someip()
	s.nodes[1].view.someip_iface = '192.168.000.051' // == telem's .51
	s.nodes[1].view.local_buses = ['192.168.000.051']
	s.nodes[1].view.produces = {
		'192.168.000.051': ['LampCmd']
	}
	s.nodes[1].view.consumes = {
		'192.168.000.051': ['BenchLoad']
	}
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('both use endpoint address')), e.str()
}

// the same normalization applies the other way: a peer spelled with padded octets
// still points at its peer, and must NOT be reported as unreachable.
fn test_someip_peer_spelling_is_normalized() {
	mut s := clean_someip()
	s.nodes[0].view.someip_peer = '192.168.000.050:30490'
	e := issue_msgs(validate_system(s))
	assert !e.any(it.contains('never exchange a datagram')), 'a padded dotted quad is the same peer: ${e}'
}

// the wire widths are part of the contract: service is u16, interface version u8 —
// and an unused advertised bus must not be able to carry an impossible one.
fn test_someip_contract_ranges_are_validated() {
	mut s := clean_someip()
	s.buses[0].service_ok = false
	assert issue_msgs(validate_system(s)).any(it.contains('service id range')), 'out-of-range service must be rejected'
	mut t := clean_someip()
	t.buses[0].version_ok = false
	assert issue_msgs(validate_system(t)).any(it.contains('interface version range')), 'out-of-range version must be rejected'
}

// version = 0 is a legal SOME/IP interface version, so a CAN bus declaring it is a
// carrier mistake that presence — not the value — has to catch.
fn test_can_bus_with_explicit_version_zero_is_error() {
	mut c := clean_system()
	c.buses[0].has_version = true
	e := issue_msgs(validate_system(c))
	assert e.any(it.contains('a CAN bus carries DBC frames')), e.str()
}

// the payload contract comes out of the node's own ecu.toml: field order, the frame's
// signal list, and its E2E parameters.
fn test_parse_node_view_extracts_the_payload_contract() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_someip_pl_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'n.toml'), '
[bus.eth0]
kind      = "eth"
interface = "192.168.0.51"
[someip]
bus     = "eth0"
service = 0x0100
[[signal]]
name = "BenchLoad"
fields = { load = "u8" }
from = "app"
to   = "eth0"
[[frame]]
name    = "BenchTelem"
bus     = "eth0"
id      = 0x8001
signals = ["BenchLoad"]
e2e     = { data_id = 0x21, counter_pos = 7, crc_pos = 8 }
') or {
		panic(err)
	}
	doc := toml.parse_file(os.join_path(dir, 'n.toml')) or { panic(err) }
	view := parse_node_view(doc)
	assert view.sig_fields['192.168.0.51|BenchLoad'] or { '' } == 'load:u8'
	assert (view.sig_payload['192.168.0.51|BenchLoad'] or { '' }).contains('data_id=33'), view.sig_payload.str()
}

// --- round 6: what is NOT data (codex #248 r6) ---

// TOML table order is not data — ecumodel.eth_layouts sorts field names before
// packing, so two nodes listing the same fields in different order build the
// IDENTICAL wire and must not be reported as a payload mismatch.
fn test_someip_field_order_is_not_a_mismatch() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_someip_ord_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mk := fn (dir string, file string, fields string) NodeView {
		os.write_file(os.join_path(dir, file), '
[bus.eth0]
kind      = "eth"
interface = "192.168.0.51"
[someip]
bus     = "eth0"
service = 0x0100
[[signal]]
name = "Telem"
fields = ${fields}
from = "app"
to   = "eth0"
') or {
			panic(err)
		}
		doc := toml.parse_file(os.join_path(dir, file)) or { panic(err) }
		return parse_node_view(doc)
	}
	a := mk(dir, 'a.toml', '{ load = "u8", ticks = "u32" }')
	b := mk(dir, 'b.toml', '{ ticks = "u32", load = "u8" }')
	assert a.sig_fields['192.168.0.51|Telem'] or { 'a' } == b.sig_fields['192.168.0.51|Telem'] or { 'b' },
		'field order is not data (eth_layouts sorts by name): ${a.sig_fields} vs ${b.sig_fields}'
}

// a port with leading zeroes is the same port: loom2v parses it numerically, so a
// correctly wired pair must not be reported as unreachable.
fn test_someip_peer_port_spelling_is_normalized() {
	mut s := clean_someip()
	s.nodes[0].view.someip_peer = '192.168.0.50:030490'
	e := issue_msgs(validate_system(s))
	assert !e.any(it.contains('never exchange a datagram')), 'a zero-padded port is the same port: ${e}'
}

// NM is the CAN alive-frame protocol — a cluster declared on a someip carrier
// configures nothing and would be silently ignored.
fn test_nm_cluster_on_a_someip_bus_is_error() {
	mut s := clean_someip()
	s.buses[0].has_nm_cluster = true
	s.buses[0].nm_peers_lo = 0x500
	s.buses[0].nm_peers_hi = 0x53f
	e := issue_msgs(validate_system(s))
	assert e.any(it.contains('cannot carry an NM cluster')), e.str()
}

// REQ-TOPO-001: receive metadata on a SOME/IP signal is not generated (the codec would read it off
// the wire), so syscheck refuses it rather than report a system that fails generation.
fn test_someip_signal_receive_metadata_is_refused() {
	mut s := System{
		buses:   [
			Bus{
				name:        'backbone'
				kind:        'someip'
				service:     0x0100
				has_service: true
			},
		]
		signals: [
			SysSignal{
				name:     'BenchLoad'
				producer: 'telem'
				bus:      'backbone'
				fields:   {
					'load':   'u16'
					'status': 'u8' // any type: the reserved name is the problem
				}
			},
		]
	}
	assert issue_msgs(check_signals_dissolved(s)).any(it.contains('is not authored in system.toml')), issue_msgs(check_signals_dissolved(s)).str()
}

// a receiver's `status` (RxStatus) is the bridge's and never on the wire: it stays out of the
// payload contract, or every protected receiver would read as a mismatch with its producer
fn test_a_receivers_status_is_not_part_of_the_payload_contract() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_someip_rxst_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'n.toml'), '
[bus.eth0]
kind      = "eth"
interface = "192.168.0.50"
[someip]
bus     = "eth0"
service = 0x0100
[[signal]]
name = "BenchLoad"
fields = { load = "u8", status = "RxStatus" }
from = "eth0"
to   = "app"
[[frame]]
name    = "BenchTelem"
bus     = "eth0"
id      = 0x8001
signals = ["BenchLoad"]
e2e     = { data_id = 0x21, counter_pos = 7, crc_pos = 8, timeout_ms = 1000 }
') or {
		panic(err)
	}
	doc := toml.parse_file(os.join_path(dir, 'n.toml')) or { panic(err) }
	view := parse_node_view(doc)
	assert view.sig_fields['192.168.0.50|BenchLoad'] or { '' } == 'load:u8', 'the receiver counts its status as payload'
}

// a tool that does not BUILD is an error of its own, never filtered into config errors (#313)
fn test_a_tool_that_does_not_build_says_so() {
	run_tool('no_such_tool', []) or {
		assert err.msg().starts_with('cannot build '), err.msg()
		return
	}
	assert false, 'a tool that cannot build ran'
}

// [boot] and its "0x10 02" row reach the system's REQ-NET-012 rule as the node gate reads them
fn test_the_handoff_row_is_read_apart_from_the_services() {
	doc := toml.parse_text('[boot]
[uds.services]
"0x10" = {}
"0x10 02" = { security = 2 }
"0x11" = { security = 1 }
') or { panic(err) }
	view := parse_node_view(doc)
	assert view.boot && view.uds_handoff_security == 2
	mut sids := view.uds_rows.map(it.sid)
	sids.sort()
	assert sids == [u8(0x10), 0x11], 'the handoff row is not a service row'
	none_doc := toml.parse_text('[uds]\ns3_ms = 5000\n') or { panic(err) }
	assert !parse_node_view(none_doc).boot
	// another sub-function row is not the handoff's level, nor a service row
	other := toml.parse_text('[boot]\n[uds.services]\n"0x11 01" = { security = 1 }\n') or {
		panic(err)
	}
	ov := parse_node_view(other)
	assert ov.uds_handoff_security == 0 && ov.uds_rows.len == 0
	off := toml.parse_text('boot = false\n') or { panic(err) }
	assert !parse_node_view(off).boot
}

// REQ-TOPO-001: a typo inside a table is refused, not read as the key's absence — the key sets
// are the schema's (tools/cfgschema), the same rows the reference doc and the editors use.
fn test_unknown_keys_inside_system_tables_are_rejected() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_unknown_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'system.toml')
	os.write_file(path, '
[bus.compute]
interface = "can0"
bitrat    = 500000
[bus.compute.nm]
peers = [0x500, 0x53F]
timout_ms = 300
[[signal]]
name = "S"
producr = "a"
[[node]]
name = "a"
ecu  = "a.toml"
endpoint = { address = "192.168.0.2", prot = 1 }
diag = { req = 1, rps = 2 }
[[route]]
gateway = "a"
form = "compute"
') or {
		panic(err)
	}
	s := parse_system(path) or { panic(err) }
	e := issue_msgs(check_topology_wellformed(s))
	for want in ['bus "compute": unknown key "bitrat"', 'bus "compute" nm: unknown key "timout_ms"',
		'signal "S": unknown key "producr"', 'node "a" endpoint: unknown key "prot"',
		'node "a" diag: unknown key "rps"', 'route: unknown key "form"'] {
		assert e.any(it.starts_with(want)), '${want} not in ${e}'
	}
	assert s.unknown_keys == []
}

// REQ-TOPO-002: a named [nm].alive resolves through the DBC of the bus the node's config names —
// by the rule its frames are placed by (node_can_bus): a node on edge alone calls edge can0, and
// its alive message is edge's, never that of compute, the system bus whose interface is can0
fn test_named_alive_resolves_on_the_nodes_own_bus() {
	dir := os.join_path(os.temp_dir(), 'sysmodel_lalive_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'edge.dbc'), 'VERSION ""\n\nBU_: a\n\nBO_ 1297 AliveMsg: 8 a\n SG_ Alive : 0|8@1+ (1,0) [0|255] "" a\n') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'node_a.toml'), '[bus.can0]\n[telemetry]\nbus = "can0"\n[target]\nkind    = "threadx"\ntick_ms = 1\n[nm]\nnode  = 0x11\nalive = "AliveMsg"\npeers = [0x500, 0x53F]\n[isotp]\nbus   = "can0"\nrx_id = 0x101\ntx_id = 0x102\n') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'system.toml'), '[bus.compute]\ninterface = "can0"\n\n[bus.edge]\ninterface = "can1"\ndbc = "edge.dbc"\n\n[[node]]\nname = "a"\necu = "node_a.toml"\nbuses = ["edge"]\nnm = 0x11\ntrace = 1\n') or {
		panic(err)
	}
	mut sys := parse_system(os.join_path(dir, 'system.toml')) or { panic(err) }
	load_errs := sys.load_nodes()
	assert load_errs.len == 0, load_errs.str()
	assert sys.nodes[0].view.alive == 0x511, '0x${sys.nodes[0].view.alive.hex()}'
}

// `built` is lowered nowhere in a composed system, which builds every node it names: refused there
fn test_built_is_refused_in_a_composed_system() {
	mut s := clean_system()
	s.nodes[0].has_built = true
	s.nodes[0].built = false
	assert issue_msgs(validate_system(s)).any(it.contains('`built` is read only on a dissolved system'))
}

// sysnode demanding by Speed, which it produces on compute, a bus with an NM cluster
fn demand_system() System {
	mut s := clean_system()
	s.buses[0].has_nm_cluster = true
	s.signals << SysSignal{
		name:     'Speed'
		producer: 'sysnode'
		bus:      'compute'
	}
	s.nodes[0].nm_demand = 'Speed'
	return s
}

// nm_requesters, nm_wakes: a node-internal signal per NM cluster of an NM member built here, which
// no FB writes
fn test_nm_requesters_is_a_node_internal_signal_no_fb_writes() {
	mut d := demand_system()
	d.nodes[0].nm_demand = ''
	rq := fn (d System, names []string, bad bool) []Issue {
		return nm_signals_issues(d, d.nodes[0], 'nm_requesters', NmSignals{ names: names, bad: bad })
	}
	assert rq(d, ['NmHeard'], false)[0].msg.contains('nm_requesters "NmHeard" is not a node-internal signal that no FB writes')
	d.nodes[0].view.local_signals << 'NmHeard'
	assert rq(d, ['NmHeard'], false) == []
	d.nodes[0].nm_requesters = NmSignals{
		names: ['NmHeard']
	}
	assert check_composed_unlowered(d).any(it.msg.contains('`nm_requesters` on a [[node]] is lowered by sysgen') && it.msg.contains('author [nm] requesters'))
	d.nodes[0].view.fb_writes << 'NmHeard'
	assert rq(d, ['NmHeard'], false)[0].msg.contains('no FB writes')
	d.nodes[0].view.fb_writes = []
	// one per cluster: a second entry for a node with one cluster, a signal named twice, not a list
	assert rq(d, ['', 'NmHeard'], false)[0].msg.contains('is entry 1, and the node is a member of 1 NM cluster ')
	assert rq(d, ['NmHeard', 'NmHeard'], false).any(it.msg.contains('is named for two NM clusters'))
	assert rq(d, [], true)[0].msg.contains('nm_requesters must be a list of signal names')
	d.nodes[0].has_nm_alloc = false
	assert rq(d, ['NmHeard'], false)[0].msg.contains('needs `nm`')
	// a node-level fault is said once, however many entries name a signal
	d.nodes[0].view.local_signals << 'NmHeardE'
	assert rq(d, ['NmHeard', 'NmHeardE'], false).filter(it.msg.contains('needs `nm`')).len == 1
	assert check_composed_unlowered(d).any(it.msg.contains('author [nm] requesters and each [[nm_bus]]\'s requesters'))
	// nm_wakes is read by the same rule
	assert nm_signals_issues(d, d.nodes[0], 'nm_wakes', NmSignals{ names: ['NmWoke'] })[0].msg.contains('nm_wakes needs `nm`')
	d.nodes[0].nm_wakes = NmSignals{
		bad: true
	}
	assert check_composed_unlowered(d).any(it.msg.contains('`nm_wakes` on a [[node]]') && it.msg.contains('author [nm] wakes and each [[nm_bus]]\'s wakes'))
}

fn test_nm_demand_is_a_signal_of_an_nm_member_built_here() {
	s := demand_system()
	assert nm_demand_issues(s, s.nodes[0]) == []
	assert !check_dissolved_nodes(s).any(it.msg.contains('nm_demand'))
	assert check_composed_unlowered(s).any(it.msg.contains('`nm_demand` on a [[node]] is lowered by sysgen'))
	mut d := demand_system()
	d.nodes[0].nm_demand = 'Rpm'
	assert nm_demand_issues(d, d.nodes[0])[0].msg.contains('is neither a CAN [[signal]] this node produces nor a node-internal signal its FB writes')
	// a node-internal signal its FB writes, and not one no FB writes
	d.nodes[0].view.local_signals << 'Rpm'
	assert nm_demand_issues(d, d.nodes[0])[0].msg.contains('is neither a CAN [[signal]]')
	d.nodes[0].view.fb_writes << 'Rpm'
	assert nm_demand_issues(d, d.nodes[0]) == []
	d = demand_system()
	d.nodes[0].has_nm_alloc = false
	assert nm_demand_issues(d, d.nodes[0])[0].msg.contains('needs `nm`')
	d = demand_system()
	d.buses[0].has_nm_cluster = false
	assert nm_demand_issues(d, d.nodes[0])[0].msg.contains('needs an NM cluster on bus "compute"')
	d = demand_system()
	d.nodes[0].has_built = true
	d.nodes[0].built = false
	assert nm_demand_issues(d, d.nodes[0])[0].msg.contains('built = false')
}
