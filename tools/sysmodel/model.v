// sysmodel — the SYSTEM view over a set of nodes (docs/multi-node.md). Where
// ecumodel validates one ecu.toml, sysmodel composes many: it parses a
// `system.toml` (buses + their DBCs, nodes and which buses each sits on, node
// identities, cross-bus routes), loads each node's ecu.toml, and extracts what
// the system-level checks need — per-bus producers/consumers and each node's
// identities. The checks themselves live in checks.v; syscheck is the CLI.
//
// The extraction is deliberately thin: a `[[signal]]` whose `to` is a bus is a
// producer on that bus, whose `from` is a bus is a consumer — the same
// endpoint model the single-node generator already uses (docs/multi-node.md
// "the transport ladder"). A node's local bus name is matched to a system bus
// by that bus's `interface` (the H735's `[bus.can0]` == system `[bus.can_net]`
// when can_net.interface == "can0").
@[has_globals]
module sysmodel

import os
import sync
import time
import rand
import toml
import comm.isotp
import tools.candb
import tools.ecumodel
import tools.doipcfg
import tools.cfgschema

// Bus — one CAN segment with its own contract. `name` is the system-scope key
// ([bus.can_net]); `interface` is the SocketCAN/driver name a node's ecu.toml
// spells locally ("can0"); `dbc` is that segment's frame contract.
pub struct Bus {
pub mut:
	name      string
	interface string
	// kind selects the CARRIER, and with it the frame contract: a CAN bus carries frames
	// described by a `dbc`; a someip bus carries a SERVICE's events/methods, so it has a
	// service id + version instead (docs/someip.md). Default 'can' — every existing
	// [bus.*] keeps its meaning without touching a single system.toml.
	kind      string = 'can'
	fd        bool
	bitrate   int
	dbc       string
	// someip only: the segment's network ("192.168.77.0/24"). Its members then give only their
	// `host` number and the address is derived (resolve_hosts), so the segment moves to another
	// network by this one value — or by BLOB_NET_SUBNET, without editing the file.
	subnet     string
	has_subnet bool
	// someip only: the service this endpoint offers. A signal on a someip bus rides an
	// EVENT of this service rather than a DBC frame; a method is a request/response.
	// has_service records PRESENCE, not a nonzero value: 0x0000 is a legal service id
	// (the per-node schema takes the full u16 range), so an omitted key is the error.
	service     u32
	has_service bool
	version     u32
	has_version bool
	// the declared values fit the WIRE widths: a SOME/IP header carries service as u16
	// and interface version as u8, so -1 / 0x10000 / 256 are not "large numbers", they
	// are impossible contracts. Recorded at parse (before the u32 cast wraps them).
	service_ok bool = true
	version_ok bool = true
	// ...and they must be INTEGERS. .i64() coerces a string to 0, which is a legal service
	// id and a legal interface version, so a type error would lower into an explicit numeric
	// 0 that the node gate cannot tell from a declared one (codex on #245 round 6).
	service_int bool = true
	version_int bool = true
	// the NM cluster on this bus (dissolution: the identity source the generator
	// stamps into each node's [nm]). peers = the alive-id range; the timings are
	// the shared sleep/wake config. 0/absent = the module defaults.
	nm_peers_lo      u32
	nm_peers_hi      u32
	has_nm_cluster   bool
	nm_msg_cycle_ms  int
	nm_timeout_ms    int
	nm_repeat_ms     int
	nm_wait_sleep_ms int
}

// Diag — a node's ISO-TP diagnostic/boot address pair (how the OTA master
// reaches this node's UDS session). 0 = unset. Stated as `req` / `rsp` (11-bit, or 29-bit with
// `ext`) or by normal fixed addressing (`sa` / `ta`, the 29-bit ids derived into req / rsp), read
// by ecumodel.diag_ids — the reader an [isotp] is read by, so the two agree on what an id is.
pub struct Diag {
pub mut:
	req u32
	rsp u32
	// the ids are 29-bit (`ext`, or normal fixed addressing); an id is its number AND its format
	ext   bool
	fixed bool // derived by normal fixed addressing
	// the functional id normal fixed addressing derives from `functional_ta`; 0 = none stated
	functional u32
	// normal fixed addressing's addresses as read: the node's, the tester's and the functional
	// target's (meaningful where `functional` is not 0) — what sysgen lowers into an [isotp]
	sa            u8
	ta            u8
	functional_ta u8
	errs          []string // what the reader refused (check_diag_shape reports it, REQ-TOPO-013)
	// its DoIP logical address behind a gateway that routes to it (REQ-NET-019): the address a
	// network tester names; the gateway forwards to req and listens on rsp
	logical     u32
	logical_raw i64
	has_logical bool
	logical_int bool = true
}

// Node — one ECU. `ecu` points at its authored ecu.toml (internals); `buses`
// names the system buses it sits on; the identities are allocated at system
// scope and cross-checked for collisions.
pub struct Node {
pub mut:
	name         string
	ecu          string // path to the node's ecu.toml, relative to system.toml
	buses        []string
	nm           u32  // NM node id allocated by system.toml (node id 0 is valid)
	has_nm_alloc bool // whether [[node]] declared `nm` at all (0 != absent)
	nm_alloc_ok  bool // whether the allocated `nm` is in loom2v's 0..255 range
	nm_demand    string // [nm] demand: the signal whose value requests the node's networks
	// [nm] and each [[nm_bus]]'s requesters and wakes: per NM cluster in nm_demand's bit order,
	// the node-internal signal that cluster's NM writes for its FBs
	nm_requesters NmSignals
	nm_wakes      NmSignals
	diag         Diag
	trace        int
	has_trace    bool // whether [[node]] declared `trace` (0 is a valid trace id)
	// `built = false`: a declaration only — this repository builds nothing for the node (a bench
	// tool blobly_net stands in for, a unit with a repository of its own); has_built: the key is
	// there at all; built_bad: authored as something other than a boolean
	built     bool = true
	has_built bool
	built_bad bool
	// A someip segment has no shared wire: every member answers at its OWN address, so the
	// endpoint is the NODE's identity, not the bus's (#245). `port` is where this node
	// listens; each member's peer is the other member's endpoint, which is what makes the
	// reciprocity check possible and what sysgen lowers into the node's [someip].
	endpoint     string // "192.168.0.51" — the address this node answers at
	port         u32
	port_raw     i64  // pre-narrowing, so an out-of-range port is rejected not truncated
	has_port     bool // an omitted port is diagnosed as omitted, not as a zero
	port_int     bool = true // ...and 30490.5 truncates to a legal, different port
	has_endpoint bool
	// the endpoint's subnet: its netmask and default gateway (none = absent: tools/netcfg's
	// defaults, a /24 whose .1 is the gateway), lowered beside the address; endpoint_not_str names
	// a key of the two authored as something other than a string
	endpoint_netmask ?string
	endpoint_gateway ?string
	endpoint_not_str []string
	// `host = 50`: the endpoint's address is that host of its segment's subnet (resolve_hosts
	// writes it into `endpoint`); `address` is the literal form. Exactly one is given.
	has_address  bool
	has_host     bool
	host_raw     i64
	host_int     bool = true
	// the netmask came from the segment's subnet, not from the node: it is lowered like an
	// authored one, but a host member is not refused for "configuring" it
	netmask_from_subnet bool
	// the endpoint's `someip` (none = absent). false: a plain IP HOST on its someip segment — an
	// address on the network that speaks no SOME/IP (system_full's OTA gateway); see ip_host.
	// someip_bad: authored as something other than a boolean.
	someip     ?bool
	someip_bad bool
	// `doip = { logical = 0x07A0 }`: the node's diagnostic server is reachable over DoIP
	// (ISO 13400) too, at its endpoint address. Lowered into the node's [doip] — the address is
	// the endpoint's, so a node has ONE network identity and it is declared here, not per node.
	has_doip            bool
	doip_logical        u32
	doip_logical_raw    i64
	has_doip_logical    bool
	doip_logical_int    bool = true
	doip_functional     u32
	doip_functional_raw i64
	has_doip_functional bool
	doip_functional_int bool = true
	doip_unknown        []string // keys of the doip table this schema does not know (typos)
	// ...and the entity's ISO 13400-2 transport policy (tools/doipcfg), lowered one-to-one into
	// [doip] under the same names; doip_not_int names every policy key authored as anything but
	// an integer (a list: anything but a list of integers)
	doip_policy  doipcfg.Policy
	doip_not_int []string
	// `doip.routes`: the nodes behind this gateway its DoIP routes diagnostics to (REQ-NET-019);
	// doip_routes_bad: authored, but not a list of names
	doip_routes     []string
	doip_routes_bad bool
	// --- extracted from the node's ecu.toml (filled by load_node) ---
	view NodeView
}

// IsotpConn — the node's [isotp] diagnostic connection: the local bus interface it
// rides and its on-wire rx/tx CAN ids (0 is a valid id loom2v emits as configured).
pub struct IsotpConn {
pub mut:
	iface         string
	rx_id         u32
	tx_id         u32
	functional_id u32 // 0 = none; a SHARED receive id (every server on the bus may listen)
	ext           bool // the ids are 29-bit ([isotp] ext, or normal fixed addressing)
	max_message   int // the longest diagnostic message either way ([isotp] max_message, 520 absent)
	tx_dl         int // the frame length it transmits with ([isotp] tx_dl, 8 absent)
	// the [isotp] states its addressing (ecumodel.states_ids); a dissolved node's that does not
	// takes its diag allocation's ids and format (`lowered`, load_nodes_partial), which sysgen
	// writes into the generated [isotp] (REQ-TOPO-014)
	ids_stated bool = true
	lowered    bool
	// what the [isotp] states beside an allocation it takes (ecumodel.states_ids counts neither):
	// its functional id, and its `ext` with the value read — check_diag_lowered holds them to the
	// allocation, and sysgen keeps them as authored
	functional_stated bool
	ext_stated        bool
	ext_authored      bool
}

// max_len: the connection's maximum message length — its [isotp] max_message, the default where
// none was read (a connection built in code)
pub fn (c IsotpConn) max_len() int {
	return if c.max_message > 0 { c.max_message } else { isotp.default_message }
}

// dl: the frame length the connection transmits with — its [isotp] tx_dl, 8 where none was read
// (a connection built in code); sysgen lowers it onto a gateway's route to the node
pub fn (c IsotpConn) dl() int {
	return if c.tx_dl > 0 { c.tx_dl } else { 8 }
}

// SysSignal — a cross-node signal declared ONCE at system scope (the full
// dissolution, docs/multi-node.md): its name, fields, the node that PRODUCES it,
// the bus it rides, and the AUTHORED DBC frame it maps to (no wire format is
// ever invented). The generator emits `to = <bus>` into the producer and
// `from = <bus>` into every node whose FB reads it.
pub struct SysSignal {
pub mut:
	name     string
	fields   map[string]string // field name -> type ("u16", …), the [[signal]].fields table
	producer string            // the node name that transmits it
	bus      string            // the system bus name it rides
	frame    string            // the authored DBC frame it maps to
	cycle_ms int               // the producer's tx cadence (0 = event/default)
	// PRESENCE, not value: on a someip bus any signal-level cadence is wrong (the event
	// transmits), and testing `> 0` let an explicit `cycle_ms = -1` through to be discarded
	// silently by a lowering that never emits the field (codex on #245).
	has_cycle_ms bool
	// the receive deadline at every reader, as authored: its presence, its value and whether it
	// is an integer (sysmodel checks it before sysgen lowers `rx_timeout_ms`)
	has_rx_timeout  bool
	rx_timeout_raw  i64
	rx_timeout_int  bool = true
	rx_timeout_text string // as authored, for a refusal of a value that is not an integer
	rx_timeout_ms   int
}

