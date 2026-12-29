module sysmodel

import os
import tools.cfgschema

// The system schema's `required` rows are pinned to what sysmodel REFUSES when the key is absent
// (the ecucheck rows were pinned the same way when specs() moved into the schema): each key of
// examples/system_full/system.toml is dropped in turn and the system validated as syscheck does.
// A key whose absence is refused must be a required row — or be listed below as CONDITIONAL, with
// the condition, which its description states too — and a required row must be refused. Every
// row is accounted for: dropped here, or named as absent from the fixture.

// conditional: refused when dropped from THIS fixture, because of a condition it meets
const conditional = {
	'sys_bus.interface':        "a gateway's NM bus is matched by interface"
	'sys_bus.kind':             'a bus with `service` must be someip'
	'sys_bus.dbc':              'a CAN bus carrying a [[signal]]'
	'sys_bus.service':          'kind = "someip"'
	'sys_bus.version':          'kind = "someip" in a dissolved system'
	'sys_bus_nm.peers':         'a member allocates an `nm` id'
	'sys_node.nm':              'a threadx member of an NM bus'
	'sys_node.built':           'the node allocates `nm` and is no threadx target with a [telemetry] bus'
	'sys_node.diag':            'the node declares `doip`'
	'sys_endpoint.port':        'the node is on a someip bus'
	'sys_endpoint.someip':      'the node gives no port and exchanges no event (a plain IP host)'
	'sys_endpoint.host':        'the endpoint gives no `address`'
	'sys_bus.subnet':           'a member gives its endpoint `host`'
	'sys_doip.allow_bench_key': 'the node uses [uds] security_key = "reference"'
	'sys_doip.routes':          'a node declares a diag `logical` (a gateway must route to it)'
	'sys_node.doip':            'a node declares a diag `logical` (its gateway routes to it over DoIP)'
	'sys_diag.logical':         'a gateway names the node in its doip `routes`'
	'sys_diag.req':             "the node has an [isotp], which serves on its allocation (REQ-TOPO-014)"
	'sys_diag.rsp':             "the node has an [isotp], which serves on its allocation (REQ-TOPO-014)"
	'sys_frame_e2e.timeout_ms': 'the event is not mode = "event"'
	'sys_node.endpoint':        'a member of a someip bus, or a DoIP entity'
	'sys_route.signal':         'exactly one of frame / signal'
}

// absent: rows the fixture does not exercise (no instance to drop)
const absent = ['sys_bus.bitrate', 'sys_bus_nm.repeat_ms', 'sys_bus_nm.wait_sleep_ms',
	'sys_doip.functional', 'sys_doip.activation_types', 'sys_doip.initial_inactivity_ms',
	'sys_doip.general_inactivity_ms', 'sys_doip.announce_count', 'sys_doip.announce_interval_ms',
	'sys_doip.route_level',
	'sys_route.frame', 'sys_endpoint.netmask', 'sys_endpoint.gateway', 'sys_endpoint.address',
	'sys_diag.addressing', 'sys_diag.ext', 'sys_diag.sa', 'sys_diag.ta', 'sys_diag.functional_ta']

struct Drop {
	row  string // ctx.key
	find string
	repl string
}

// line: drop `key = …` from the first table under `header`
fn line(row string, header string, key string, text string) Drop {
	h := text.index('\n${header}\n') or { panic('fixture has no ${header}') }
	for l in text[h + 1..].split('\n')[1..] {
		if l.starts_with('[') {
			break
		}
		if l.starts_with('${key} ') || l.starts_with('${key}=') {
			return Drop{row, '${header}\n' + text[h + header.len + 2..].all_before(l) + l + '\n', '${header}\n' + text[h + header.len + 2..].all_before(l)}
		}
	}
	panic('fixture has no ${key} under ${header}')
}

fn fixture_dir() string {
	dir := os.join_path(os.temp_dir(), 'sysmodel_required_${os.getpid()}')
	src := os.join_path(@VMODROOT, 'examples', 'system_full')
	os.mkdir_all(dir) or { panic(err) }
	for f in os.ls(src) or { [] } {
		if f.ends_with('.dbc') {
			os.cp(os.join_path(src, f), os.join_path(dir, f)) or { panic(err) }
		}
	}
	for n in os.ls(os.join_path(src, 'nodes')) or { [] } {
		e := os.join_path(src, 'nodes', n, 'ecu.toml')
		if os.exists(e) {
			os.mkdir_all(os.join_path(dir, 'nodes', n)) or { panic(err) }
			os.cp(e, os.join_path(dir, 'nodes', n, 'ecu.toml')) or { panic(err) }
		}
	}
	return dir
}

