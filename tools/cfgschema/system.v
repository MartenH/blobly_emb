module cfgschema

import comm.doip
import comm.isotp
import comm.uds

// system: system.toml — the buses, the cross-node signals and events, the routes and each node's
// identities (docs/multi-node.md). sysmodel parses it; this is what it may say.
pub const system = system_schema()

fn system_schema() Schema {
	return Schema{
		file: 'system.toml'
		root: 'sys_top'
		title: 'blobly_emb system configuration: the buses, cross-node signals and events, routes and node identities of a system of ECUs (docs/multi-node.md)'
		desc: 'A system of ECUs (docs/multi-node.md). A system that declares any `[[signal]]`, `[[route]]` or `[[frame]]`, or a node `endpoint`, is DISSOLVED: its nodes author only their internals and `sysgen` lowers the rest into each `gen-<node>.toml`. Otherwise it is COMPOSED from complete per-node ecu.toml files, and syscheck checks them against each other.'
		tables: [
			tbl('sys_top', '(top level)', "The sections of a system.toml. At least one bus and one node; `[[signal]]`, `[[frame]]` and `[[route]]` are the dissolution model's.", [
				sub('bus', .namedmap, 'sys_bus').required_by_model().doc('the system buses, one [bus.<name>] each; the name is how signals, frames, routes and nodes refer to it'),
				sub('node', .arr, 'sys_node').required_by_model().doc('the member ECUs'),
				sub('signal', .arr, 'sys_signal').doc('cross-node signals, declared once at system scope (dissolution)'),
				sub('frame', .arr, 'sys_frame').doc('SOME/IP events: id, signal set, tx mode and E2E trailer — a someip bus has no DBC to carry them'),
				sub('route', .arr, 'sys_route').doc('gateway routes between buses (dissolution only)'),
			]),
			tbl('sys_bus', '[bus.*]', 'One system bus: a CAN bus with its DBC, or a SOME/IP segment with its service.', [
				k('interface', .str).doc("the physical channel (SocketCAN name, driver channel); unique across buses — one system bus per wire; needed where a member's own [bus.*] (its NM / telemetry bus) is matched to it"),
				k('kind', .str).d('"can"').one_of(['can', 'someip']).doc('the carrier: "can" (DBC frames) or "someip" (a service over Ethernet)'),
				k('fd', .boolean).d('false').doc("CAN-FD; in a composed system it must equal each member's own [bus] fd"),
				k('bitrate', .int).doc('nominal bitrate in bit/s — informational: syscheck prints it, nothing is generated from it'),
				k('dbc', .str).doc("the bus's frame contract, relative to system.toml; required on a CAN bus carrying a [[signal]], refused on someip"),
				k('service', .int).range(0, 0xFFFF).hex().doc('someip: the SOME/IP service id (required on a someip bus, refused on CAN)'),
				k('version', .int).range(0, 0xFF).doc('someip: the interface version byte (required on a someip bus of a dissolved system, refused on CAN)'),
				k('subnet', .str).doc('someip: the segment\'s network, "<network>/<prefix>" (e.g. "192.168.77.0/24"); its members then give their endpoint `host`, not `address`, and the environment variable BLOB_NET_SUBNET replaces it per bench (docs/net.md); refused on CAN'),
				sub('nm', .tbl, 'sys_bus_nm').doc("the bus's NM cluster (CAN only); without it a node's nm id generates a disabled [nm]"),
			]),
			tbl('sys_bus_nm', '[bus.*.nm]', "An NM cluster: the alive-id range and the timings every member shares. A timing absent (or <= 0) is not lowered, so the node takes loom2v's default.", [
				k('peers', .id_range).doc("[lo, hi] — the cluster's alive CAN ids; a member's alive id is lo + its nm; both at most 0x7FF; required when a member allocates `nm`"),
				k('msg_cycle_ms', .int).d('100').doc('NM message cycle (ms)'),
				k('timeout_ms', .int).d('300').doc('NM timeout (ms)'),
				k('repeat_ms', .int).d('200').doc('NM repeat-message time (ms)'),
				k('wait_sleep_ms', .int).d('150').doc('NM wait-bus-sleep time (ms)'),
			]),
			tbl('sys_signal', '[[signal]]', 'A cross-node signal, declared exactly once: who produces it, on which bus and in which frame.', [
				k('name', .str).required_by_model().doc('the signal name; FBs read and write it by this name'),
				k('fields', .str_map).required_by_model().doc('payload fields, name -> scalar type (bool, u8/i8, u16/i16, u32/i32, f32, f64; u64/i64 not on CAN), or in a SOME/IP event an array of one, as `[50]f32`; one value field on CAN'),
				k('producer', .str).required_by_model().doc('the node that transmits it; must be on `bus` and have an FB that writes it'),
				k('bus', .str).required_by_model().doc('the system bus it rides'),
				k('frame', .str).required_by_model().doc('CAN: the DBC message carrying it (sent by the producer); someip: the [[frame]] event carrying it'),
				k('cycle_ms', .int).d('100').doc('CAN tx cadence (ms); signals sharing a frame must agree; refused on someip (the [[frame]] tx says it)'),
				k('rx_timeout_ms', .int).range(1, 2147483).doc('CAN: the receive deadline of the frame carrying it, at every node whose FBs read it (lowered into its rx [[frame]], with `status = "RxStatus"` on the signal); counted only while the receiver\'s network is awake and its reception on (REQ-COM-009); longer than the cycle; signals sharing a frame must agree; refused on a routed signal and where a threadx reader would judge it off its [telemetry].bus; absent = none; refused on someip (the [[frame]] e2e timeout_ms says it)'),
			]),
			tbl('sys_node', '[[node]]', 'A member ECU and its system-owned identities.', [
				k('name', .str).required_by_model().doc("identifier, unique; the node's generated config is gen-<name>.toml"),
				k('ecu', .str).required_by_model().doc("the node's ecu.toml, relative to system.toml (internals only in a dissolved system)"),
				k('buses', .str_arr).d('[]').required_by_model().doc('the system buses it sits on; more than one CAN bus makes it a [[route]] gateway'),
				k('nm', .int).range(0, 0xFF).doc('its NM node id (alive = peers lo + nm); absent = not an NM node; required for a ThreadX member of a bus with an NM cluster; on such a bus, a node that is not a ThreadX target with a [telemetry] bus holds one only with `built = false`'),
				k('nm_requesters', .str_arr).doc("per NM cluster the node is a member of, in nm_demand's bit order (its first CAN bus, then each after it with an NM cluster), a node-internal signal of two u32 fields that the node's FBs read and none writes: that cluster's NM writes the nodes requesting its network, a bit per node id (0..31 the first field, 32..63 the second), the node itself included while it requests it; \"\" for none (lowered into [nm] requesters and each [[nm_bus]]'s); needs `nm`"),
				k('nm_wakes', .str_arr).doc("per NM cluster the node is a member of, in nm_demand's bit order, as nm_requesters: a node-internal signal of two u32 fields that the node's FBs read and none writes, into which that cluster's NM writes its network's wakes, counted, then the latest one's active waker; \"\" for none (lowered into [nm] wakes and each [[nm_bus]]'s); needs `nm`"),
				k('nm_demand', .str).doc("a CAN signal the node's FB sends, or a node-internal signal its FB writes: each network the node is an NM member of is requested while its bit is set (bit 0 its first CAN bus, bit n the n-th after it with an NM cluster), in place of the boot request (lowered into [nm] demand); needs `nm`"),
				k('built', .boolean).d('true').doc('false: a declaration only — nothing here builds the node (a bench tool blobly_net stands in for, a unit built in a repository of its own); its `nm` is an allocation for its builder, checked for range and uniqueness and lowered into its gen file, with no runtime here. Refused beside a [target] in its ecu.toml (an image built here), and in a composed system'),
				k('trace', .int).doc('its trace node id, unique across the system (checked only, not generated)'),
				sub('diag', .tbl, 'sys_diag').doc('its ISO-TP diagnostic ids, unique across the system by number and format: `{ req, rsp [, ext] }` or `{ addressing = "normal_fixed", sa, ta [, functional_ta] }` — sysgen lowers them into the node\'s [isotp] where that states no ids, and into a routing gateway\'s [[doip.route]]; an [isotp] that states its ids must state these (REQ-TOPO-014); required with `doip`'),
				sub('endpoint', .tbl, 'sys_endpoint').doc('its network identity: the address SOME/IP and DoIP answer at; required on a someip bus member (a plain IP host on the segment too) and on a DoIP entity'),
				sub('doip', .tbl, 'sys_doip').doc('the node is a DoIP entity at its endpoint address (lowered into [doip]; dissolved systems only)'),
			]),
			tbl('sys_diag', '[[node]] diag', 'The node\'s diagnostic allocation, stated one of two ways (as its [isotp] states them): `req` / `rsp` (normal addressing, 11-bit or with `ext` 29-bit), or `addressing = "normal_fixed"` with `sa` / `ta`, from which the 29-bit ids derive. sysgen lowers it into the node\'s [isotp] where that states no ids (a node without an [isotp] runs no server, and gets none) and into the [[doip.route]] of a gateway that routes to it.', [
				k('addressing', .str).d('"normal"').one_of(addressing_formats()).doc('"normal" (req / rsp) or "normal_fixed" (sa / ta: requests 0x18DA<sa><ta>, answers 0x18DA<ta><sa>)'),
				k('req', .int).range(0, i64(isotp.ext_id_max)).hex().doc('the diagnostic request CAN id: 11-bit (0x000..0x7FF) unless ext; refused with normal_fixed'),
				k('rsp', .int).range(0, i64(isotp.ext_id_max)).hex().doc('the diagnostic response CAN id: 11-bit unless ext; refused with normal_fixed'),
				k('ext', .boolean).d('false').doc('req and rsp are 29-bit identifiers; refused with normal_fixed (always 29-bit)'),
				k('sa', .int).range(0, 255).hex().doc('normal_fixed: the node\'s own address (the target address of its requests)'),
				k('ta', .int).range(0, 255).hex().doc('normal_fixed: the tester\'s address (e.g. 0xF1); not sa'),
				k('functional_ta', .int).range(0, 255).hex().doc('normal_fixed: the functional target address (conventionally 0x33) — functional requests on 0x18DB<functional_ta><ta>; absent = none'),
				k('logical', .int).hex().doc('its DoIP logical address behind a DoIP gateway that routes to it (a gateway\'s doip `routes`; 0x0001..0x0DFF or 0x1000..0x7FFF; unique among every logical address); needs an allocation (req and rsp, or sa and ta)'),
			]),
			tbl('sys_endpoint', '[[node]] endpoint', '', [
				k('address', .str).doc('IPv4 dotted quad; unique per segment; a DoIP node needs a host address of its subnet (not its network, broadcast or gateway address — on the default /24: not .0, .1 or .255). Exactly one of `address` / `host`; refused on a segment with a `subnet`'),
				k('host', .int).range(1, 0x7FFFFFFE).doc('the host number on its someip segment\'s `subnet` (50 on 192.168.77.0/24 is 192.168.77.50) — what follows the subnet when it moves; exactly one of `address` / `host`'),
				k('port', .int).range(1, 0xFFFF).doc('the SOME/IP listen port (required on a someip bus, refused with `someip = false`; not 13400 on a DoIP node)'),
				k('someip', .boolean).d('true').doc('false: the node is a plain IP host on its someip segment — an address there that speaks no SOME/IP (an OTA gateway, a backend): no `port`, no `netmask` or `gateway` (unless it serves `doip`), no events, no [someip] lowered; its address, judged as a host of its subnet, still follows the `subnet` and is written to gen-net.env. Only on a node on a someip bus, in a dissolved system'),
				k('netmask', .str).ipv4().d('"255.255.255.0"').doc('the subnet mask the node is brought up on (application and bootloader alike); contiguous, /1../30. With `host` it is the segment subnet\'s, and refused here'),
				k('gateway', .str).ipv4().doc('the default gateway; inside address/netmask and not its network or broadcast address. Absent = the subnet\'s first host, (address & netmask) | 1. Refused with `host` (the segment subnet\'s .1)'),
			]),
			tbl('sys_doip', '[[node]] doip', 'The DoIP entity and its ISO 13400-2 transport policy (one parser for both files: tools/doipcfg; bounds: comm/doip policy.v).', sys_doip_keys()),
			tbl('sys_frame', '[[frame]]', 'A SOME/IP event on a someip bus: its id, its signals and how it is sent. Lowering copies only what it recognises, so an unknown key is refused.', [
				k('name', .str).required_by_model().doc('the event name; unique per bus'),
				k('bus', .str).required_by_model().doc('the someip bus it is on'),
				k('id', .int).range(0x8000, 0xFFFF).hex().required_by_model().doc('the SOME/IP event id (bit 15 set; methods own 0x0001..0x7FFF); unique per bus'),
				k('signals', .str_arr).required_by_model().doc('its payload signals, in packing order; non-empty, all on the same bus'),
				k('group', .str).doc('the multicast group it is sent to, "<address>:<port>" (e.g. "239.77.0.1:30490"): several nodes may then receive it, and a tester on the segment can listen without being one of them; the port is that of the receivers built for a board. Required when more than one node reads the event; absent, it is sent to its one receiver\'s endpoint'),
				sub('tx', .tbl, 'sys_frame_tx').doc('how the producer sends it; absent = cyclic every 100 ms'),
				sub('e2e', .tbl, 'sys_frame_e2e').doc('AUTOSAR E2E Profile 1 trailer'),
			]),
			tbl('sys_frame_tx', '[[frame]] tx', '', [
				k('mode', .str).d('"cyclic"').one_of(eth_tx_modes()).doc('how the producer sends it: periodically, on a change, or both (the event modes SOME/IP generates)'),
				k('cycle_ms', .int).d('100').range(1, 1_000_000).doc('the cadence (ms) of a cyclic or mixed event'),
				k('min_delay_ms', .int).d('0').range(0, 1_000_000).doc('the least gap between two event sends (ms)'),
			]),
			tbl('sys_frame_e2e', '[[frame]] e2e', '', [
				k('data_id', .int).range(0, 0xFFFF).hex().required_by_model().doc('the E2E Data ID (required)'),
				k('counter_pos', .int).range(0, 0xFFFF).doc("the counter's byte: the appended trailer starts at the derived payload size"),
				k('crc_pos', .int).range(0, 0xFFFF).doc("the CRC's byte, right after the counter"),
				k('timeout_ms', .int).range(1, 2147483).doc('the receiver\'s sender-loss timeout (ms), longer than the cycle; required unless mode = "event"'),
			]),
			tbl('sys_route', '[[route]]', 'A gateway route between two buses (dissolution only): set exactly one of `frame` / `signal`.', [
				k('gateway', .str).required_by_model().doc('the node that forwards; it must sit on both buses'),
				k('frame', .str).doc('a raw frame route: the DBC message forwarded as it is (in both DBCs; not on an FD bus); this or `signal`, exactly one'),
				k('signal', .str).doc('a signal route: the [[signal]] decoded on `from` and re-encoded on `to`; this or `frame`, exactly one'),
				k('from', .str).required_by_model().doc('the source bus'),
				k('to', .str).required_by_model().doc('the destination bus'),
			]),
		]
	}
}