// SysFrame — a PDU the SYSTEM owns. On a CAN bus the layout comes from the DBC, so a signal
// only names its frame; a someip bus has no DBC, so the event's id, its signal set, its tx mode
// and its E2E trailer are declared here and lowered into each member (#245).
pub struct SysFrame {
pub mut:
	name         string
	bus          string
	id           u32
	has_id       bool
	signals      []string
	group        string // the multicast group it is sent to, "address:port"; '' = to its one receiver
	has_group    bool
	tx_mode      string // 'cyclic' | 'event' | '' (unset -> the producer's default)
	cycle_ms     int
	min_delay_ms int
	// PRESENCE of the tx table and its keys: `tx = { cycle_ms = 300 }` is valid shorthand, so
	// "no mode" does not mean "no tx", and a supplied 0 is a value to reject downstream rather
	// than a key to drop.
	has_tx           bool
	// ...and `tx` must actually be a TABLE. as_map() answers an empty map for a scalar or an
	// array, so `tx = "cyclic"` sets has_tx with nothing in it and lowers as `tx = { }` — which
	// the node gate reads as its DEFAULT cyclic mode at 100 ms, a cadence nobody authored.
	tx_is_table      bool = true
	has_cycle_ms     bool
	has_min_delay_ms bool
	has_e2e      bool
	e2e_data_id  u32
	e2e_counter  int
	e2e_crc      int
	// LOWERING IS RE-SERIALIZATION: whatever this parser normalizes away is a wire contract the
	// system declared and the target never sees. So the RAW values are kept for the range
	// checks (u32() truncation turned an id of 0x100008001 into a legal-looking 0x8001), and so
	// is key PRESENCE, because a defaulted 0 is indistinguishable from a declared one once
	// written out (codex on #245).
	id_raw           i64
	id_int           bool = true
	cycle_ms_raw     i64
	min_delay_ms_raw i64
	// ...and they must be INTEGERS. .i64() drops the type AND the fraction: 300.5 becomes an
	// in-range 300, which someip_frame_lines then writes as an integer, so ecumodel's own
	// `!is i64` check sees nothing wrong and the cadence silently differs from the authored one.
	cycle_ms_int     bool = true
	min_delay_ms_int bool = true
	e2e_data_id_raw  i64
	e2e_counter_raw  i64
	e2e_crc_raw      i64
	e2e_counter_int  bool = true
	e2e_crc_int      bool = true
	// e2e.timeout_ms: the RECEIVER's sender-loss timeout (REQ-E2E-002), lowered to the receiving
	// node only — the producer's own E2E has no use for it
	has_e2e_timeout bool
	e2e_timeout_raw i64
	e2e_timeout_int bool = true
	has_e2e_data_id bool
	e2e_data_id_int bool // the authored value was actually an integer, not a coerced string
	unknown_keys    []string
}

// Route — a cross-bus forward on a gateway node. Exactly one of `frame`
// (raw-PDU, 1:1) or `signal` (decode-re-encode across differing DBCs) is set.
pub struct Route {
pub mut:
	gateway string
	frame   string
	signal  string
	from    string // source bus name
	to      string // dest bus name
}

// AuthoredRoute — a [[doip.route]] a composed system's gateway authors itself (a dissolved
// system's are lowered from its doip `routes`): the system reads which node it names, the
// address a tester names it by, the gateway's bus it is on and the ids it sends and listens on
// (REQ-NET-019, check_route_ids).
pub struct AuthoredRoute {
pub:
	node        string
	bus         string // the gateway's own name for the bus
	tx_id       u32
	rx_id       u32
	ext         bool // the ids are 29-bit (the node's format, REQ-NET-021)
	logical     u32
	has_logical bool // an integer `logical` was given (loom2v refuses the rest)
	max_message int  // the longest request the gateway forwards to it (520 absent)
	tx_dl       int  // the frame length the gateway sends to it with (8 absent)
}

// max_len: the longest request the route forwards — its max_message, the default where none was
// read (a route built in code)
pub fn (r AuthoredRoute) max_len() int {
	return if r.max_message > 0 { r.max_message } else { isotp.default_message }
}

// dl: the frame length the route sends with — its tx_dl, 8 where none was read (a route built in
// code)
pub fn (r AuthoredRoute) dl() int {
	return if r.tx_dl > 0 { r.tx_dl } else { 8 }
}

// NodeView — the system-relevant slice of a node's ecu.toml: what it produces
// and consumes on each bus (by the node's LOCAL bus interface name), plus its
// NM cluster range. Keyed by the node's local bus name (== a system bus
// interface).
pub struct NodeView {
pub mut:
	// interface -> signal names the node transmits on / receives from that bus
	produces map[string][]string
	consumes map[string][]string
	// interface -> frame names the node transmits on that bus (for frame routes
	// / frame-level single-writer)
	tx_frames   map[string][]string
	nm_node     u32  // the node's own [nm] node id (checked against system.toml's)
	has_nm_node bool // whether [nm].node was declared (node id 0 is valid, 0..255)
	nm_node_ok  bool // whether [nm].node is in loom2v's 0..255 range
	alive       u32  // the node's [nm] alive id (the on-wire id, within peers)
	has_alive   bool // whether [nm].alive was declared (alive = 0 is a valid CAN id)
	// alive resolved from a NAMED DBC binding (a DBC message deliberately IS the
	// alive frame). Only THEN is that message exempt from the application-frame-in-
	// NM-range check — a numeric alive id does not make a same-id app frame legal.
	alive_from_binding bool
	peers_lo           u32
	peers_hi           u32
	has_nm             bool   // an [nm] table is present
	nm_enabled         bool   // [nm].enabled (default true) — false = a non-participant node
	nm_bus             string // the bus this node runs NM on (nm.bus, else the telemetry bus)
	alive_binding      string // [nm].alive when it is a DBC message NAME (not a numeric id)
	is_threadx         bool   // [target].kind == "threadx" (loom2v generates NM only then)
	is_baremetal       bool   // [target].kind == "baremetal" (loom2v rejects bus signals there)
	// loom2v emits the comm thread (and, only inside it, the NM state machine, the
	// threadx trace module, and the shell) when the threadx target has a BRIDGE —
	// >=1 external bus signal or an ISO-TP connection (comm_thread_on). A bridgeless
	// threadx node builds WITHOUT any of those frames on the wire.
	comm_thread_on bool
	has_telemetry  bool   // a [telemetry] block with a bus (loom2v requires it for threadx)
	telem_bus      string // [telemetry].bus resolved to its interface
	// [someip] — the node's SOME/IP ENDPOINT: `bus` names one of its local [bus.*]
	// tables (whose interface is this node's OWN address) and service/version are the
	// contract it offers on it. A someip system bus is joined by NAMING it (explicit
	// membership, see check_someip_membership), so this endpoint is what that claim
	// resolves to — the local side of a bus whose interface deliberately differs.
	has_someip     bool
	someip_iface   string // [someip].bus resolved to its interface (this node's address)
	someip_service u32
	someip_version u32
	// the STATIC peer this endpoint talks to: the generated bridge sends only TO it and
	// accepts only FROM it (there is no service discovery), so two members of a bus are
	// connected only if they point at each other — a shared bus name does not connect them.
	someip_peer string // [someip].peer, "<address>:<port>"
	someip_port int    // [someip].port — the port THIS endpoint listens on
	has_doip    bool   // an authored [doip] — the system owns it in the dissolution model
	doip_routes []AuthoredRoute // ... and its [[doip.route]]
	// ... and its logical_address, when an integer: an entity's address is vehicle-wide unique,
	// against the routed nodes' too (REQ-TOPO-002)
	doip_logical     u32
	has_doip_logical bool
	// the node's [uds] as the network-reachability rule reads it (doipcfg.service_refusals /
	// bench_key_refusal): a `services` table declared, its rows, and the 0x27 key it names
	uds_table        bool
	uds_rows         []doipcfg.ServiceRow
	did_writes       []doipcfg.DidWrite // [[did]] write sides, for REQ-NET-012 at the system gate
	uds_security_key string
	// an [uds] auth_keys entry names "reference", the dev tester key (a 0x29 node's bench key)
	uds_auth_reference bool
	// [boot] (the programming handoff) and its "0x10 02" row's level, for the same rule
	boot                 bool
	uds_handoff_security i64
	// an authored eth [[frame]] naming its OWN `peer` or `group`: the composed model checks
	// reciprocity on [someip].peer alone, so where one event goes is the dissolution's to lower, not
	// a node's to author
	frame_peer bool
	// the bus [shell] rides (a LOCAL key, "eth0" for an RPC shell on a someip member) — its own, or
	// [telemetry].bus inherited, by ecumodel.module_bus, the rule loom2v emits it by
	shell_bus string
	// the on-wire id each signal rides, keyed "<iface>|<signal>". On a someip endpoint
	// that id IS the EVENT the receive bridge dispatches on, so two members can agree on
	// a signal NAME and still never talk (docs/someip.md).
	sig_frame_id map[string]u32
	// the PAYLOAD contract each signal rides, same key. The generator derives the wire
	// layout from these inputs, so two ends that agree on them derive the SAME layout —
	// comparing the inputs is exact without duplicating the packing rules here.
	//   sig_fields:  the signal's fields, "name:type,..." SORTED BY NAME (the order the
	//                generator packs them in — TOML table order is not data)
	//   sig_payload: the frame's own contract — its signal list (order = packing order)
	//                and E2E parameters. The frame NAME is deliberately excluded: it is
	//                node-local, and two peers may spell it differently on one wire.
	sig_fields  map[string]string
	sig_payload map[string]string
	// the telemetry frames the threadx comm thread transmits on the telemetry bus
	// (CpuLoad + its detail). REAL tx ids: unique across nodes, not colliding with
	// an application frame or the NM range (REQ-TOPO-002). CpuLoad is always sent
	// (effective id, 0 if omitted); the detail only when detail_id != 0.
	telem_id        u32
	telem_detail_id u32
	// per local-bus-interface FD flag: loom2v's threadx FDCAN backend is
	// classic-only, so a threadx node on an fd = true telemetry bus can't build.
	local_bus_fd map[string]bool
	// [trace]: a threadx node streams the raw exec-hook trace as ONE frame per
	// record (record_id, default 0x7e5) on the telemetry channel — a REAL tx frame
	// that must not collide with telemetry/application/NM ids (REQ-TOPO-002). (The
	// cmd/rsp/dump_fc protocol is host-only, not emitted on the threadx target.)
	trace_on          bool
	trace_bus         string // [trace].bus resolved to its interface (else the telemetry bus)
	trace_level       string // [trace].level (parse_trace's default "thread+fb")
	trace_push_ms_set bool   // [trace].push_ms present (the bare-metal superloop refuses it)
	trace_record_id   u32
	trace_record_name string // a DBC message NAME binding (resolved against the bus DBC)
	trace_rsp_id      u32    // the TraceModule also transmits command RESPONSES (default 0x7e3)
	trace_rsp_name    string
	// trace RECEIVE endpoints: the module reacts to cmd (0x7e2) and dump_fc (0x7e6),
	// so another node transmitting at those ids would drive its trace state. These
	// ids are RESERVED on the trace bus (a tx frame colliding with them is a bug).
	trace_cmd_id        u32
	trace_cmd_name      string
	trace_dump_fc_id    u32
	trace_dump_fc_name  string
	trace_dump_fc_bound bool // dump_fc reserves a RX id ONLY when explicitly bound
	// [isotp] diagnostic connection: their rx_id/tx_id are on-wire diagnostic CAN
	// ids (0 is valid — loom2v emits them as configured), reserved on the isotp bus.
	has_isotp   bool
	isotp_conns []IsotpConn
	// [shell]: a threadx node transmits shell.out responses (default 0x7f1) on the
	// comm channel — a REAL tx frame that must not collide with other bus ids.
	shell_on       bool
	shell_out_id   u32
	shell_out_name string // a DBC message NAME binding (resolved against the bus DBC)
	// shell RECEIVE endpoints: command lines on shell.in (default 0x7f0) and ISO-TP
	// flow control on shell.fc (default 0x7f2) — RESERVED rx ids on the comm bus.
	shell_in_id   u32
	shell_in_name string
	shell_fc_id   u32
	shell_fc_name string
	// number of [[partition]] blocks: loom2v generates the host trace module only
	// for the SINGLE-partition host shape (trace_host), so a multi-partition host
	// node emits no trace frames.
	partition_count int
	has_service     bool // a [[service]]: loom2v's host trace runners refuse the shape
	// a node-local [[route]]: loom2v's trace_host also requires routes.len == 0, so
	// a routed host node builds WITHOUT trace (its trace frames are not on the wire).
	has_route bool
	// NM timing presence: loom2v applies its default only when the KEY is ABSENT,
	// so an explicit 0 must be preserved (not normalized to the default).
	nm_has_msg_cycle  bool
	nm_has_timeout    bool
	nm_has_repeat     bool
	nm_has_wait_sleep bool
	// the node's FULL per-node gate result (tools/ecucheck: unknown keys, wrong
	// types, structural rules) — a system can't be clean if a node can't build.
	config_errors []string
	// NM sleep/wake timing (0 = defaulted/unset). The cluster must agree on
	// these or its state machines transition at incompatible times (REQ-TOPO-004).
	nm_msg_cycle_ms  int
	nm_timeout_ms    int
	nm_repeat_ms     int
	nm_wait_sleep_ms int
	local_buses      []string // the [bus.X] names declared in the node's ecu.toml
	// --- DISSOLUTION model (docs/multi-node.md P1b): a partial node authors only
	// its internals; the generator derives wiring from these + system.toml. ---
	// FB intent: the signal names this node's handlers read / write, by name.
	fb_reads  []string
	fb_writes []string
	// signal name -> the distinct partitions whose FBs read it (a cross-node RX
	// signal read from >1 partition = concurrent readers of one SPSC IOC channel).
	read_partitions map[string][]string
	// partitions built as their OWN image (`image = ...` or `external = true`): a satellite core.
	// Every other partition of the node is the owner image.
	image_partitions map[string]bool
	// a dissolved partial is INTERNALS-ONLY for BUS wiring: it must declare no
	// bus-endpoint [[signal]], no [[frame]], no [[route]] (the system owns those).
	// NODE-LOCAL signals — an io point or a node-internal cross-partition signal,
	// whose endpoints are "io" or the node's own partitions, never a bus — ARE the
	// node's application and stay authored (docs/multi-node.md: a gpio/adc/pwm node).
	authored_signals bool     // a [[signal]] with a BUS endpoint (forbidden)
	local_signals    []string // node-local signal names (io / cross-partition) — allowed
	params           []string // [[param]] names: node-local INPUTS an FB reads (docs/diagnostics.md §3.4)
	// each [[routine]]'s `<Name>Request` (an FB only reads it) and `<Name>Result` (its FB only
	// writes it) — the node's own (docs/diagnostics.md §3.1) — and why its FB wiring cannot be
	// generated (ecumodel.routine_use_refusal, the rule loom2v refuses by)
	routine_requests []string
	routine_results  []string
	routine_errors   []string
	authored_frames  bool
	authored_routes  bool
	authored_nm_bus  bool // an [[nm_bus]]: sysgen writes a gateway's from its system memberships
}