// refused: the errors syscheck reports for this system.toml text
fn refused(dir string, text string) []string {
	path := os.join_path(dir, 'system.toml')
	os.write_file(path, text) or { panic(err) }
	mut s := parse_system(path) or { return [err.msg()] }
	dissolved := s.signals.len > 0 || s.routes.len > 0 || s.frames.len > 0 || s.nodes.any(it.has_endpoint)
	mut out := if dissolved { s.load_nodes_partial() } else { s.load_nodes() }
	issues := if dissolved { validate_system_gen(s) } else { validate_system(s) }
	for i in issues {
		if i.severity == .error {
			out << i.msg
		}
	}
	return out
}

fn test_a_required_row_is_exactly_a_key_sysmodel_refuses_to_miss() {
	dir := fixture_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	gw_tx := 'tx      = { mode = "cyclic", cycle_ms = 1000 }\n'
	// system_full protects no event of its own: its first one is, here
	text := os.read_file(os.join_path(@VMODROOT, 'examples', 'system_full', 'system.toml')) or {
		panic(err)
	}.replace_once(gw_tx, gw_tx + 'e2e     = { data_id = 0x21, counter_pos = 4, crc_pos = 5, timeout_ms = 3000 }\n')
	assert refused(dir, text) == [], 'the fixture itself is refused'
	mut drops := []Drop{}
	for k in ['interface', 'fd', 'dbc'] {
		drops << line('sys_bus.${k}', '[bus.can_net]', k, text)
	}
	for k in ['kind', 'service', 'version', 'subnet'] {
		drops << line('sys_bus.${k}', '[bus.eth_net]', k, text)
	}
	for k in ['peers', 'msg_cycle_ms', 'timeout_ms'] {
		drops << line('sys_bus_nm.${k}', '[bus.can_net.nm]', k, text)
	}
	for k in ['name', 'fields', 'producer', 'bus', 'frame', 'cycle_ms'] {
		drops << line('sys_signal.${k}', '[[signal]]', k, text)
	}
	drops << Drop{'sys_signal.rx_timeout_ms', 'frame         = "PowerModeFrame"\ncycle_ms      = 100\nrx_timeout_ms = 300\n', 'frame         = "PowerModeFrame"\ncycle_ms      = 100\n'}
	for k in ['name', 'ecu', 'buses', 'nm', 'trace', 'diag', 'endpoint', 'doip'] {
		drops << line('sys_node.${k}', '[[node]]', k, text)
	}
	for k in ['name', 'bus', 'id', 'signals', 'tx', 'e2e'] {
		drops << line('sys_frame.${k}', '[[frame]]', k, text)
	}
	for k in ['gateway', 'signal', 'from', 'to'] {
		drops << line('sys_route.${k}', '[[route]]', k, text)
	}
	// inline tables: the first node's endpoint / doip / diag, the first frame's tx / e2e
	drops << Drop{'sys_endpoint.host', 'endpoint = { host = 50, port', 'endpoint = { port'}
	drops << Drop{'sys_endpoint.port', 'host = 50, port = 30490 }', 'host = 50 }'}
	drops << Drop{'sys_endpoint.someip', 'host = 52, someip = false }', 'host = 52 }'}
	drops << Drop{'sys_node.built', 'nm       = 0x14\nbuilt    = false\n', 'nm       = 0x14\n'}
	drops << Drop{'sys_doip.logical', 'doip     = { logical = 0x07A0, ', 'doip     = { '}
	drops << Drop{'sys_doip.testers', 'testers = [0x0E00], ', ''}
	drops << Drop{'sys_doip.allow_bench_key', ', allow_bench_key = true }', ' }'}
	drops << Drop{'sys_doip.routes', 'routes = ["h723_node"], ', ''}
	drops << Drop{'sys_node.nm_demand', 'nm_demand = "NmDemand"\n', ''}
	drops << Drop{'sys_node.nm_requesters', 'nm_requesters = ["NmHeard", "NmHeardE"]\n', ''}
	drops << Drop{'sys_node.nm_wakes', 'nm_wakes = ["NmWoke", "NmWokeE"]\n', ''}
	drops << Drop{'sys_diag.logical', 'rsp = 0x7C8, logical = 0x07C0 }', 'rsp = 0x7C8 }'}
	drops << Drop{'sys_diag.req', 'diag     = { req = 0x7A0, rsp', 'diag     = { rsp'}
	drops << Drop{'sys_diag.rsp', 'req = 0x7A0, rsp = 0x7A8 }', 'req = 0x7A0 }'}
	drops << Drop{'sys_frame.group', 'group   = "239.77.0.1:30490"\n', ''}
	drops << Drop{'sys_frame_tx.mode', 'tx      = { mode = "cyclic", cycle_ms = 1000 }', 'tx      = { cycle_ms = 1000 }'}
	drops << Drop{'sys_frame_tx.cycle_ms', 'tx      = { mode = "cyclic", cycle_ms = 1000 }', 'tx      = { mode = "cyclic" }'}
	drops << Drop{'sys_frame_tx.min_delay_ms', 'cycle_ms = 1000, min_delay_ms = 100 }', 'cycle_ms = 1000 }'}
	drops << Drop{'sys_frame_e2e.data_id', 'e2e     = { data_id = 0x21, ', 'e2e     = { '}
	drops << Drop{'sys_frame_e2e.counter_pos', 'counter_pos = 4, ', ''}
	drops << Drop{'sys_frame_e2e.crc_pos', 'crc_pos = 5, ', ''}
	drops << Drop{'sys_frame_e2e.timeout_ms', 'crc_pos = 5, timeout_ms = 3000 }', 'crc_pos = 5 }'}

	mut seen := map[string]bool{}
	for d in drops {
		assert text.contains(d.find), '${d.row}: the fixture has no `${d.find}`'
		seen[d.row] = true
		ctx := d.row.all_before('.')
		row := cfgschema.system.key(ctx, d.row.all_after('.'))
		e := refused(dir, text.replace_once(d.find, d.repl))
		if row.required {
			assert e.len > 0, '${d.row} is a required row, but a system without it is accepted'
		} else if e.len > 0 {
			assert d.row in conditional, '${d.row}: its absence is refused (${e[0]}) — mark the row required, or list the condition'
		} else {
			assert d.row !in conditional, '${d.row} is listed conditional but its absence is accepted'
		}
	}
	// the sections themselves: a system with no bus or no node is not one
	assert cfgschema.system.key('sys_top', 'bus').required && cfgschema.system.key('sys_top', 'node').required
	e := check_topology_wellformed(System{}).map(it.msg)
	assert e.any(it.starts_with('no [bus.*] declared')) && e.any(it.starts_with('no [[node]] declared'))
	// every row is accounted for
	for t in cfgschema.system.tables {
		for k in t.keys {
			r := '${t.ctx}.${k.name}'
			if t.ctx == 'sys_top' || r == 'sys_bus.nm' {
				// sections, checked above (a bus's nm cluster is optional)
				continue
			}
			assert r in seen || r in absent, '${r} is neither dropped from the fixture nor listed absent'
			if r in absent {
				assert !k.required, '${r} is required but never exercised'
			}
		}
	}
}