// doip_entity_keys: a DoIP entity's address keys (named per file) and its transport policy. The
// policy keys are the same in ecu.toml's [doip] and a system node's `doip` (tools/doipcfg parses
// both); their bounds are comm/doip's, read from there.
// eth_tx_modes: the tx modes an event on an eth bus is generated with — com's TxMode less
// `triggered`, which has no generated trigger path (an ecu.toml eth [[frame]] obeys the same set)
pub fn eth_tx_modes() []string {
	return ['cyclic', 'event', 'mixed']
}

fn doip_entity_keys(logical string, functional string) []Key {
	mut keys := []Key{}
	keys << k(logical, .int).doc("the entity's logical address (0x0001..0x0DFF or 0x1000..0x7FFF); unique")
	keys << k(functional, .int).d('0xE400').range(0xE400, 0xEFFF).hex().doc('the functional address it also answers')
	keys << doip_policy_keys()
	return keys
}

// sys_doip_keys: a system node's `doip` — the entity's keys, and the nodes behind it it routes to
fn sys_doip_keys() []Key {
	// the policy keys stay last: doipcfg's list, in its order (cfgschema_test)
	mut keys := [
		k('routes', .str_arr).doc('the nodes behind this gateway its DoIP routes diagnostics to (REQ-NET-019), at most ${doip.max_routes}: each a CAN node on a bus this node sits on, with a diag `logical`; lowered into [[doip.route]]'),
	]
	keys << doip_entity_keys('logical', 'functional').map(if it.name == 'logical' {
		it.required_by_model()
	} else {
		it
	})
	return keys
}