// System — the whole parsed system.toml plus each node's loaded view.
pub struct System {
pub mut:
	buses        []Bus
	nodes        []Node
	signals      []SysSignal // cross-node signals declared at system scope (dissolution)
	frames       []SysFrame  // system-owned PDUs — someip events, whose layout has no DBC
	routes       []Route
	unknown_keys []string // top-level sections that aren't part of the schema (typos)
	// keys of a [bus.*], [bus.*.nm], [[signal]], [[node]] (endpoint, diag) or [[route]] that the
	// schema does not name, each as `<where>: unknown key "<k>" (allowed: …)` — a typo there was
	// read as the key's absence (a `producr` meant no producer, an `interfce` no channel)
	unknown_nested []string
	dir          string   // directory of system.toml (node/dbc paths resolve against it)
	// BLOB_NET_SUBNET as parse_system read it ('' = unset): it replaces the one segment
	// `subnet`, so a bench moves the system onto its own network without editing system.toml
	subnet_override string
	subnet_applied  bool // ...and a segment declared a subnet for it to replace
	// what resolve_hosts could not resolve, reported by check_subnets
	subnet_errs []string
}

// signal_by_name returns the system signal with the given name, or none.
pub fn (s System) signal_by_name(name string) ?SysSignal {
	for sig in s.signals {
		if sig.name == name {
			return sig
		}
	}
	return none
}

fn m_str(m map[string]toml.Any, key string) string {
	return (m[key] or { toml.Any('') }).string()
}

fn m_int(m map[string]toml.Any, key string) int {
	return int((m[key] or { toml.Any(0) }).int())
}

fn m_u32(m map[string]toml.Any, key string) u32 {
	return u32((m[key] or { toml.Any(0) }).int())
}

// as_top_array: a top-level `[[section]]`'s entries, refusing the single-bracket form.
//
// `.array()` answers an EMPTY array for anything that is not one, so `[frame]` written instead
// of `[[frame]]` silently discards the whole section — and if the rest of the system is composed,
// syscheck then reports OK on a system whose event contract was never checked. `[signal]` would
// drop every signal the same way. This repo has already lost a requirement to the identical trap
// ([[requirement]] vs [[req]], silently ignored until the count was noticed), so it is refused
// here rather than tolerated (codex on #279).
fn as_top_array(v toml.Any, key string) ![]toml.Any {
	if v !is []toml.Any {
		return error('`${key}` must be written as [[${key}]] (an array of tables) — a single [${key}] table is silently ignored, so every entry in it would vanish')
	}
	return v.array()
}

// m_is_int: was this key authored as an INTEGER?
//
// Every narrowing helper above destroys evidence. `.int()`/`.i64()` truncate a float and coerce
// a string, and what comes out is always a LEGAL value of the field — 300.5 becomes a valid
// cadence, "wrong" becomes the valid identity 0, 32769.5 becomes the valid event id 0x8001. The
// lowering then re-serialises that as an integer, so the node gate's own `!is i64` check sees
// nothing wrong: the evidence only exists HERE. An absent key is not an error of this kind, so
// it answers true and presence is tracked separately.
//
// Adding a numeric field without calling this is the recurring defect on #245: it took three
// review rounds and nine fields, one at a time. someip_test.v'"'"'s comptime test over SysFrame is
// the guard — a new `*_raw` field with no `*_int` sibling fails the build.
fn m_is_int(m map[string]toml.Any, key string) bool {
	v := m[key] or { return true }
	return v is i64
}

fn m_bool(m map[string]toml.Any, key string) bool {
	return (m[key] or { toml.Any(false) }).bool()
}

// binding_id reads a comm-module endpoint binding (trace record/rsp, shell out):
// a numeric CAN id, a DBC message NAME (resolved later against the bus DBC), or
// absent (the module default). Returns (id, name) — name empty unless a binding.
fn binding_id(m map[string]toml.Any, key string, def u32) (u32, string) {
	if v := m[key] {
		if v is string {
			return def, v
		}
		return u32(v.int()), ''
	}
	return def, ''
}

// snake mirrors loom2v's snake() (tools/loom2v/gen.v): CamelCase -> snake_case, so
// a named endpoint binding resolves the same way the generator does (record =
// "trace_record" matches a DBC message "TraceRecord").
fn snake(name string) string {
	return ecumodel.snake_name(name) // THE rule: generators must agree byte-for-byte
}