// an endpoint's subnet keys are read from the file and judged there (tools/netcfg); the rows are
// optional, so their only test of absence is the fixture above, which has neither
fn test_an_endpoint_subnet_is_read_and_checked() {
	dir := fixture_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	// the fixture in its literal-address form: no segment subnet, each `host` its address
	text := os.read_file(os.join_path(@VMODROOT, 'examples', 'system_full', 'system.toml')) or {
		panic(err)
	}.replace_each(['subnet  = "192.168.77.0/24"\n', '', '{ host = 50,', '{ address = "192.168.0.50",',
		'{ host = 190,', '{ address = "192.168.0.190",',
		'{ host = 52,', '{ address = "192.168.0.52",'])
	ep := 'endpoint = { address = "192.168.0.50", port = 30490 }'
	assert text.contains(ep)
	with := fn [text, ep] (keys string) string {
		return text.replace_once(ep, 'endpoint = { address = "192.168.0.50", port = 30490, ${keys} }')
	}
	good := with('netmask = "255.255.0.0", gateway = "192.168.3.1"')
	assert refused(dir, good) == []
	path := os.join_path(dir, 'system.toml')
	os.write_file(path, good) or { panic(err) }
	s := parse_system(path) or { panic(err) }
	n := s.nodes.filter(it.name == 'h735_node')[0]
	assert n.endpoint_netmask or { '' } == '255.255.0.0'
	assert n.endpoint_gateway or { '' } == '192.168.3.1'
	for keys, want in {
		'netmask = "255.255.255.1"':  'not a contiguous mask'
		'netmask = 24':               'endpoint `netmask` must be a string'
		'gateway = "10.0.0.1"':       'gateway "10.0.0.1" is not on the subnet 192.168.0.0/255.255.255.0'
		'gateway = "192.168.0.0"':    'is the network address of'
		'gateway = "192.168.0.255"':  'is the broadcast address of'
		'gateway = "192.168.0.50"':   'is its own gateway'
	} {
		e := refused(dir, with(keys))
		assert e.any(it.contains(want)), '${keys}: ${e}'
	}
}