fn doip_policy_keys() []Key {
	return [
		k('testers', .int_arr).range(doip.tester_first, doip.tester_last).hex().doc('tester addresses allowed to activate routing (at most ${doip.max_testers}); absent = any 0x0E00..0x0FFF'),
		k('activation_types', .int_arr).d('[0x00]').doc('routing activation types served: 0x00, 0x01, 0xE1..0xFF (at most ${doip.max_act_types})'),
		k('initial_inactivity_ms', .int).d('${doip.initial_inactivity_ms}').range(doip.initial_inactivity_min_ms, doip.initial_inactivity_max_ms).doc('T_TCP_Initial_Inactivity: time to activate after the TCP connect (ms); <= general_inactivity_ms'),
		k('general_inactivity_ms', .int).d('${doip.general_inactivity_ms}').range(doip.general_inactivity_min_ms, doip.general_inactivity_max_ms).doc('T_TCP_General_Inactivity: idle timeout once activated (ms)'),
		k('announce_count', .int).d('${doip.announce_count}').range(0, doip.announce_count_max).doc('A_DoIP_Announce_Num: vehicle announcements at start-up'),
		k('announce_interval_ms', .int).d('${doip.announce_interval_ms}').range(doip.announce_interval_min_ms, doip.announce_interval_max_ms).doc('A_DoIP_Announce_Interval (ms); count x interval at most ${doip.announce_total_max_ms} ms'),
		k('route_level', .int).d('${doip.route_level}').range(1, uds.max_security_level).doc('a gateway\'s: the security level of its own server a tester must have unlocked over the network before it routes to the nodes behind it (REQ-NET-020); one its [uds] serves'),
		k('allow_bench_key', .boolean).d('false').doc('unlock with one of blobly_net\'s PUBLIC bench keys over the network — the 0x27 reference key or the 0x29 dev tester key — a bench posture, opted into by name; required (true) when [uds] security_key = "reference" or an auth_keys entry is "reference"'),
	]
}