// parse_system reads a system.toml into a System (nodes not yet loaded — call
// load_nodes for that). Returns an error only on a malformed/absent file; a
// structurally-wrong-but-parseable system is caught by the checks, not here.
pub fn parse_system(path string) !System {
	doc := toml.parse_file(path) or { return error('sysmodel: parse ${path}: ${err}') }
	mut sys := System{
		dir: os.dir(path)
	}
	// flag unknown top-level sections (a misspelled [[nodes]] would otherwise
	// parse to zero nodes and pass silently). `signal` is the dissolution's
	// system-scope signal section (forward-compatible with the composed model).
	// 'frame' is the system-owned PDU section: a someip event's id, signal set, tx mode and
	// E2E trailer, which have no DBC to come from (#245).
	sys.unknown_keys = cfgschema.system.unknown(doc.to_any().as_map(), 'sys_top')
	// [bus.<name>] — a table of tables keyed by name
	if bv := doc.value_opt('bus') {
		for name, cfg in bv.as_map() {
			m := cfg.as_map()
			sys.note_unknown(m, 'sys_bus', 'bus "${name}"')
			kind := if k := m['kind'] { k.string() } else { 'can' }
			svc_raw := if v := m['service'] { v.i64() } else { i64(0) }
			ver_raw := if v := m['version'] { v.i64() } else { i64(0) }
			mut bus := Bus{
				name:      name
				interface: m_str(m, 'interface')
				kind:      if kind == '' { 'can' } else { kind }
				fd:        m_bool(m, 'fd')
				bitrate:   m_int(m, 'bitrate')
				dbc:       m_str(m, 'dbc')
				subnet:     m_str(m, 'subnet')
				has_subnet: 'subnet' in m
				service:     u32(m_int(m, 'service'))
				has_service: 'service' in m
				service_ok:  cfgschema.system.key('sys_bus', 'service').in_range(svc_raw)
				service_int: m_is_int(m, 'service')
				version:     u32(m_int(m, 'version'))
				has_version: 'version' in m
				version_ok:  cfgschema.system.key('sys_bus', 'version').in_range(ver_raw)
				version_int: m_is_int(m, 'version')
			}
			// [bus.<name>.nm] — the dissolution NM cluster (peers range + timings)
			if nmv := m['nm'] {
				nm := nmv.as_map()
				sys.note_unknown(nm, 'sys_bus_nm', 'bus "${name}" nm')
				bus.has_nm_cluster = true
				bus.nm_msg_cycle_ms = m_int(nm, 'msg_cycle_ms')
				bus.nm_timeout_ms = m_int(nm, 'timeout_ms')
				bus.nm_repeat_ms = m_int(nm, 'repeat_ms')
				bus.nm_wait_sleep_ms = m_int(nm, 'wait_sleep_ms')
				peers := (nm['peers'] or { toml.Any([]toml.Any{}) }).array()
				if peers.len == 2 {
					bus.nm_peers_lo = u32(peers[0].int())
					bus.nm_peers_hi = u32(peers[1].int())
				}
			}
			sys.buses << bus
		}
	}
	// [[signal]] — cross-node signals declared once at system scope (dissolution)
	if sv := doc.value_opt('signal') {
		for sg in as_top_array(sv, 'signal')! {
			m := sg.as_map()
			sys.note_unknown(m, 'sys_signal', 'signal "${m_str(m, 'name')}"')
			mut sig := SysSignal{
				name:     m_str(m, 'name')
				producer: m_str(m, 'producer')
				bus:      m_str(m, 'bus')
				frame:    m_str(m, 'frame')
				cycle_ms:     m_int(m, 'cycle_ms')
				has_cycle_ms: 'cycle_ms' in m
			}
			if 'rx_timeout_ms' in m {
				sig.has_rx_timeout = true
				sig.rx_timeout_raw = (m['rx_timeout_ms'] or { toml.Any(0) }).i64()
				sig.rx_timeout_int = m_is_int(m, 'rx_timeout_ms')
				sig.rx_timeout_text = (m['rx_timeout_ms'] or { toml.Any(0) }).string()
				sig.rx_timeout_ms = m_int(m, 'rx_timeout_ms')
			}
			if fm := m['fields'] {
				for fname, ftype in fm.as_map() {
					sig.fields[fname] = ftype.string()
				}
			}
			sys.signals << sig
		}
	}
	// [[node]]
	if nv := doc.value_opt('node') {
		for n in as_top_array(nv, 'node')! {
			m := n.as_map()
			where := 'node "${m_str(m, 'name')}"'
			sys.note_unknown(m, 'sys_node', where)
			nm_raw := (m['nm'] or { toml.Any(0) }).int() // signed, to range-check
			mut node := Node{
				name:         m_str(m, 'name')
				ecu:          m_str(m, 'ecu')
				nm:           u32(nm_raw)
				has_nm_alloc: 'nm' in m
				has_trace:    'trace' in m
				nm_alloc_ok:  cfgschema.system.key('sys_node', 'nm').in_range(nm_raw)
				nm_demand:    m_str(m, 'nm_demand')
				trace:        m_int(m, 'trace')
			}
			if bv := m['built'] {
				node.has_built = true
				if bv is bool {
					node.built = bv
				} else {
					node.built_bad = true
				}
			}
			if ev := m['endpoint'] {
				em := ev.as_map()
				sys.note_unknown(em, 'sys_endpoint', '${where} endpoint')
				node.endpoint = m_str(em, 'address')
				node.has_address = 'address' in em
				node.has_host = 'host' in em
				node.host_raw = (em['host'] or { toml.Any(0) }).i64()
				node.host_int = m_is_int(em, 'host')
				node.port = m_u32(em, 'port')
				node.port_raw = (em['port'] or { toml.Any(0) }).i64()
				node.has_port = 'port' in em
				node.port_int = m_is_int(em, 'port')
				node.has_endpoint = true
				if sv := em['someip'] {
					if sv is bool {
						node.someip = sv
					} else {
						node.someip_bad = true
					}
				}
				for key in ['netmask', 'gateway'] {
					if v := em[key] {
						if v !is string {
							node.endpoint_not_str << key
						} else if key == 'netmask' {
							node.endpoint_netmask = v.string()
						} else {
							node.endpoint_gateway = v.string()
						}
					}
				}
			}
			if dv := m['doip'] {
				dm := dv.as_map()
				node.has_doip = true
				node.has_doip_logical = 'logical' in dm
				node.doip_logical = m_u32(dm, 'logical')
				node.doip_logical_raw = (dm['logical'] or { toml.Any(0) }).i64()
				node.doip_logical_int = m_is_int(dm, 'logical')
				node.has_doip_functional = 'functional' in dm
				node.doip_functional = m_u32(dm, 'functional')
				node.doip_functional_raw = (dm['functional'] or { toml.Any(0) }).i64()
				node.doip_functional_int = m_is_int(dm, 'functional')
				node.doip_policy, node.doip_not_int = doipcfg.parse(dm)
				node.doip_unknown = cfgschema.system.unknown(dm, 'sys_doip')
				if rv := dm['routes'] {
					names := rv.array()
					if rv is []toml.Any && names.all(it is string) {
						node.doip_routes = names.map(it.string())
					} else {
						node.doip_routes_bad = true
					}
				}
			}
			for b in (m['buses'] or { toml.Any([]toml.Any{}) }).array() {
				node.buses << b.string()
			}
			node.nm_requesters = nm_signals_of(m, 'nm_requesters')
			node.nm_wakes = nm_signals_of(m, 'nm_wakes')
			if dm := m['diag'] {
				d := dm.as_map()
				sys.note_unknown(d, 'sys_diag', '${where} diag')
				// req / rsp, or normal fixed addressing's derived ids: every `req == 0 && rsp == 0`
				// test below still reads "no allocation"
				ids, id_errs := ecumodel.diag_ids(cfgschema.system, ecumodel.diag_keys, d,
					'${where} diag')
				node.diag = Diag{
					req:         ids.rx
					rsp:         ids.tx
					ext:         ids.ext
					fixed:       ids.fixed
					functional:  ids.functional
					sa:          ids.sa
					ta:          ids.ta
					functional_ta: ids.functional_ta
					errs:        id_errs
					logical:     m_u32(d, 'logical')
					logical_raw: (d['logical'] or { toml.Any(0) }).i64()
					has_logical: 'logical' in d
					logical_int: m_is_int(d, 'logical')
				}
			}
			sys.nodes << node
		}
	}
	// [[route]]
	if fv := doc.value_opt('frame') {
		for f in as_top_array(fv, 'frame')! {
			m := f.as_map()
			mut fr := SysFrame{
				name:   m_str(m, 'name')
				bus:    m_str(m, 'bus')
				id:     m_u32(m, 'id')
				id_raw: (m['id'] or { toml.Any(0) }).i64()
				id_int: m_is_int(m, 'id')
				has_id: 'id' in m
				group:  m_str(m, 'group')
				has_group: 'group' in m
			}
			// A typo is DISCARDED by a parser that copies only what it recognises — `e2ee`
			// would silently mean "no E2E", and the generated file no longer carries the
			// misspelling for ecucheck to reject. Record them instead.
			fr.unknown_keys << cfgschema.system.unknown(m, 'sys_frame')
			if tv := m['tx'] {
				fr.unknown_keys << cfgschema.system.unknown(tv.as_map(), 'sys_frame_tx').map('tx.${it}')
			}
			if ev := m['e2e'] {
				fr.unknown_keys << cfgschema.system.unknown(ev.as_map(), 'sys_frame_e2e').map('e2e.${it}')
			}
			for sg in (m['signals'] or { toml.Any([]toml.Any{}) }).array() {
				fr.signals << sg.string()
			}
			if tv := m['tx'] {
				tm := tv.as_map()
				fr.has_tx = true
				fr.tx_is_table = tv is map[string]toml.Any
				fr.tx_mode = m_str(tm, 'mode')
				fr.cycle_ms = m_int(tm, 'cycle_ms')
				fr.min_delay_ms = m_int(tm, 'min_delay_ms')
				fr.has_cycle_ms = 'cycle_ms' in tm
				fr.has_min_delay_ms = 'min_delay_ms' in tm
				fr.cycle_ms_raw = (tm['cycle_ms'] or { toml.Any(0) }).i64()
				fr.min_delay_ms_raw = (tm['min_delay_ms'] or { toml.Any(0) }).i64()
				fr.cycle_ms_int = m_is_int(tm, 'cycle_ms')
				fr.min_delay_ms_int = m_is_int(tm, 'min_delay_ms')
			}
			if ev := m['e2e'] {
				em := ev.as_map()
				fr.has_e2e = true
				fr.e2e_data_id = m_u32(em, 'data_id')
				fr.e2e_data_id_raw = (em['data_id'] or { toml.Any(0) }).i64()
				fr.has_e2e_data_id = 'data_id' in em
				fr.e2e_data_id_int = m_is_int(em, 'data_id')
				fr.e2e_counter = m_int(em, 'counter_pos')
				fr.e2e_crc = m_int(em, 'crc_pos')
				fr.e2e_counter_int = m_is_int(em, 'counter_pos')
				fr.e2e_crc_int = m_is_int(em, 'crc_pos')
				fr.e2e_counter_raw = (em['counter_pos'] or { toml.Any(0) }).i64()
				fr.e2e_crc_raw = (em['crc_pos'] or { toml.Any(0) }).i64()
				fr.has_e2e_timeout = 'timeout_ms' in em
				fr.e2e_timeout_raw = (em['timeout_ms'] or { toml.Any(0) }).i64()
				fr.e2e_timeout_int = !fr.has_e2e_timeout || m_is_int(em, 'timeout_ms')
			}
			sys.frames << fr
		}
	}
	if rv := doc.value_opt('route') {
		for r in as_top_array(rv, 'route')! {
			m := r.as_map()
			sys.note_unknown(m, 'sys_route', 'route')
			sys.routes << Route{
				gateway: m_str(m, 'gateway')
				frame:   m_str(m, 'frame')
				signal:  m_str(m, 'signal')
				from:    m_str(m, 'from')
				to:      m_str(m, 'to')
			}
		}
	}
	sys.resolve_hosts(os.getenv(subnet_env))
	return sys
}

// note_unknown records every key of `m` that the schema's table `ctx` does not name
fn (mut s System) note_unknown(m map[string]toml.Any, ctx string, where string) {
	names := cfgschema.system.table(ctx).names()
	for k in cfgschema.system.unknown(m, ctx) {
		s.unknown_nested << '${where}: unknown key "${k}" (allowed: ${names.join(', ')})'
	}
}

// node_by_name returns the node with the given name, or none.
pub fn (s System) node_by_name(name string) ?Node {
	for n in s.nodes {
		if n.name == name {
			return n
		}
	}
	return none
}

// local_can_iface: the name a node's generated config gives system bus `bus` — a node on one bus
// sees it as can0 (its only controller), a node on several by the bus's interface. The one rule
// sysgen generates by and the route checks resolve a node's [isotp] bus with.
pub fn local_can_iface(node Node, bus Bus) string {
	return if node.buses.len == 1 { 'can0' } else { bus.interface }
}

// diag_bus: the CAN bus a node's diagnostic server ([isotp]) is on — its only CAN bus, or the one
// its [isotp] interface names; none when that cannot be told
pub fn (s System) diag_bus(n Node) ?Bus {
	mut cans := []Bus{}
	for b in n.buses {
		bus := s.bus_by_name(b) or { continue }
		if bus.kind == 'can' {
			cans << bus
		}
	}
	if n.view.isotp_conns.len == 0 {
		return if cans.len == 1 { cans[0] } else { none }
	}
	iface := n.view.isotp_conns[0].iface
	for bus in cans {
		if local_can_iface(n, bus) == iface {
			return bus
		}
	}
	return none
}

// routed_bus: the CAN bus a DoIP gateway reaches a routed node on (REQ-NET-019) — the bus the
// node's diagnostic server is on, when the gateway sits on it too; none otherwise
pub fn (s System) routed_bus(gw Node, target Node) ?Bus {
	bus := s.diag_bus(target) or { return none }
	return if bus.name in gw.buses { bus } else { none }
}

// bus_by_name returns the Bus with the given system name, or none.
pub fn (s System) bus_by_name(name string) ?Bus {
	for b in s.buses {
		if b.name == name {
			return b
		}
	}
	return none
}

// bus_by_interface returns the Bus with the given interface (== a node's local
// bus name), or none. Interfaces are unique (check_topology_wellformed enforces
// it) so the first match is unambiguous.
pub fn (s System) bus_by_interface(iface string) ?Bus {
	for b in s.buses {
		if b.interface == iface {
			return b
		}
	}
	return none
}