// `someip` is read as the boolean it must be: system_full's OTA gateway parses as a plain IP host,
// and a value that is not a boolean is refused rather than read as either answer
fn test_the_someip_key_is_read_from_the_file() {
	dir := fixture_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	text := os.read_file(os.join_path(@VMODROOT, 'examples', 'system_full', 'system.toml')) or {
		panic(err)
	}
	path := os.join_path(dir, 'system.toml')
	os.write_file(path, text) or { panic(err) }
	s := parse_system(path) or { panic(err) }
	gw := s.nodes.filter(it.name == 'mp257_node')[0]
	assert gw.ip_host() && !gw.has_port
	assert s.nodes.filter(it.name != 'mp257_node').all(!it.ip_host())
	// a value that is not a boolean is that one error, not also a member with no port or event
	e := refused(dir, text.replace_once('host = 52, someip = false', 'host = 52, someip = "false"'))
	assert e == ['node "mp257_node": endpoint `someip` must be a boolean — false makes the node a plain IP host on its segment'], e.str()
}

// @verifies REQ-TOPO-004
// `built = false` is read as the boolean it must be, and lets a node built elsewhere hold an NM
// allocation: system_full's mp257_node, a Linux box on can_net's cluster. The allocation is still held to
// the cluster's range and to uniqueness; only the runtime this repository would give it is not asked.
fn test_a_node_built_elsewhere_may_hold_an_nm_allocation() {
	dir := fixture_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	text := os.read_file(os.join_path(@VMODROOT, 'examples', 'system_full', 'system.toml')) or {
		panic(err)
	}
	path := os.join_path(dir, 'system.toml')
	os.write_file(path, text) or { panic(err) }
	s := parse_system(path) or { panic(err) }
	elsewhere := s.nodes.filter(!it.built).map(it.name)
	assert elsewhere == ['tester_node', 'chassis_node', 'mp257_node'], elsewhere.str()
	mp257_node := s.nodes.filter(it.name == 'mp257_node')[0]
	assert mp257_node.has_nm_alloc && mp257_node.nm == 0x14
	alloc := 'nm       = 0x14\nbuilt    = false\n'
	// built here, the same allocation has no runtime
	e := refused(dir, text.replace_once(alloc, 'nm       = 0x14\n'))
	assert e.any(it.contains('node "mp257_node": is on an NM cluster but is not a threadx target')), e.str()
	// the allocation is still one of the cluster's: unique, and inside its peers
	e2 := refused(dir, text.replace_once(alloc, 'nm       = 0x12\nbuilt    = false\n'))
	assert e2.any(it.contains('NM id 0x12 shared by "h755_node" and "mp257_node"')), e2.str()
	e3 := refused(dir, text.replace_once(alloc, 'nm       = 0x40\nbuilt    = false\n'))
	assert e3.any(it.contains('node "mp257_node": derived alive id 0x540')), e3.str()
	// a value that is not a boolean is refused rather than read as either answer
	e4 := refused(dir, text.replace_once(alloc, 'nm       = 0x14\nbuilt    = "no"\n'))
	assert e4.any(it.contains('node "mp257_node": `built` must be a boolean')), e4.str()
	// a node with a [target] is an image built here, whatever its [[node]] says
	e5 := refused(dir, text.replace_once('nm    = 0x12\n', 'nm    = 0x12\nbuilt = false\n'))
	assert e5.any(it.contains('node "h755_node": `built = false` beside a [target]')), e5.str()
}