// load_nodes fills each node's NodeView from its ecu.toml. Returns the list of
// nodes it could NOT load (missing/malformed ecu.toml) as error strings, so the
// caller reports them without aborting the rest of the system view.
pub fn (mut s System) load_nodes() []string {
	mut errs := []string{}
	mut dbc_cache := map[string]candb.Database{}
	for i in 0 .. s.nodes.len {
		// node paths resolve against system.toml's dir, unless already absolute
		path := if os.is_abs_path(s.nodes[i].ecu) {
			s.nodes[i].ecu
		} else {
			os.join_path(s.dir, s.nodes[i].ecu)
		}
		view := load_node(path) or {
			errs << 'node "${s.nodes[i].name}": ${err}'
			continue
		}
		s.nodes[i].view = view
		// resolve a NAMED [nm].alive binding to its numeric on-wire id via the
		// node's NM-bus DBC, so it flows through the SAME numeric alive-uniqueness
		// check — a name and a literal that hit the same CAN id are a collision the
		// separate name/number maps would miss (REQ-TOPO-002). On success the
		// binding is cleared; if it can't be resolved it stays for the name-level
		// fallback check (two nodes naming the same message collide even undecoded).
		// Only for an ACTIVE NM node: loom2v's parse_nm returns early for enabled =
		// false (and a non-threadx node emits no NM), so an inactive [nm] has no live
		// alive id to resolve — requiring a DBC there would reject a buildable node.
		if s.nodes[i].view.alive_binding != '' && s.nodes[i].view.nm_enabled {
			name := s.nodes[i].view.alive_binding
			// a named alive binding MUST resolve to a numeric CAN id (loom2v does),
			// or its collision + in-range checks are silently skipped. An NM bus with
			// no DBC (or no matching system bus) cannot resolve it — that is a config
			// error, not a clean fall-through (REQ-TOPO-004).
			// the NM bus by the rule every frame of the node is placed by (node_can_bus)
			b := node_can_bus(s, s.nodes[i], s.nodes[i].view.nm_bus) or {
				errs << 'node "${s.nodes[i].name}": [nm].alive names "${name}" but its NM bus "${s.nodes[i].view.nm_bus}" maps to no system bus with a DBC to resolve it'
				continue
			}
			if b.dbc == '' {
				errs << 'node "${s.nodes[i].name}": [nm].alive names "${name}" but its NM bus "${b.name}" has no `dbc` to resolve the name to a CAN id'
				continue
			}
			dpath := if os.is_abs_path(b.dbc) { b.dbc } else { os.join_path(s.dir, b.dbc) }
			db := dbc_cache[dpath] or {
				loaded := candb.load_dbc_file(dpath) or {
					errs << 'node "${s.nodes[i].name}": cannot load DBC "${b.dbc}" to resolve [nm].alive "${name}": ${err}'
					continue
				}
				dbc_cache[dpath] = loaded
				loaded
			}
			mut hit := false
			for msg in db.messages {
				// loom2v resolves endpoint names snake-normalized (snake(m.name) == key),
				// so alive = "alive_msg" matches a DBC message "AliveMsg".
				if snake(msg.name) == snake(name) {
					s.nodes[i].view.alive = msg.id
					s.nodes[i].view.has_alive = true
					s.nodes[i].view.alive_from_binding = true
					s.nodes[i].view.alive_binding = ''
					hit = true
					break
				}
			}
			if !hit {
				errs << 'node "${s.nodes[i].name}": [nm].alive names "${name}" but DBC "${b.dbc}" has no such message'
			}
		}
	}
	return errs
}

// load_nodes_partial fills each node's view with the PURE parse (parse_node_view,
// NO ecucheck) — the DISSOLUTION path: a partial node can't pass ecucheck alone
// (the gate moves to the GENERATED output, in sysgen).
pub fn (mut s System) load_nodes_partial() []string {
	mut errs := []string{}
	for i in 0 .. s.nodes.len {
		path := if os.is_abs_path(s.nodes[i].ecu) {
			s.nodes[i].ecu
		} else {
			os.join_path(s.dir, s.nodes[i].ecu)
		}
		doc := toml.parse_file(path) or {
			errs << 'node "${s.nodes[i].name}": parse ${path}: ${err}'
			continue
		}
		s.nodes[i].view = parse_node_view(doc)
		s.nodes[i].lower_diag()
	}
	return errs
}

// lower_diag: a dissolved node's [isotp] that states no ids takes its diag allocation's — request,
// response and functional id and their format — which sysgen writes into the generated [isotp]
// (lower_isotp), so every check sees the ids the node will serve on (REQ-TOPO-014). A
// normal-addressing allocation states no functional id, so the [isotp]'s own is kept (read in the
// allocation's format, as the generated table reads it). One that states its ids is held to the
// allocation instead (check_diag_conn); one with no allocation to take is refused
// (check_diag_lowered). An allocation the reader refused — one id of the two included — is never
// lowered: check_diag_shape says it, and a missing id would be written as id 0.
pub fn (mut n Node) lower_diag() {
	if n.view.isotp_conns.len != 1 || n.view.isotp_conns[0].ids_stated
		|| (n.diag.req == 0 && n.diag.rsp == 0) || n.diag.errs.len > 0 {
		return
	}
	c := n.view.isotp_conns[0]
	n.view.isotp_conns[0].rx_id = n.diag.req
	n.view.isotp_conns[0].tx_id = n.diag.rsp
	n.view.isotp_conns[0].functional_id = if n.diag.fixed || !c.functional_stated {
		n.diag.functional
	} else {
		c.functional_id
	}
	n.view.isotp_conns[0].ext = n.diag.ext
	n.view.isotp_conns[0].lowered = true
}

// load_node parses a node's ecu.toml and extracts its NodeView.
pub fn load_node(path string) !NodeView {
	doc := toml.parse_file(path) or { return error('parse ${path}: ${err}') }
	mut v := parse_node_view(doc)
	// the node must ALSO pass the FULL per-node gate — not just the structural
	// rules but unknown keys, wrong types, and the nested-comment trap. Run the
	// REAL ecucheck (the exact gate loom2v builds behind) and surface its errors:
	// a clean system must imply buildable nodes (REQ-TOPO-005).
	v.config_errors = ecucheck_errors(path)
	return v
}

// parse_node_view extracts the system-relevant slice of a node's ecu.toml — the
// PURE parse with NO external gate. load_node adds the ecucheck; the DISSOLUTION
// generator (tools/sysgen) runs this directly on a partial node's internals.
// image_partitions_of: ecumodel's rule (a partition with `image =` or `external = true` is its
// own image), the one statement sysmodel's checks and sysgen read
pub fn image_partitions_of(doc toml.Doc) map[string]bool {
	return ecumodel.image_partitions_of(doc)
}

pub fn parse_node_view(doc toml.Doc) NodeView {
	mut v := NodeView{}
	// [bus.<name>] — the node's local bus tables. The table KEY is the node's
	// LOGICAL name (used by signal from/to); its `interface` field is the PLATFORM
	// binding (the physical channel). A node is matched to a system bus by
	// INTERFACE, not by the logical key — so produces/consumes/tx_frames + the
	// local-bus set are keyed by the resolved interface (else `[bus.can0]
	// interface = "can1"` would be credited to the wrong system bus).
	mut key_iface := map[string]string{} // logical name -> interface
	if bv := doc.value_opt('bus') {
		for name, cfg in bv.as_map() {
			cm := cfg.as_map()
			iface := m_str(cm, 'interface')
			resolved := if iface != '' { iface } else { name }
			key_iface[name] = resolved
			v.local_buses << resolved
			v.local_bus_fd[resolved] = ecumodel.bus_fd(doc, name)
		}
	}
	iface_of := fn [key_iface] (logical string) ?string {
		return key_iface[logical] or { none }
	}
	// host trace generation counts FB-BEARING partitions, not raw [[partition]]
	// blocks: loom2v's m.part.by_part is populated only while assigning FBs, so a
	// partition whose threads host no FB is not counted (trace_host = 1 FB-partition).
	v.has_service = ecumodel.toml_arr(doc, 'service').len > 0
	mut fb_threads := map[string]bool{}
	for f in ecumodel.app_units(doc) {
		fb_threads[m_str(f.as_map(), 'thread')] = true
	}
	if pv := doc.value_opt('partition') {
		for p in pv.array() {
			pm := p.as_map()
			if tv := pm['thread'] {
				for t in tv.array() {
					if fb_threads[m_str(t.as_map(), 'name')] {
						v.partition_count++
						break // this partition hosts >=1 FB — count it once
					}
				}
			}
		}
	}
	// a NON-EMPTY node-local [[route]] disables host trace generation (loom2v
	// trace_host uses m.routes.len > 0 — an empty `route = []` still emits trace).
	if rv := doc.value_opt('route') {
		v.has_route = rv.array().len > 0
	}
	// --- DISSOLUTION (partial node): authored-section flags + FB signal intent.
	// A dissolved partial is internals-ONLY, so ANY [[signal]]/[[frame]]/[[route]]
	// is authored wiring the system should own (flagged by check_partial_no_wiring).
	// classify each [[signal]]: a NODE-LOCAL signal (io point, or a node-internal
	// cross-partition signal — BOTH endpoints are "io" or one of this node's own
	// partitions, never a bus) is the node's application and stays authored; a
	// signal with a BUS endpoint is wiring the system owns (flagged). REQ-TOPO-005.
	mut part_names := map[string]bool{}
	for p in (doc.value_opt('partition') or { toml.Any([]toml.Any{}) }).array() {
		part_names[m_str(p.as_map(), 'name')] = true
	}
	local_ep := fn [part_names] (e string) bool {
		return e == 'io' || e in part_names
	}
	ends, _ := ecumodel.signal_endpoints(doc) // as written or derived from the FBs (REQ-INV-007)
	for s in (doc.value_opt('signal') or { toml.Any([]toml.Any{}) }).array() {
		m := s.as_map()
		nm := m_str(m, 'name')
		if nm == '' {
			continue
		}
		e := ends[nm] or { ecumodel.SigEnds{} }
		if local_ep(e.from) && local_ep(e.to) {
			v.local_signals << nm
		} else {
			v.authored_signals = true // a bus endpoint = authored bus wiring
		}
	}
	for pv in (doc.value_opt('param') or { toml.Any([]toml.Any{}) }).array() {
		if nm := pv.as_map()['name'] {
			v.params << nm.string()
		}
	}
	for name in ecumodel.routine_names(doc) {
		v.routine_requests << ecumodel.routine_request(name)
		v.routine_results << ecumodel.routine_result(name)
	}
	v.routine_errors = ecumodel.routine_use_refusals(doc)
	if fv := doc.value_opt('frame') {
		v.authored_frames = true
		if fv is []toml.Any {
			for f in fv {
				if 'peer' in f.as_map() || 'group' in f.as_map() {
					v.frame_peer = true
				}
			}
		}
	}
	v.authored_routes = v.has_route
	if nv := doc.value_opt('nm_bus') {
		v.authored_nm_bus = nv.array().len > 0
	}
	// [[fb]] handlers' reads/writes = the node's signal intent, attributed to the
	// partition hosting each FB (thread -> partition). The generator derives the
	// tx/rx wiring from these + each SysSignal's producer.
	mut thread_part := map[string]string{}
	for p in (doc.value_opt('partition') or { toml.Any([]toml.Any{}) }).array() {
		pm := p.as_map()
		pname := m_str(pm, 'name')
		for t in (pm['thread'] or { toml.Any([]toml.Any{}) }).array() {
			thread_part[m_str(t.as_map(), 'name')] = pname
		}
	}
	v.image_partitions = image_partitions_of(doc)
	for fb in ecumodel.app_units(doc) {
		fm := fb.as_map()
		part := thread_part[m_str(fm, 'thread')] or { '' }
		for h in (fm['handler'] or { toml.Any([]toml.Any{}) }).array() {
			hm := h.as_map()
			for r in (hm['reads'] or { toml.Any([]toml.Any{}) }).array() {
				name := r.string()
				v.fb_reads << name
				if part != '' && part !in v.read_partitions[name] {
					v.read_partitions[name] << part
				}
			}
			for w in (hm['writes'] or { toml.Any([]toml.Any{}) }).array() {
				v.fb_writes << w.string()
			}
		}
	}
	// [[signal]] from/to a bus = consume/produce on that bus (keyed by interface)
	sig_ends := ends.clone()
	if sv := doc.value_opt('signal') {
		for s in sv.array() {
			m := s.as_map()
			name := m_str(m, 'name')
			if name == '' {
				continue
			}
			from := (sig_ends[name] or { ecumodel.SigEnds{} }).from
			to := (sig_ends[name] or { ecumodel.SigEnds{} }).to
			// the signal's fields — half of the payload contract two ends of a someip
			// event must share (the frame supplies the other half). Sorted BY NAME, as
			// ecumodel.eth_layouts does when it derives the wire layout: TOML table order
			// is not data, so two nodes listing the same fields in different order build
			// the identical wire and must not be reported as a mismatch.
			mut fields := []string{}
			if fv2 := m['fields'] {
				mut fnames := fv2.as_map().keys()
				fnames.sort()
				fm2 := fv2.as_map()
				received := iface_of(from) != none
				for fname in fnames {
					ftype := (fm2[fname] or { toml.Any('') }).string()
					// a receiver's RxStatus and `lost` count are the bridge's, never on the wire:
					// the producer has neither, and counting them would read every protected
					// receiver as a mismatch
					if ftype == 'RxStatus' || (received && fname == 'lost') {
						continue
					}
					fields << '${fname}:${ftype}'
				}
			}
			flat := fields.join(',')
			if iface := iface_of(to) {
				v.produces[iface] << name
				v.sig_fields['${iface}|${name}'] = flat
			}
			if iface := iface_of(from) {
				v.consumes[iface] << name
				v.sig_fields['${iface}|${name}'] = flat
			}
		}
	}
	// [[frame]] with a tx spec = this node transmits that frame on bus
	if fv := doc.value_opt('frame') {
		for f in fv.array() {
			m := f.as_map()
			name := m_str(m, 'name')
			bus := m_str(m, 'bus')
			if name != '' && 'tx' in m {
				if iface := iface_of(bus) {
					v.tx_frames[iface] << name
				}
			}
			// the id each signal in the frame rides. A RECEIVE frame binds it just as
			// much as a transmit one (it is what the bridge dispatches on), so this is
			// recorded regardless of `tx` — on a someip endpoint it is the EVENT id.
			if name != '' && 'id' in m {
				if iface := iface_of(bus) {
					fid := m_u32(m, 'id')
					if sv := m['signals'] {
						mut sigs := []string{}
						for sg in sv.array() {
							sigs << sg.string()
						}
						mut e2e := 'none'
						if ev := m['e2e'] {
							em := ev.as_map()
							e2e = 'data_id=${m_u32(em, 'data_id')},ctr=${m_int(em, 'counter_pos')},crc=${m_int(em,
								'crc_pos')}'
						}
						contract := 'signals=${sigs.join(',')};e2e=${e2e}'
						for sg in sigs {
							v.sig_frame_id['${iface}|${sg}'] = fid
							v.sig_payload['${iface}|${sg}'] = contract
						}
					}
				}
			}
		}
	}
	// [target].kind — loom2v generates NM only for the threadx target (it forces
	// nm.on = false otherwise), so a non-threadx node is a NM non-participant.
	mut target_threadx := false
	mut target_baremetal := false
	if tv := doc.value_opt('target') {
		kind := (tv.as_map()['kind'] or { toml.Any('') }).string()
		target_threadx = kind == 'threadx'
		target_baremetal = kind == 'baremetal'
	}
	v.is_threadx = target_threadx
	v.is_baremetal = target_baremetal
	// [telemetry] — loom2v requires it (with a bus) for the threadx target, and
	// uses its bus as the implicit NM bus when [nm].bus is absent.
	if tlv := doc.value_opt('telemetry') {
		tm := tlv.as_map()
		tbus := m_str(tm, 'bus')
		// loom2v's threadx gate requires BOTH a telemetry bus AND telemetry on
		// (m.telem.on). parse_telemetry defaults an OMITTED `enabled` to FALSE, so
		// [telemetry] with a bus but no enabled key does NOT satisfy the gate —
		// mirror that default (true would wrongly pass a node loom2v then panics on).
		telem_on := (tm['enabled'] or { toml.Any(false) }).bool()
		v.telem_bus = key_iface[tbus] or { tbus }
		v.has_telemetry = telem_on && tbus != ''
		// the on-wire telemetry frame ids (omitted -> 0; CpuLoad is always sent,
		// so an omitted id still transmits at 0 — see check_telemetry_frames).
		v.telem_id = m_u32(tm, 'id')
		v.telem_detail_id = m_u32(tm, 'detail_id')
	}
	// [someip] — the node's endpoint on a SOME/IP bus. Its `bus` is a LOCAL key, so
	// resolve it to the interface (the node's address) exactly like telemetry: that
	// is the interface its bus-facing signals are keyed by, and the one the system's
	// explicit membership claim has to line up with.
	if sv := doc.value_opt('someip') {
		sm := sv.as_map()
		sbus := m_str(sm, 'bus')
		v.has_someip = true
		v.someip_iface = key_iface[sbus] or { sbus }
		v.someip_service = m_u32(sm, 'service')
		v.someip_version = m_u32(sm, 'version')
		v.someip_peer = m_str(sm, 'peer')
		v.someip_port = m_int(sm, 'port')
	}
	if dv := doc.value_opt('doip') {
		v.has_doip = true
		dm := dv.as_map()
		if 'logical_address' in dm && m_is_int(dm, 'logical_address') {
			v.doip_logical = m_u32(dm, 'logical_address')
			v.has_doip_logical = true
		}
		if routes := dm['route'] {
			if routes is []toml.Any {
				for r in routes {
					rm := r.as_map()
					v.doip_routes << AuthoredRoute{
						node:  m_str(rm, 'node')
						bus:   m_str(rm, 'bus')
						tx_id:       m_u32(rm, 'tx_id')
						rx_id:       m_u32(rm, 'rx_id')
						ext:         m_bool(rm, 'ext')
						logical:     m_u32(rm, 'logical')
						has_logical: 'logical' in rm && m_is_int(rm, 'logical')
						max_message: int((rm['max_message'] or { toml.Any(isotp.default_message) }).int())
						tx_dl:       int((rm['tx_dl'] or { toml.Any(8) }).int())
					}
				}
			}
		}
	}
	for d in ecumodel.toml_arr(doc, 'did') {
		dm := d.as_map()
		mut sec := i64(0)
		if w := dm['write'] {
			sec = i64(m_int(w.as_map(), 'security'))
		}
		v.did_writes << doipcfg.DidWrite{
			id:       m_int(dm, 'id')
			writable: m_bool(dm, 'writable') || 'write' in dm
			security: sec
		}
	}
	if bv := doc.value_opt('boot') {
		v.boot = bv is map[string]toml.Any // anything else is the node gate's to refuse
	}
	if uv := doc.value_opt('uds') {
		um := uv.as_map()
		v.uds_security_key = m_str(um, 'security_key')
		if ak := um['auth_keys'] {
			v.uds_auth_reference = doipcfg.auth_reference(ak)
		}
		if sv := um['services'] {
			v.uds_table = true
			for key, row in sv.as_map() {
				f := key.fields()
				if f.len == 2 {
					// "0x10 02", the handoff's own row; any other sub-function row is the node
					// gate's to refuse, and is no service row either
					if hex_u8(f[0]) == 0x10 && hex_u8(f[1]) == 0x02 {
						v.uds_handoff_security = i64(m_int(row.as_map(), 'security'))
					}
					continue
				}
				// "0x11" — a key that is no SID is the node gate's to refuse
				sid := u8(key.trim_space().to_lower().trim_string_left('0x').parse_uint(16,
					8) or { continue })
				v.uds_rows << doipcfg.ServiceRow{
					sid:      sid
					security: i64(m_int(row.as_map(), 'security'))
				}
			}
		}
	}
	// [trace] — the TraceModule transmits its record frame (record_id, default
	// 0x7e5) AND command responses (rsp_id, default 0x7e3) on the trace bus (the
	// telemetry bus, or [trace].bus for a host runner). parse_trace defaults an
	// omitted `enabled` to TRUE when the block is present.
	if trv := doc.value_opt('trace') {
		trm := trv.as_map()
		v.trace_on = (trm['enabled'] or { toml.Any(true) }).bool()
		tb := m_str(trm, 'bus')
		v.trace_bus = key_iface[tb] or { tb }
		v.trace_level = (trm['level'] or { toml.Any('thread+fb') }).string()
		v.trace_push_ms_set = 'push_ms' in trm
		if v.trace_on {
			v.trace_record_id, v.trace_record_name = binding_id(trm, 'record', 0x7e5)
			v.trace_rsp_id, v.trace_rsp_name = binding_id(trm, 'rsp', 0x7e3)
			v.trace_cmd_id, v.trace_cmd_name = binding_id(trm, 'cmd', 0x7e2)
			v.trace_dump_fc_id, v.trace_dump_fc_name = binding_id(trm, 'dump_fc', 0x7e6)
			v.trace_dump_fc_bound = 'dump_fc' in trm
		}
	}
	// [isotp] — the node's diagnostic connection. rx_id/tx_id are on-wire diagnostic
	// CAN ids. The old [[isotp]] array is still READ here — the node gate refuses it, with the
	// move it needs, but a partial node (sysgen's dissolution path) runs no gate, and its ids
	// must not drop out of the collision checks.
	if iv := doc.value_opt('isotp') {
		mut tables := []toml.Any{}
		if iv is map[string]toml.Any {
			tables << iv
		} else if iv is []toml.Any {
			tables = iv.clone()
		}
		for c in tables {
			cm := c.as_map()
			v.has_isotp = true
			bus := m_str(cm, 'bus')
			// the ids as the node gate reads them (normal or normal fixed addressing, 11- or
			// 29-bit); its refusals are the gate's to say — a refused id is still the id read
			ids, _ := ecumodel.diag_ids(cfgschema.ecu, ecumodel.isotp_keys, cm, '[isotp]')
			v.isotp_conns << IsotpConn{
				iface:         key_iface[bus] or { bus }
				rx_id:         ids.rx
				tx_id:         ids.tx
				functional_id: ids.functional
				ext:           ids.ext
				max_message:   int((cm['max_message'] or { toml.Any(isotp.default_message) }).int())
				tx_dl:         int((cm['tx_dl'] or { toml.Any(8) }).int())
				ids_stated:    ecumodel.states_ids(ecumodel.isotp_keys, cm)
				functional_stated: 'functional_id' in cm
				ext_stated:        'ext' in cm
				ext_authored:      ids.ext
			}
		}
	}
	// [shell] — the threadx comm thread transmits shell.out responses (default
	// 0x7f1). parse_shell defaults an omitted `enabled` to TRUE when present.
	if shv := doc.value_opt('shell') {
		sm := shv.as_map()
		v.shell_on = (sm['enabled'] or { toml.Any(true) }).bool()
		// resolved as loom2v resolves it: an omitted bus inherits [telemetry].bus
		v.shell_bus = ecumodel.module_bus(doc, 'shell')
		if v.shell_on {
			v.shell_out_id, v.shell_out_name = binding_id(sm, 'out', 0x7f1)
			v.shell_in_id, v.shell_in_name = binding_id(sm, 'in', 0x7f0)
			v.shell_fc_id, v.shell_fc_name = binding_id(sm, 'fc', 0x7f2)
		}
	}
	// [nm] cluster + identity
	if nmv := doc.value_opt('nm') {
		m := nmv.as_map()
		v.has_nm = true
		// enabled = false OR a non-threadx target = a declared-but-inactive NM
		// (loom2v emits no NM): a non-participant, so the cluster/alive/allocation/
		// uniqueness checks skip it.
		v.nm_enabled = (m['enabled'] or { toml.Any(true) }).bool() && target_threadx
		// the bus this node runs NM on: [nm].bus if set, else the telemetry bus
		// (loom2v uses m.telem.bus when nm.bus is absent), resolved to its interface.
		nmbus := m_str(m, 'bus')
		if nmbus != '' {
			v.nm_bus = key_iface[nmbus] or { nmbus }
		} else {
			v.nm_bus = v.telem_bus
		}
		v.has_nm_node = 'node' in m // node id 0 is valid — distinguish from absent
		// keep the SIGNED value long enough to range-check: loom2v rejects a node
		// id outside 0..255, but m_u32 would turn -1 into a huge value that could
		// collide (REQ-TOPO-005 "clean system => buildable nodes").
		node_raw := (m['node'] or { toml.Any(0) }).int()
		v.nm_node = u32(node_raw)
		v.nm_node_ok = node_raw >= 0 && node_raw <= 255
		// peers range: loom2v defaults an omitted range to 0x500..0x53f (its NmCfg
		// defaults), and derives alive from that base — so default it here too.
		peers := (m['peers'] or { toml.Any([]toml.Any{}) }).array()
		if peers.len == 2 {
			v.peers_lo = u32(peers[0].int())
			v.peers_hi = u32(peers[1].int())
		} else {
			v.peers_lo = 0x500
			v.peers_hi = 0x53f
		}
		// alive: NUMERIC literal -> that id; DBC message NAME -> loom2v resolves it
		// to a CAN id (record the NAME for a name-level collision check); ABSENT ->
		// loom2v derives peers_lo + node, so derive + range-check the SAME value.
		if av := m['alive'] {
			if av is string {
				v.alive_binding = av
			} else {
				v.alive = u32(av.int())
				v.has_alive = true
			}
		} else if v.has_nm_node {
			v.alive = v.peers_lo + v.nm_node
			v.has_alive = true
		}
		// timing: presence tracked so an EXPLICIT 0 is preserved (loom2v applies
		// its default only when the key is ABSENT — an explicit 0 stays 0).
		v.nm_has_msg_cycle = 'msg_cycle_ms' in m
		v.nm_has_timeout = 'timeout_ms' in m
		v.nm_has_repeat = 'repeat_ms' in m
		v.nm_has_wait_sleep = 'wait_sleep_ms' in m
		v.nm_msg_cycle_ms = m_int(m, 'msg_cycle_ms')
		v.nm_timeout_ms = m_int(m, 'timeout_ms')
		v.nm_repeat_ms = m_int(m, 'repeat_ms')
		v.nm_wait_sleep_ms = m_int(m, 'wait_sleep_ms')
	}
	// comm_thread_on = threadx target WITH a bridge (>=1 external bus signal or an
	// ISO-TP connection). loom2v emits the NM state machine, the threadx trace
	// module, and the shell ONLY inside that comm thread — so a bridgeless threadx
	// node runs none of them, and its NM must NOT count as an active participant
	// (else syscheck reports a coherent cluster / duplicate ids that never hit the
	// wire). Gate nm_enabled on it, matching loom2v's runtime behaviour.
	mut has_bus_sig := false
	for _, sigs in v.produces {
		if sigs.len > 0 {
			has_bus_sig = true
		}
	}
	for _, sigs in v.consumes {
		if sigs.len > 0 {
			has_bus_sig = true
		}
	}
	v.comm_thread_on = v.is_threadx && (has_bus_sig || v.has_isotp)
	v.nm_enabled = v.nm_enabled && v.comm_thread_on
	return v
}

// run_capture runs `exe` with an ARGUMENT VECTOR (never a shell command string),
// so a node/DBC path containing shell metacharacters (`$(...)`, backticks, `;`)
// is passed to the child literally and can never trigger command substitution —
// syscheck loads whatever paths a system.toml names, so those are untrusted
// input. Returns combined stdout+stderr and the exit code.
fn run_capture(exe string, args []string) (string, int) {
	mut p := os.new_process(exe)
	p.set_args(args)
	p.set_redirect_stdio()
	p.run()
	out := p.stdout_slurp() + p.stderr_slurp()
	p.wait()
	code := p.code
	p.close()
	return out, code
}

// ecucheck_errors runs the real per-node gate (tools/ecucheck) on a node's
// ecu.toml and returns its error lines (empty = clean). Running the REAL tool
// keeps this the EXACT validation loom2v builds behind — no re-implementation to
// drift. ecucheck prints "<file>: <msg>" per error and a "ecucheck: N …"
// summary, then exits non-zero; we keep the messages, drop the summary/prefix.
// v_compiler_noise reports whether a captured line is the V COMPILER talking about our own
// source, not the tool talking about the config. The tools are built apart now (tool_binary), so
// a successful build's notices no longer reach this stream; kept for a tool that itself runs
// the compiler. Under `v run` a notice or warning in any transitively-compiled file landed on
// the same stream as the tool's output --
// so an unrelated `notice: shifting a value from a signed type` in ecumodel.v was being
// reported as a config error, four lines of source echo and carets with it. Harmless while
// only sysgen surfaced them; syscheck now reports the same lines as system errors (#277).
fn v_compiler_noise(t string) bool {
	if t.contains('.v:') && (t.contains(': notice:') || t.contains(': warning:')
		|| t.contains(': error:')) {
		return true
	}
	// the source echo the compiler prints under a diagnostic: "1468 |         code"
	if t.len > 0 && t[0].is_digit() && t.contains(' | ') {
		return true
	}
	// ...and the caret/tilde underline beneath it
	if t.starts_with('|') || t.starts_with('~') || t.starts_with('^') {
		return true
	}
	return false
}

// is_someip_leaf reports whether a node is a member of a someip segment AND sits on exactly one
// CAN bus, routing nothing between them — nodes/tester_node: an LED on can_net, h735_node's peer on eth_net.
//
// It exists because that shape has to be recognised in FOUR places and they must agree: two
// dissolution checks (a multi-bus node must otherwise be a route gateway, and a gateway may not
// carry its own signals), the lowering that emits both halves, and the loom2v precheck that
// would otherwise skip the node as a "gateway". The first version of this change spelled the
// rule out at each site; tester then lowered as a gateway and silently lost its loom2v gate.
pub fn (s System) is_someip_leaf(n Node) bool {
	mut someip := 0
	mut can := 0
	for bn in n.buses {
		bus := s.bus_by_name(bn) or { return false }
		if bus.kind == 'someip' {
			someip++
		} else {
			can++
		}
	}
	return someip == 1 && can == 1 && !is_route_gateway(s, n.name)
}

// someip_event_producer: the node that sends event `fr` — the producer of its signals (one owner
// per frame is check_signals_dissolved's rule). '' when none of its signals is declared.
pub fn (s System) someip_event_producer(fr SysFrame) string {
	for sg in fr.signals {
		if sig := s.signal_by_name(sg) {
			return sig.producer
		}
	}
	return ''
}

// ip_host: the node says `someip = false` — a plain IP host on its segment, an address there and
// nothing more: no port, no events, no [someip] lowered, while its address follows the subnet
pub fn (n Node) ip_host() bool {
	v := n.someip or { return false }
	return !v
}

// outside_service: the node sits on its segment without being a member of the service — a plain
// IP host, or a `someip` that is not a boolean, which check_ip_hosts refuses on its own rather than
// beside every member rule the node would then fail. The ONE exemption the segment rules read.
pub fn (n Node) outside_service() bool {
	return n.someip_bad || n.ip_host()
}

// someip_members: the nodes that name someip bus `bus` in `buses` and are members of its service,
// in declaration order — a node outside it (outside_service) sits on the segment, but no event,
// partner, port or two-member rule counts it.
pub fn (s System) someip_members(bus string) []Node {
	return s.nodes.filter(bus in it.buses && !it.outside_service())
}

// someip_event_receivers: the members of fr's segment, other than its producer, whose FBs read
// any of its signals, in node declaration order. check_someip_segment holds an event with no `group`
// to one: the generated bridge sends each datagram to one static address, with no service discovery.
// On a TWO-member segment the other member is the receiver whether or not it reads (the
// point-to-point rule the segment started with, whose partial-subscriber diagnostics name the
// missing reads).
pub fn (s System) someip_event_receivers(fr SysFrame) []string {
	producer := s.someip_event_producer(fr)
	members := s.someip_members(fr.bus)
	mut out := []string{}
	for n in members {
		if n.name == producer {
			continue
		}
		if fr.signals.any(it in n.view.fb_reads) {
			out << n.name
		}
	}
	if out.len == 0 && members.len == 2 && producer != '' {
		for n in members {
			if n.name != producer {
				out << n.name
			}
		}
	}
	return out
}

// someip_partners: the members `n` exchanges events with on someip bus `bus` — the receivers of
// each event it sends and the producer of each event it receives — ordered by the first event
// (system [[frame]] order) that connects them, without repeats, the events sent to one receiver
// before those sent to a group. The first is the node's [someip].peer (its default: where an RPC
// answer goes and whom an RPC request is accepted from); an event received from any other partner
// carries that partner as its own `peer`.
//
// A two-member segment's partner is the other member even when no event connects them — the
// original point-to-point segment, which a member may join to serve RPC alone.
pub fn (s System) someip_partners(n Node, bus string) []string {
	mut out := s.someip_unicast_partners(n, bus)
	for p in s.partners_by_event(n, bus, true) {
		if p !in out {
			out << p
		}
	}
	return out
}

// someip_unicast_partners: those of someip_partners that an event sent to one receiver connects
// `n` to. An event sent to a group says who hears it, not who `n` talks with, so where there are
// others these are the candidates for the node's RPC client.
pub fn (s System) someip_unicast_partners(n Node, bus string) []string {
	members := s.someip_members(bus)
	if members.len == 2 {
		return members.filter(it.name != n.name).map(it.name)
	}
	return s.partners_by_event(n, bus, false)
}

fn (s System) partners_by_event(n Node, bus string, to_group bool) []string {
	mut out := []string{}
	for fr in s.frames {
		if fr.bus != bus || fr.has_group != to_group {
			continue
		}
		for p in s.someip_event_partners(n, fr) {
			if p !in out {
				out << p
			}
		}
	}
	return out
}

// someip_event_partners: who `n` exchanges event `fr` with — its receivers when n sends it (one,
// unless it is sent to a group), its producer when n receives it; none when n is neither end.
pub fn (s System) someip_event_partners(n Node, fr SysFrame) []string {
	producer := s.someip_event_producer(fr)
	receivers := s.someip_event_receivers(fr)
	if producer == n.name {
		return receivers
	}
	if n.name in receivers && producer != '' {
		return [producer]
	}
	return []string{}
}

// tool_dir_env names the directory make keeps the repo's tools in (tools/tools.mk: $(TOOL_DIR)).
// Only make sets it, for a run whose rule lists every tool the run calls as a prerequisite, so each
// `.tool-<name>` there is current and is used as it is.
pub const tool_dir_env = 'BLOB_TOOL_DIR'

// tool_binary: the repo tool `name` (tools/tools.mk's TOOL_SRC_<name>) as ONE binary for every
// caller — the system checks, sysgen, the tests — so a tool is compiled once, not once per process
// (three private V builds were ~4 s of a ~5 s sysgen run, and every loom2v test built its own).
// Under make, the binary make handed over (tool_dir_env); otherwise make is asked for
// `bin/.tool-<name>`, which tools.mk rebuilds only when its sources, V or flags changed — with
// make's own V, so a test and an ordinary make sign the tool alike and neither rebuilds the
// other's. Parallel callers that find a tool stale wait for one compile: scripts/build_tool.sh
// builds one tool at a time and skips a build another published meanwhile. Asked once per
// process: a check costs ~170 ms and the system checks run a tool per node, while nothing a run
// does changes the tool's sources. Never `v run`, whose shared binary is deleted on exit (#313).
pub fn tool_binary(name string) !string {
	if bin := prebuilt_tool(name) {
		return bin
	}
	tool_bins.mu.lock()
	defer {
		tool_bins.mu.unlock()
	}
	if bin := tool_bins.bins[name] {
		if os.is_file(bin) {
			return bin
		}
	}
	dir := os.join_path(@VMODROOT, 'bin')
	bin := os.join_path(dir, '.tool-${name}')
	// a fresh top-level make (one started inside another must not inherit its jobserver), told
	// where the tools live: an exported TOOL_DIR would otherwise move its target away from `bin`
	out, code := run_capture('env', ['-u', 'MAKEFLAGS', '-u', 'MFLAGS', '-u', 'MAKELEVEL', 'make',
		'-s', '--no-print-directory', '-C', @VMODROOT, 'TOOL_DIR=${dir}', bin])
	if code != 0 || !os.is_file(bin) {
		return error('cannot build tools/${name}: ${out.trim_space()}')
	}
	// what build_tool.sh said: the tool it compiled and how long it took
	if out.trim_space() != '' {
		eprintln(out.trim_right('\n'))
	}
	tool_bins.bins[name] = bin
	return bin
}

// ToolBins: the tool binaries this process has had from make (tool_binary)
struct ToolBins {
mut:
	mu   sync.Mutex
	bins map[string]string
}

__global tool_bins = ToolBins{}

// prebuilt_tool: make's binary for `name`, when make said where
fn prebuilt_tool(name string) ?string {
	dir := os.getenv(tool_dir_env)
	if dir == '' {
		return none
	}
	bin := os.join_path(dir, '.tool-${name}')
	if !os.is_file(bin) {
		return none
	}
	return bin
}

// run_tool runs the repo tool `name` (tool_binary). A tool that does not BUILD is an error, kept
// apart from what the tool says about the config.
pub fn run_tool(name string, args []string) !(string, int) {
	bin := tool_binary(name)!
	out, code := run_capture(bin, args)
	return out, code
}

// secs: a stopwatch's time so far, as a progress line prints it
pub fn secs(sw time.StopWatch) string {
	return '${f64(sw.elapsed().milliseconds()) / 1000.0:.2f} s'
}

pub fn ecucheck_errors(node_path string) []string {
	output, code := run_tool('ecucheck', [node_path]) or {
		return [err.msg()]
	}
	if code == 0 {
		return []string{}
	}
	fname := os.file_name(node_path)
	mut out := []string{}
	for line in output.split_into_lines() {
		t := line.trim_space()
		if t == '' || t.starts_with('ecucheck:') {
			continue // the count summary, not an error
		}
		if v_compiler_noise(t) {
			continue
		}
		// strip the leading "<fname>: " ecucheck prepends
		out << t.trim_string_left('${fname}: ')
	}
	if out.len == 0 {
		// ecucheck failed for a reason it didn't print as a schema error (a
		// build/parse failure) — surface something rather than swallow it.
		out << 'ecucheck failed (exit ${code})'
	}
	return out
}

// private_temp_dir creates a scratch directory that nobody else can have pre-staged.
//
// A name derived from the PID is PREDICTABLE, so on a shared temp directory another process can
// create it first and fill it with symlinks -- `gen-<node>.toml`, or a staged DBC path. sysgen
// then accepts the existing directory, every lexical containment check still passes because the
// paths themselves are fine, and write_file/cp FOLLOW the symlinks: anything writable by this
// user gets overwritten outside the scratch tree (codex on #279).
//
// os.mkdir wraps mkdir(2), which fails with EEXIST -- so creating the directory IS the check.
// 0o700 keeps it private afterwards, and an unpredictable name means there is nothing to
// pre-create. Used for every scratch tree here, not only the one that was reported.
pub fn private_temp_dir(prefix string) !string {
	for _ in 0 .. 16 {
		cand := os.join_path(os.temp_dir(), '${prefix}_${rand.u64().hex()}${rand.u32().hex()}')
		os.mkdir(cand, os.MkdirParams{ mode: 0o700 }) or { continue }
		return cand
	}
	return error('could not create a private scratch directory under ${os.temp_dir()}')
}

// sysgen_errors LOWERS the system with the real tools/sysgen into a scratch directory and
// returns what the node gate says about the result (empty = clean).
//
// This is the same trick loom2v_errors plays one level down, and for the same reason. The
// dissolved model is only half a contract: system.toml declares wiring that becomes a node
// config, and every rule about that config is owned by ecucheck and loom2v -- the derived
// SOME/IP payload's size and alignment, the E2E trailer's exact offsets, the tx-mode enum,
// the byte-IOC channel ceiling, a bindable interface address. Restating any of them here
// produces a SECOND, partial copy that drifts (blobly_emb#276 rounds 4-6 were a dozen
// findings of exactly that shape, each one "syscheck says OK, the node build refuses").
// Lowering for real means there is one gate, not two that agree until they do not.
//
// `out_dir` is a scratch directory: sysgen --out writes the generated configs and copies each
// referenced DBC there, so nothing touches the source tree.
pub fn sysgen_errors(system_path string, out_dir string) []string {
	output, code := run_tool('sysgen', [system_path, '--out', out_dir]) or {
		return [err.msg()]
	}
	if code == 0 {
		return []string{}
	}
	mut out := []string{}
	for line in output.split_into_lines() {
		t := line.trim_space()
		if t == '' || !t.starts_with('sysgen:') {
			continue
		}
		body := t.all_after('sysgen:').trim_space()
		// the per-node "<node> -> <path> (ok)" progress lines are not errors; a refusal may
		// contain an arrow of its own, so match the progress line's whole shape
		if (body.contains(' -> ') && body.contains(' (ok, ') && body.ends_with(' s)'))
			|| body.starts_with('refusing to generate') {
			continue
		}
		out << body
	}
	if out.len == 0 {
		out << 'lowering failed (exit ${code})'
	}
	return out
}

// dbcmerge_errors runs the REAL tools/dbcmerge — the step a gateway node's Makefile runs
// before loom2v — merging `ins` into `out`. A gateway speaks a DBC per bus and loom2v consumes
// one, so the system gate merges them the same way the node build does and then hands loom2v
// the result: both gates refuse with the same code (#351). Empty = merged.
pub fn dbcmerge_errors(out string, ins []string) []string {
	mut args := [out]
	args << ins
	output, code := run_tool('dbcmerge', args) or {
		return ['dbcmerge: ${err.msg()}']
	}
	if code == 0 {
		return []string{}
	}
	mut errs := []string{}
	for line in output.split_into_lines() {
		t := line.trim_space()
		if t.starts_with('dbcmerge:') {
			errs << t
		}
	}
	if errs.len == 0 {
		errs = panic_lines(output).map('dbcmerge: ${it}')
	}
	if errs.len == 0 {
		errs << 'dbcmerge: failed (exit ${code})'
	}
	return errs
}

// panic_lines: what a tool's V panics said, for a failure the tool did not word as its own
fn panic_lines(output string) []string {
	mut out := []string{}
	for line in output.split_into_lines() {
		t := line.trim_space()
		if t.starts_with('V panic:') {
			out << t.all_after('V panic:').trim_space()
		}
	}
	return out
}

// loom2v_errors runs the REAL generator (tools/loom2v) on a node's ecu.toml with
// its bus DBC, returning any panic lines (empty = clean). ecucheck validates the
// SCHEMA; loom2v enforces every TARGET-dependent constraint ecucheck can't see —
// the threadx comm-thread bridge (trivial-u32 signals, standard 11-bit ids), the
// single-local-partition rule, comm-owner priority, trace-setting limits, the
// telemetry-bus-must-exist rule, ISO-TP/routes-not-generated. Shelling the
// generator keeps "clean syscheck => buildable node" EXACT — no reimplementation
// to drift. `dbc_path` is the node's bus DBC (loom2v resolves external signals
// against it); '' when the bus declares none. Outputs go to a temp dir, discarded.
pub fn loom2v_errors(node_path string, dbc_path string) []string {
	tmp := private_temp_dir('syscheck_loom') or { return ['loom2v: cannot create temp dir: ${err}'] }
	defer {
		os.rmdir_all(tmp) or {}
	}
	sig := os.join_path(tmp, 'signals.v')
	ports := os.join_path(tmp, 'ports.v')
	glue := os.join_path(tmp, 'glue.v')
	man := os.join_path(tmp, 'manifest.toml')
	output, code := run_tool('loom2v', [node_path, dbc_path, sig, ports,
		glue, man]) or { return [err.msg()] }
	if code == 0 {
		return []string{}
	}
	mut out := []string{}
	for line in output.split_into_lines() {
		t := line.trim_space()
		// keep the generator's own diagnostics (its panics carry "loom2v:")
		if t.contains('loom2v:') {
			out << t.all_after('loom2v:').trim_space()
		}
	}
	if out.len == 0 {
		// a failure loom2v did not word as its own (a panic from V or a library it calls) is still
		// a refusal: keep what the panic said rather than only that it happened
		out = panic_lines(output)
	}
	if out.len == 0 {
		out << 'loom2v generation failed (exit ${code})'
	}
	return out
}

// hex_u8: "0x10" / "10" as a byte, -1 when it is not one
fn hex_u8(s string) int {
	h := s.trim_space().to_lower().trim_string_left('0x')
	if h.len == 0 || h.len > 2 || !h.bytes().all(it.is_hex_digit()) {
		return -1
	}
	return int(h.parse_uint(16, 8) or { return -1 })
}

// NmSignals is a [[node]]'s list of signals its NM writes, one per NM cluster in nm_demand's bit
// order ('' none): `nm_requesters` or `nm_wakes`.
pub struct NmSignals {
pub mut:
	names []string
	bad   bool // the key is not a list of strings
}

// set: the key was given.
pub fn (l NmSignals) set() bool {
	return l.names.len > 0 || l.bad
}

// at is the signal of the i-th NM cluster, '' for none.
pub fn (l NmSignals) at(i int) string {
	return l.names[i] or { '' }
}

fn nm_signals_of(m map[string]toml.Any, key string) NmSignals {
	rv := m[key] or { return NmSignals{} }
	if rv is []toml.Any && rv.all(it is string) {
		return NmSignals{
			names: rv.map(it.string())
		}
	}
	return NmSignals{
		bad: true
	}
}
