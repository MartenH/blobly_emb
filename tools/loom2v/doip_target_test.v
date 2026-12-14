module main

import os
import tools.sysmodel

// [doip] (gen_doip.v): the node's one diagnostic server reachable over DoIP too — what the
// generator wires into the comm thread and boot, and what it refuses. Runs the real generator on
// testdata/threadx_node (a ThreadX node config, test input) with a connection and [doip] appended
// (a refusal is a panic, which cannot be caught in-process).
// @verifies REQ-NET-012 (the build half: no service that changes ECU state is reachable over IP
// without a security level — comm/diag's tests show the unlock that level asks for is the network's own)

const fixture_dir = os.join_path(@DIR, 'testdata', 'threadx_node')

// a service table gating the one state-changing service that config performs (0x11; no fault
// memory, so no 0x14/0x85), as every [doip] node must (REQ-NET-012)
const doip_uds = tt_nvm + '
[uds.services]
"0x10" = {}
"0x11" = { sessions = ["extended"], security = 1 }
"0x22" = {}
"0x27" = {}
"0x2E" = {}
"0x3E" = {}
'

// the same table with the reset gated by session alone (and no 0x27: nothing would need it)
const doip_open_reset = doip_conn.replace('"0x11" = { sessions = ["extended"], security = 1 }',
	'"0x11" = { sessions = ["extended"] }').replace('"0x27" = {}\n', '')

const doip_conn = doip_uds + '
[isotp]
bus           = "can0"
rx_id         = 0x7B0
tx_id         = 0x7B8
functional_id = 0x7DF

[[did]]
id    = 0xF190
ascii = "BLOBLYH735THREADX"

[doip]
address         = "192.168.0.50"
logical_address = 0x07B0
'

// [nvm]: a ThreadX node that performs 0x27 keeps its failed-key state in the journal, so a gated
// config declares it (REQ-DIAG-066); with no journal writer it generates nothing
const tt_nvm = '
[nvm]
min_write_ms   = 1000
sector_records = 4096
'

fn doip_loom2v() string {
	return sysmodel.tool_binary('loom2v') or { panic(err) }
}

// generate runs loom2v on the fixture's config with `extra` appended: exit code, output, glue
fn generate(name string, extra string) (int, string, string) {
	code, out, glue, _ := generate_mk(name, extra)
	return code, out, glue
}

// generate_mk is generate, with the gen/loom_build.mk it wrote
fn generate_mk(name string, extra string) (int, string, string, string) {
	return generate_src(name, fn (s string) string {
		return s
	}, extra)
}

// generate_without_nm is generate on the fixture with its [nm] left out (the bus it runs NM on is
// the only one with frames to collide with)
fn generate_without_nm(name string, extra string) (int, string, string) {
	code, out, glue, _ := generate_src(name, fn (s string) string {
		start := s.index('\n[nm]\n') or { return s }
		end := s[start + 1..].index('\n[') or { return s[..start] }
		return s[..start] + s[start + 1 + end..]
	}, extra)
	return code, out, glue
}

// generate_src is generate_mk on the fixture's config as `edit` changes it
fn generate_src(name string, edit fn (string) string, extra string) (int, string, string, string) {
	tmp := os.join_path(os.temp_dir(), 'doip_target_${name}_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	ex := fixture_dir
	os.mkdir_all(tmp) or { panic(err) }
	ecu := os.join_path(tmp, 'ecu.toml')
	src := edit(os.read_file(os.join_path(ex, 'ecu.toml')) or { panic(err) })
	os.write_file(ecu, src + extra) or { panic(err) }
	dbc := os.join_path(tmp, 'bus.dbc')
	os.cp(os.join_path(ex, 'bus.dbc'), dbc) or { panic(err) }
	glue := os.join_path(tmp, 'gen.v')
	r := os.exec([doip_loom2v(), ecu, dbc, os.join_path(tmp, 'sig.v'), os.join_path(tmp, 'ports.v'),
		glue, os.join_path(tmp, 'manifest.csv')])
	return r.exit_code, r.output, os.read_file(glue) or { '' }, os.read_file(os.join_path(tmp,
		'loom_build.mk')) or { '' }
}

// generate_ecu runs loom2v on `ecu` alone (the fixture's DBC beside it)
fn generate_ecu(name string, ecu_text string) (int, string, string, string) {
	tmp := os.join_path(os.temp_dir(), 'doip_target_${name}_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(tmp) or { panic(err) }
	ecu := os.join_path(tmp, 'ecu.toml')
	os.write_file(ecu, ecu_text) or { panic(err) }
	dbc := os.join_path(tmp, 'bus.dbc')
	os.cp(os.join_path(fixture_dir, 'bus.dbc'), dbc) or { panic(err) }
	glue := os.join_path(tmp, 'gen.v')
	r := os.exec([doip_loom2v(), ecu, dbc, os.join_path(tmp, 'sig.v'), os.join_path(tmp, 'ports.v'),
		glue, os.join_path(tmp, 'manifest.csv')])
	return r.exit_code, r.output, os.read_file(glue) or { '' }, os.read_file(os.join_path(tmp,
		'loom_build.mk')) or { '' }
}

fn test_the_comm_thread_serves_doip_from_the_mailbox() {
	code, out, glue := generate('doip_ok', doip_conn)
	assert code == 0, out
	assert glue.contains('import comm.doip')
	// sized by the node's [isotp] max_message (520 when not configured), literal: 12 + 520, 25 + 520
	for g in ['g_doip      doip.Server', 'g_doip_buf  [532]u8', 'g_doip_in   [532]u8',
		'g_doip_out  [545]u8', 'g_doip_req  [520]u8', 'g_doip_resp [520]u8',
		'g_doip.bind(&g_doip_buf[0], 520)', 'C.doip_mb_init(&g_doip_req[0], 520, &g_doip_resp[0], 520)',
		'fn C.doip_mb_init(&u8, int, &u8, int)'] {
		assert glue.contains(g), g
	}
	// the TCP seed before the loop; each pass: housekeep, what the doip thread reported, then the
	// request in the mailbox — served by the ONE server, ahead of the CAN drain
	steps := [
		'C.doip_net_seed(doip_seed)',
		'g_diag.housekeep(',
		'// pass: remote', // the DoIP step of comm_pass_order, ahead of the drain
		'doipnet.serve_mailbox(mut g_diag, &g_doip_req[0], &g_doip_resp[0])',
		// a 0x28 that arrived over DoIP gates this pass's drain (R5)
		'st.rxg.sample(g_diag.server.rx_enabled()',
		'// pass: drain',
		'for ch.recv(mut rx) {',
	]
	mut at := -1
	for step in steps {
		i := glue[at + 1..].index(step) or {
			assert false, 'step "${step}" missing or out of order (after offset ${at})'
			return
		}
		at = at + 1 + i
	}
	// boot: the identity before any thread runs (DID 0xF190 is the VIN), then NetX; the IP thread
	// at the comm thread's priority, the doip threads just below it
	assert glue.contains('g_doip.entity_addr = u16(0x7b0)')
	assert glue.contains('g_doip.vin[0] = u8(0x42)') && glue.contains('g_doip.vin[16] = u8(0x58)')
	assert !glue.contains("'BLOBLYH735THREADX'"), 'a string in the generated runtime'
	assert glue.contains('g_doip.serve.answer = doipnet.answer')
	// below every application thread: the fixture's lowest is ctrl_slow at 13
	assert glue.contains("C.doip_net_create(c'192.168.0.50', u32(14), u32(15))")
	assert !glue.contains('functional_addr'), 'the default functional address is comm/doip\'s'
	// a reset waits for the CAN controller, then for DoIP answers still in TCP's transmit queue
	can_wait := glue.index('diag.wire_drain(mut ch') or { -1 }
	tcp_wait := glue.index('doipnet.drain_tx(diag_now_us)') or { -1 }
	reset := glue.index('\t\t\tC.diag_sys_reset()') or { -1 } // the call, not its declaration
	assert can_wait >= 0 && can_wait < tcp_wait && tcp_wait < reset
	// 0x27 (the 0x11 gate) declares the TRNG seam, which the TCP seed shares
	assert glue.contains('fn C.diag_sa_seed(&u8, int) int')
	// trace: the three threads bound in manifest order
	assert glue.contains('C.trace_bind_thread(C.doip_net_tcb(0)) // NetX IP thread')
	assert glue.contains('C.trace_bind_thread(C.doip_net_tcb(2)) // doip-svc')
}

// the ISO 13400-2 transport policy left out: comm/doip's defaults — any tester address, activation
// type 0x00 only (no list is generated), 2 s / 5 min inactivity, 3 announcements 500 ms apart —
// and the UDP side answers with the TCP socket count for entity status
fn test_an_unconfigured_policy_takes_the_iso_defaults() {
	code, out, glue := generate('doip_defaults', doip_conn)
	assert code == 0, out
	assert glue.contains('C.doip_net_timers(u32(2000), u32(300000))'), glue
	assert glue.contains('doipnet.run(mut g_doip, 3, 500, &g_doip_in[0], &g_doip_out[0])')
	assert !glue.contains('g_doip.n_testers') && !glue.contains('g_doip.n_act_types')
	assert glue.contains("@[export: 'blobly_doip_udp']")
	assert glue.contains('return doipnet.udp(&g_doip, req, n, resp)')
	// the timers are set before the threads that read them exist
	t := glue.index('C.doip_net_timers(') or { -1 }
	c := glue.index("C.doip_net_create(c'") or { -1 }
	assert t >= 0 && t < c
}

fn test_a_configured_policy_is_generated_into_the_entity() {
	code, out, glue := generate('doip_policy', doip_conn + 'testers = [0x0E80, 0x0F00]\n' +
		'activation_types = [0x00, 0xE1]\ninitial_inactivity_ms = 1000\ngeneral_inactivity_ms = 60000\n' +
		'announce_count = 5\nannounce_interval_ms = 200\n')
	assert code == 0, out
	for want in ['g_doip.testers[0] = u16(0xe80)', 'g_doip.testers[1] = u16(0xf00)',
		'g_doip.n_testers = 2', 'g_doip.act_types[0] = u8(0x0)', 'g_doip.act_types[1] = u8(0xe1)',
		'g_doip.n_act_types = 2', 'C.doip_net_timers(u32(1000), u32(60000))',
		'doipnet.run(mut g_doip, 5, 200, &g_doip_in[0], &g_doip_out[0])'] {
		assert glue.contains(want), want
	}
	// no announcements: discovery by identification request only
	c0, o0, g0 := generate('doip_quiet', doip_conn + 'announce_count = 0\n')
	assert c0 == 0, o0
	assert g0.contains('doipnet.run(mut g_doip, 0, 500, &g_doip_in[0], &g_doip_out[0])'), g0
}

fn test_a_policy_the_entity_cannot_serve_is_refused() {
	nine := '[' + []string{len: 9, init: '0x${(0x0E00 + index).hex()}'}.join(', ') + ']'
	cases := {
		'not_tester':   'testers = [0x0E00, 0x0001]\n'
		'tester_twice': 'testers = [0x0E00, 0x0E00]\n'
		'nine_testers': 'testers = ${nine}\n'
		'no_types':     'activation_types = []\n'
		'central_sec':  'activation_types = [0xE0]\n'
		'reserved':     'activation_types = [0x02]\n'
		'type_twice':   'activation_types = [0x00, 0x00]\n'
		'initial_low':  'initial_inactivity_ms = 50\n'
		'general_high': 'general_inactivity_ms = 3600001\n'
		'initial_long': 'initial_inactivity_ms = 20000\ngeneral_inactivity_ms = 10000\n'
		'ann_many':     'announce_count = 11\n'
		'ann_fast':     'announce_interval_ms = 5\n'
		'ann_long':     'announce_count = 4\nannounce_interval_ms = 3000\n' // 12 s before the first tester
		'no_testers':   'testers = []\n' // would read as "any"
		'float_timer':  'general_inactivity_ms = 60000.5\n'
		'wide_tester':  'testers = [0x100000E00]\n' // narrowed to 32 bits it would be 0x0E00
	}
	for name, extra in cases {
		code, out, _ := generate('doip_pol_${name}', doip_conn + extra)
		assert code != 0, 'loom2v accepted [doip] policy case ${name}'
		assert out.contains('[doip]'), '${name}: ${out}'
	}
}

fn test_a_doip_config_that_cannot_be_served_is_refused() {
	cases := {
		'no_server':  doip_conn.all_after('ascii = "BLOBLYH735THREADX"\n')
		'tester_la':  doip_conn.replace('logical_address = 0x07B0', 'logical_address = 0x0E80')
		'bad_ip':     doip_conn.replace('"192.168.0.50"', '"192.168.0"')
		'short_vin':  doip_conn.replace('BLOBLYH735THREADX', 'BLOBLYH735THREAD')
		'func_range': doip_conn + 'functional_address = 0x1234\n'
		// REQ-NET-012: a write reachable over IP needs a security level
		'open_write': doip_conn.replace('[doip]', '[[did]]\nid    = 0x0102\nbytes = "00"\nwrite = { session = ["extended"] }\n\n[doip]')
		// ...and so does any other change of ECU state: a reset gated by session alone,
		'open_reset': doip_open_reset
		// or the default table, which serves 0x11 to anyone
		'no_table':   doip_conn.all_after(doip_uds)
	}
	for name, extra in cases {
		code, out, _ := generate('doip_${name}', extra)
		assert code != 0, 'loom2v accepted [doip] case ${name}'
		assert out.contains('[doip]'), '${name}: ${out}'
	}
	// gated, the same write is accepted
	gated := doip_conn.replace('[doip]', '[[did]]\nid    = 0x0102\nbytes = "00"\nwrite = { session = ["extended"], security = 1 }\n\n[doip]')
	code, out, _ := generate('doip_gated', gated)
	assert code == 0, out
	// a table that leaves the reset out serves nothing that changes state: nothing to gate
	no_reset := doip_conn.replace('"0x11" = { sessions = ["extended"], security = 1 }\n', '').replace('"0x27" = {}\n',
		'')
	c2, o2, _ := generate('doip_no_reset', no_reset)
	assert c2 == 0, o2
}

// the gate on a state-changing service is the network tester's 0x27 level, wired into the table
fn test_a_doip_nodes_reset_is_gated_in_its_service_table() {
	code, out, glue := generate('doip_reset_gate', doip_conn)
	assert code == 0, out
	assert glue.contains('uds.Service{sid: 0x11, sessions: 0x04, security: 1}'), glue
	c2, o2, _ := generate('doip_open_reset', doip_open_reset)
	assert c2 != 0 && o2.contains('[uds] services 0x11 changes ECU state but needs no security level'), o2
	c3, o3, _ := generate('doip_no_table', doip_conn.all_after(doip_uds))
	assert c3 != 0 && o3.contains('has no [uds] services table'), o3
}

// a gated 0x2E row gates every write behind it (comm/uds checks the row before the DID), so a
// writable DID needs no level of its own there
fn test_a_gated_write_service_gates_its_dids() {
	row := '"0x2E" = { sessions = ["extended"], security = 1 }'
	did := '[[did]]\nid    = 0x0102\nbytes = "00"\nwrite = { session = ["extended"] }\n\n[doip]'
	code, out, glue := generate('doip_2e_row', doip_conn.replace('"0x2E" = {}', row).replace('[doip]',
		did))
	assert code == 0, out
	assert glue.contains('uds.Service{sid: 0x2e, sessions: 0x04, security: 1}'), glue
}

// blobly_net's reference key is public: over the network only by name (allow_bench_key), and the
// name means nothing without the key
fn test_the_public_bench_key_over_ip_is_allowed_only_by_name() {
	keyed := '\n[uds]\nsecurity_key = "reference"\n' + doip_conn
	code, out, _ := generate('doip_bench_key', keyed)
	assert code != 0 && out.contains('PUBLIC bench key'), out
	c2, o2, _ := generate('doip_bench_ok', keyed + 'allow_bench_key = true\n')
	assert c2 == 0, o2
	c3, o3, _ := generate('doip_bench_none', doip_conn + 'allow_bench_key = true\n')
	assert c3 != 0 && o3.contains('it would mean nothing'), o3
	c4, o4, _ := generate('doip_bench_bad', keyed + 'allow_bench_key = "yes"\n')
	assert c4 != 0 && o4.contains('must be true or false'), o4
}

// REQ-NET-012 / REQ-DIAG-126: a [doip] node that unlocks by 0x29 — the dev tester key ("reference")
// is a PUBLIC bench key over the network like 0x27's reference key, allowed only by name, and the
// name means nothing beside a tester's own key; the generated comm thread pushes the 0x29 proof's
// owed answer (its 0x78, then the verdict) to the DoIP tester, with no routine on the node.
// @verifies REQ-NET-012 REQ-DIAG-126 REQ-DIAG-122
fn test_an_authenticating_doip_node_takes_the_dev_key_only_by_name() {
	auth := '\n[uds]\naccess = "authentication"\nauth_keys = { "1" = "reference" }\n' +
		doip_conn.replace('"0x27" = {}', '"0x29" = {}')
	code, out, _ := generate('doip_auth_ref', auth)
	assert code != 0 && out.contains('auth_keys names "reference"') && out.contains('PUBLIC dev tester key'), out
	c2, o2, g2 := generate('doip_auth_ref_ok', auth + 'allow_bench_key = true\n')
	assert c2 == 0, o2
	for want in ['g_diag_push [doipnet.push_max]u8', 'g_diag.push_step(&g_diag_push[0], doipnet.push_max)',
		'g_diag.pushed(doipnet.push_resp(&g_diag_push[0], push_n))', 'g_diag.push_sent()'] {
		assert g2.contains(want), 'missing: ${want}'
	}
	other := '03a107bff3ce10be1d70dd18e74bc09967e4d6309ba50d5f1ddc8664125531b8'
	own := auth.replace('"1" = "reference"', '"1" = "${other}"')
	c3, o3, g3 := generate('doip_auth_own', own)
	assert c3 == 0, o3
	assert g3.contains('g_diag_push [doipnet.push_max]u8')
	c4, o4, _ := generate('doip_auth_own_bench', own + 'allow_bench_key = true\n')
	assert c4 != 0 && o4.contains('it would mean nothing'), o4
	// a seed-key [doip] node with no routine owes no answer: nothing to push
	c5, o5, g5 := generate('doip_no_push', doip_conn)
	assert c5 == 0, o5
	assert !g5.contains('g_diag_push'), 'a node that can owe no answer pushes'
}

// the [doip] address is a host of its subnet (tools/netcfg): on the default /24 not .0, .1 or .255
// (driver/eth/netx_up.c's network, broadcast and gateway addresses), on a configured one its own
fn test_the_doip_address_is_a_host_of_its_subnet() {
	for bad in ['192.168.0', '192.168..50', '1.2.3.0050', '192.168.0.0', '192.168.0.1', '192.168.0.255'] {
		code, out, _ := generate('doip_addr', doip_conn.replace('"192.168.0.50"', '"${bad}"'))
		assert code != 0 && out.contains('[doip] address "${bad}" is not'), '${bad}: ${out}'
	}
	code, out, _ := generate('doip_addr_16', doip_conn.replace('"192.168.0.50"', '"192.168.0.255"') +
		'netmask = "255.255.0.0"\n')
	assert code == 0, out
}

// the node's subnet: absent, nothing reaches the compiler and driver/eth's /24 with its .1 gateway
// stands (so the image is the one it was before the keys existed); configured, the values reach the
// application's network sources and LOOM_NET_ADDR_DEFS, which boot/boot.mk adds to the bootloader's
fn test_the_subnet_reaches_the_network_sources() {
	code, out, _, mk := generate_mk('net_default', doip_conn)
	assert code == 0, out
	assert mk.contains('LOOM_NET_ADDR_DEFS :=\nLOOM_NET_DEFS := -DBLOB_NET_POOL_COUNT=12u\n'), mk
	c2, o2, _, mk2 := generate_mk('net_set', doip_conn +
		'netmask = "255.255.254.0"\ngateway = "192.168.1.254"\n')
	assert c2 == 0, o2
	defs := '-DBLOB_NET_NETMASK=0xFFFFFE00UL -DBLOB_NET_GATEWAY=0xC0A801FEUL'
	assert mk2.contains('LOOM_NET_ADDR_DEFS := ${defs}\nLOOM_NET_DEFS := -DBLOB_NET_POOL_COUNT=12u ${defs}\n'), mk2
	// what the C does with them, and without them: today's constants
	src := os.read_file(os.join_path(@VMODROOT, 'driver', 'eth', 'netx_up.c')) or { panic(err) }
	for want in ['#ifndef BLOB_NET_NETMASK\n#define BLOB_NET_NETMASK 0xFFFFFF00UL\n#endif',
		'nx_ip_create(&ip, "net-ip", a, BLOB_NET_NETMASK,',
		'#ifdef BLOB_NET_GATEWAY\n\tnx_ip_gateway_address_set(&ip, BLOB_NET_GATEWAY);\n#else\n\tnx_ip_gateway_address_set(&ip, (a & BLOB_NET_NETMASK) | 1u);\n#endif'] {
		assert src.contains(want), want
	}
	// and the DoIP announcements go to that subnet's broadcast address
	doip := os.read_file(os.join_path(@VMODROOT, 'driver', 'eth', 'doip_netx.c')) or { panic(err) }
	for want in ['#ifdef BLOB_NET_NETMASK\n#define NET_BROADCAST(a) (((a) & BLOB_NET_NETMASK) | ~BLOB_NET_NETMASK)\n#else\n#define NET_BROADCAST(a) ((a) | 0xFFu)\n#endif',
		'nx_udp_socket_send(&udp_sock, p, NET_BROADCAST(blob_net_addr()), DOIP_PORT)'] {
		assert doip.contains(want), want
	}
}

// a subnet the target cannot bring up is refused, by tools/netcfg's rule (syscheck's)
fn test_a_subnet_the_node_cannot_bring_up_is_refused() {
	for keys, want in {
		'netmask = "255.0.255.0"':   'not a contiguous mask'
		'netmask = "/24"':           'netmask "/24" is not a dotted IPv4 address'
		'gateway = "192.168.1.1"':   'gateway "192.168.1.1" is not on the subnet 192.168.0.0/255.255.255.0'
		'gateway = "192.168.0.0"':   'is the network address of'
		'gateway = "192.168.0.255"': 'is the broadcast address of'
		'gateway = "192.168.0.50"':  'is its own gateway'
	} {
		code, out, _ := generate('net_bad', doip_conn + keys + '\n')
		assert code != 0 && out.contains(want), '${keys}: ${out}'
	}
}


// the trace recorder binds 8 thread ids: the fixture with DoIP fills them exactly (comm, three
// app threads, NetX IP, doip, doip-svc, the timer); one thread more is refused, not mislabelled
fn test_a_trace_past_the_recorders_thread_table_is_refused() {
	src := os.read_file(os.join_path(fixture_dir, 'ecu.toml')) or { panic(err) }
	at := src.index('  [[partition.thread]]') or { panic('no thread in the fixture') }
	more := src[..at] + '  [[partition.thread]]\n  name     = "extra"\n  priority = 14\n\n' + src[at..]
	code, out, _, _ := generate_ecu('doip_trace_full', more + doip_conn)
	assert code != 0, 'loom2v accepted 9 traced threads'
	assert out.contains('MAX_THREADS'), out	// and without the manifest argument too
	tmp := os.join_path(os.temp_dir(), 'doip_target_nomanifest_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(tmp) or { panic(err) }
	os.write_file(os.join_path(tmp, 'ecu.toml'), more + doip_conn) or { panic(err) }
	os.cp(os.join_path(fixture_dir, 'bus.dbc'), os.join_path(tmp, 'bus.dbc')) or {
		panic(err)
	}
	r := os.exec([doip_loom2v(), os.join_path(tmp, 'ecu.toml'), os.join_path(tmp, 'bus.dbc'),
		os.join_path(tmp, 'sig.v'), os.join_path(tmp, 'ports.v'), os.join_path(tmp, 'gen.v')])
	assert r.exit_code != 0 && r.output.contains('MAX_THREADS'), r.output
}

// a writable VIN DID would let the announcement and 0x22 disagree after a write
fn test_a_writable_vin_is_refused() {
	gated := doip_conn.replace('ascii = "BLOBLYH735THREADX"', 'ascii = "BLOBLYH735THREADX"\nwrite = { session = ["extended"], security = 1 }')
	code, out, _ := generate('doip_vin_rw', gated)
	assert code != 0 && out.contains('cannot be writable'), out
}

// SOME/IP on an eth bus beside it: ONE NetX (driver/eth/netx_up.c) at ONE address, both seams
// linked through gen/loom_build.mk. Its own config: a CAN bus for the comm thread and the server,
// one cyclic SOME/IP frame on the eth bus, no [trace] (eth on a traced target is its own rung)
const doip_eth_ecu = '
[import]
dbc = "bus.dbc"

[target]
kind    = "threadx"
tick_ms = 1

[bus.can0]
interface = "vcan0"
fd        = false
core      = 0

[bus.eth0]
kind      = "eth"
interface = "192.168.0.50"
core      = 0

[someip]
bus     = "eth0"
service = 0x0100
version = 1
port    = 30490
peer    = "192.168.0.190:30491"

[[signal]]
name   = "EthLoad"
fields = { load = "u8" }
from   = "app"
to     = "eth0"

[[frame]]
name    = "EthTelem"
bus     = "eth0"
id      = 0x8001
signals = ["EthLoad"]
tx      = { mode = "cyclic", cycle_ms = 300 }

[[fb]]
name   = "Load"
thread = "idle"
  [[fb.handler]]
  name      = "on_100ms"
  period_ms = 100
  writes    = ["EthLoad"] # a trailing comment ends the nested table (vlang/v#27684)

[telemetry]
enabled   = true
bus       = "can0"
id        = 0x7E0
period_ms = 500
' + doip_conn + '
[[partition]]
name = "app"
core = 0

  [[partition.thread]]
  name = "idle"
'

fn test_doip_and_someip_share_one_netx() {
	code, out, glue, mk := generate_ecu('doip_eth', doip_eth_ecu)
	assert code == 0, out
	assert glue.contains("C.blob_eth_open(c'192.168.0.50', someip_port)")
	assert glue.contains("C.doip_net_create(c'192.168.0.50',")
	for src in ['driver/eth/netx_up.c', 'driver/eth/eth_netx.c', 'driver/eth/doip_netx.c',
		'boards/common/iocb.c'] {
		assert mk.contains(src), mk
	}
	// a node has one address
	c2, o2, _, _ := generate_ecu('doip_eth_addr', doip_eth_ecu.replace('address         = "192.168.0.50"',
		'address         = "192.168.0.60"'))
	assert c2 != 0 && o2.contains('a node has one address'), o2
	// and one UDP 13400: a SOME/IP endpoint there would take DoIP's socket
	c4, o4, _, _ := generate_ecu('doip_eth_port', doip_eth_ecu.replace('port    = 30490', 'port    = 13400'))
	assert c4 != 0 && o4.contains("is DoIP's"), o4
	// and one network: the subnet sits beside the address on both, and must be one subnet
	sub := doip_eth_ecu.replace('logical_address = 0x07B0\n', 'logical_address = 0x07B0\nnetmask = "255.255.0.0"\n')
	c5, o5, _, _ := generate_ecu('doip_eth_mask', sub)
	assert c5 != 0 && o5.contains('a node has one network'), o5
	both := sub.replace('interface = "192.168.0.50"\n', 'interface = "192.168.0.50"\nnetmask   = "255.255.0.0"\n')
	c6, o6, _, mk6 := generate_ecu('doip_eth_mask2', both)
	assert c6 == 0, o6
	assert mk6.contains('LOOM_NET_DEFS := -DBLOB_NET_POOL_COUNT=16u -DBLOB_NET_NETMASK=0xFFFF0000UL\n'), mk6
	// a CAN bus has no subnet
	c7, o7, _, _ := generate_ecu('doip_can_mask', both.replace('interface = "vcan0"\n', 'interface = "vcan0"\ngateway = "192.168.0.1"\n'))
	assert c7 != 0 && o7.contains('[bus.can0] `gateway` is an eth bus'), o7
	// and a subnet nothing brings up is refused rather than dropped: the host backend binds on the
	// host's own network
	host := doip_eth_ecu.replace(doip_conn, '').replace('[target]\nkind    = "threadx"\ntick_ms = 1\n', '')
	c8, o8, _, _ := generate_ecu('eth_host', host)
	assert c8 == 0, o8
	c9, o9, _, _ := generate_ecu('eth_host_mask', host.replace('interface = "192.168.0.50"\n',
		'interface = "192.168.0.50"\nnetmask   = "255.255.0.0"\n'))
	assert c9 != 0 && o9.contains('brings up no network to apply it to'), o9
	// and a node with neither links no network at all
	_, _, _, mk3 := generate_mk('no_net', '')
	assert mk3.contains('LOOM_NET_SRCS :=\n'), mk3
}

// A DoIP gateway (REQ-NET-019/020): the routes sysgen lowers into [[doip.route]] — the router on
// the comm thread, fed from the route's bus and pumped onto it, served from the route channel after
// the mailbox; the entity told the routed addresses and given the hook; the doip loop the gateway's.
// @verifies REQ-NET-019 REQ-NET-020 REQ-CAN-TP-023
// the routed node on the gateway's second bus (the fixture runs NM on can0)
const doip_route = '
[bus.can1]
interface = "vcan1"
fd        = false
core      = 0

[[doip.route]]
node    = "zone_a"
logical = 0x07C0
bus     = "can1"
tx_id   = 0x7C0
rx_id   = 0x7C8
'

// a further route on can1 (the bus declared once, by doip_route)
const doip_route_more = '
[[doip.route]]
node    = "zone_a"
logical = 0x07C0
bus     = "can1"
tx_id   = 0x7C0
rx_id   = 0x7C8
'

// a route on can0, the bus of the node's own diagnostic server, telemetry and DBC frames
const doip_route_can0 = doip_route_more.replace('"can1"', '"can0"')

// @verifies REQ-CAN-TP-026
// a route carries its node's tx_dl: absent (8) no line; 64 on a CAN-FD route bus generates it, the
// route bus opened CAN-FD by the same reading; 64 on a classic route bus, or a length ISO-TP does
// not transmit with, is refused
fn test_a_route_carries_its_nodes_frame_length() {
	_, _, glue := generate('doip_route_dl8', doip_conn + doip_route)
	assert !glue.contains('tx_dl:'), 'a route at 8 states nothing'
	fd_route := doip_route.replace('fd        = false', 'fd        = true')
	code, out, g64 := generate('doip_route_dl64', doip_conn + fd_route + 'tx_dl = 64\n')
	assert code == 0, out
	assert g64.contains('tx_dl:   u8(64) // its [isotp] tx_dl'), g64
	assert g64.contains("ch_can1.open('1', true)"), 'the route bus opened CAN-FD'
	c1, o1, _ := generate('doip_route_dl64_classic', doip_conn + doip_route + 'tx_dl = 64\n')
	assert c1 != 0 && o1.contains('[[doip.route]] "zone_a" tx_dl = 64 needs a CAN-FD bus, and bus "can1" is not one'), o1
	c2, o2, _ := generate('doip_route_dl13', doip_conn + fd_route + 'tx_dl = 13\n')
	assert c2 != 0 && o2.contains('tx_dl = 13 is not a frame length ISO-TP transmits with — give 8, 12, 16, 20, 24, 32, 48 or 64'), o2
}

fn test_a_gateway_routes_from_the_comm_thread() {
	code, out, glue := generate('doip_route_ok', doip_conn + doip_route)
	assert code == 0, out
	assert glue.contains('import comm.diagroute')
	assert glue.contains('g_droute   diagroute.Router')
	// the router before the loop: the level a tester must hold (route_level's default, 1), BS 8
	assert glue.contains('g_droute.init(u8(1), u8(8), &g_droute_buf[0], 520)')
	assert glue.contains('g_droute_buf [2080]u8') // diagroute.storage_len(520)
	assert glue.contains('logical: u16(0x7c0)') && glue.contains('tx_id:   u32(0x7c0)')
		&& glue.contains('rx_id:   u32(0x7c8)')
	assert !glue.contains('ext:     true') // an 11-bit node's route states no format
	// the route carries its node's maximum message (absent: the default), which the router refuses a
	// longer request by (REQ-CAN-TP-023)
	assert glue.contains('max_message: 520 // its [isotp] max_message')
	code4, out4, glue4 := generate('doip_route_big', doip_conn + doip_route + 'max_message = 4095\n')
	assert code4 == 0, out4
	assert glue4.contains('max_message: 4095 // its [isotp] max_message')
	code0, out0, _ := generate('doip_route_tiny', doip_conn + doip_route + 'max_message = 7\n')
	assert code0 != 0 && out0.contains('max_message'), out0
	// each pass: the mailbox first (a dropped tester's unlock ends before the next is judged),
	// then the route channel, the bus drain feeding the router, its pump after the server's answer
	steps := [
		'doipnet.serve_mailbox(mut g_diag, &g_doip_req[0], &g_doip_resp[0])',
		'doipnet.serve_routes(mut g_droute, g_diag.remote_unlocked(), &g_rt_req[0], C.board_now_us())',
		// the route's bus is drained, while the exchange is on it, only while the router has room
		// for another answer
		'for ch.recv(mut rx) {', // the node's own bus: no route there, drained as ever
		'for (g_droute.active_bus() != 1 || g_droute.room(C.board_now_us())) && ch_can1.recv(mut rx) {',
		'if g_droute.on_frame(u8(1), rx, C.board_now_us()) {',
		'g_diag.pump(',
		'g_droute.step(t1)',
		'1 { g_droute.pump(t1, mut ch_can1) }',
	]
	mut at := -1
	for step in steps {
		i := glue[at + 1..].index(step) or {
			assert false, 'step "${step}" missing or out of order (after offset ${at})'
			return
		}
		at = at + 1 + i
	}
	assert glue.contains('g_droute.busy()'), 'a routed exchange wakes the comm thread each tick'
	// a gateway with no [[route]] of its own still arms the route bus's receive interrupt — and
	// declares the hook it calls (the fixture has no [[route]])
	assert glue.contains('C.comm_rx_irq_enable_idx(1)')
	assert glue.contains('fn C.comm_rx_irq_enable_idx(int)')
	// the entity: the routed address and the hook, the route channel, the gateway's loop
	assert glue.contains('g_doip.routes[0] = u16(0x7c0) // zone_a')
	assert glue.contains('g_doip.n_routes = 1')
	assert glue.contains('g_doip.serve.route = doipnet.route')
	assert glue.contains('C.doip_rt_init(&g_rt_req[0], 520, &g_rt_ans[0], 520)')
	assert glue.contains('fn C.doip_rt_init(&u8, int, &u8, int)')
	assert glue.contains('g_rt_req   [520]u8') && glue.contains('g_rt_ans   [520]u8')
	assert glue.contains('doipnet.run_gateway(mut g_doip, 3, 500, &g_doip_in[0], &g_doip_out[0], &g_rt_ans[0])')
}

fn test_a_doip_node_without_routes_has_no_router() {
	code, out, glue := generate('doip_no_route', doip_conn)
	assert code == 0, out
	assert !glue.contains('diagroute') && !glue.contains('g_droute') && !glue.contains('doip_rt_')
	assert glue.contains('doipnet.run(mut g_doip, 3, 500, &g_doip_in[0], &g_doip_out[0])')
}

fn test_a_route_the_gateway_cannot_serve_is_refused() {
	mut nine := doip_route
	for i in 1 .. 9 {
		nine += doip_route_more.replace('0x07C0', '0x${0x1000 + i:X}').replace('0x7C0', '0x${0x600 + i:X}').replace('0x7C8',
			'0x${0x680 + i:X}').replace('"zone_a"', '"n${i}"')
	}
	cases := [
		[doip_route.replace('bus     = "can1"', 'bus     = "can9"'), 'is not one of this node\'s CAN buses'],
		[doip_route.replace('0x07C0', '0x07B0'), 'is this entity\'s own address'],
		[doip_route.replace('0x07C0', '0x0E10'), 'is not an entity address'],
		[doip_route + doip_route_more.replace('"zone_a"', '"twin"').replace('0x7C0', '0x7D0').replace('0x7C8',
			'0x7D8'), 'route too'],
		[doip_route.replace('rx_id   = 0x7C8', 'rx_id   = 0x7C0'), 'are one id'],
		[nine, 'at most 8'],
	]
	for c in cases {
		code, out, _ := generate('doip_route_bad', doip_conn + c[0])
		assert code != 0, 'accepted: ${c[1]}'
		assert out.contains(c[1]), 'expected "${c[1]}", got: ${out}'
	}
	// on the bus of the node's own server and frames (a fixture without NM there): its ids are taken
	for c in [
		[doip_route_can0.replace('tx_id   = 0x7C0', 'tx_id   = 0x7B8'), 'own [isotp] ids'],
		[doip_route_can0.replace('tx_id   = 0x7C0', 'tx_id   = 0x7E0'), '[[doip.route]] "zone_a" tx_id 0x7e0 is also'],
	] {
		code, out, _ := generate_without_nm('doip_route_bad_can0', doip_conn + c[0])
		assert code != 0, 'accepted: ${c[1]}'
		assert out.contains(c[1]), 'expected "${c[1]}", got: ${out}'
	}
	// a route_level the node's [uds] does not serve: no tester could ever be routed
	code, out, _ := generate('doip_route_level', doip_conn.replace('logical_address = 0x07B0',
		'logical_address = 0x07B0\nroute_level = 2') + doip_route)
	assert code != 0 && out.contains('route_level 2 is not a security level'), out
}

fn test_more_routes_the_gateway_cannot_serve_are_refused() {
	cases := [
		// a bus the comm thread cannot open by name (it would open FDCAN1 again)
		['
[bus.edge]
interface = "vcan1"
fd        = false
core      = 0
' + doip_route.replace('bus     = "can1"', 'bus     = "edge"'), 'must be named exactly "can0" or "can1"'],
		// two routes with one physical id on one bus: one request would reach both
		[doip_route + doip_route_more.replace('"zone_a"', '"twin"').replace('0x07C0', '0x07D0'), 'share a diagnostic id'],
		// on the bus this node runs NM on: the exchange would neither hold nor wake the network
		[doip_route_can0, 'is the bus this node runs NM on'],
	]
	for c in cases {
		code, out, _ := generate('doip_route_bad2', doip_conn + c[0])
		assert code != 0, 'accepted: ${c[1]}'
		assert out.contains(c[1]), 'expected "${c[1]}", got: ${out}'
	}
}

fn test_a_route_may_use_id_zero_when_the_gateway_has_no_functional_id() {
	conn := doip_conn.replace('functional_id = 0x7DF\n', '')
	assert !conn.contains('functional_id')
	code, out, _ := generate('doip_route_zero', conn + doip_route.replace('tx_id   = 0x7C0', 'tx_id   = 0x000'))
	assert code == 0, out
}

fn test_a_route_bus_on_the_nodes_own_controller_or_core_is_refused() {
	// the node's own bus spelled "fdcan0": a route on "can0" would open FDCAN1 a second time
	rename := fn (src string) string {
		return src.replace('[bus.can0]', '[bus.fdcan0]').replace('"can0"', '"fdcan0"')
	}
	other_can0 := '
[bus.can0]
interface = "vcan2"
fd        = false
core      = 0
'
	code, out, _, _ := generate_src('doip_route_alias', rename, rename(doip_conn) + other_can0 +
		doip_route_can0)
	assert code != 0 && out.contains('the controller of this node\'s own bus'), out
	// a route bus assigned to another core: the comm thread here would drive it anyway
	code2, out2, _ := generate('doip_route_core', doip_conn + doip_route.replace('core      = 0', 'core      = 1'))
	assert code2 != 0 && out2.contains('is on core 1'), out2
}

// @verifies REQ-CAN-TP-023
// the entity's UDS limit, its buffers, the mailbox, the route channel and the gateway's router all
// follow the node's [isotp] max_message: 4095 sizes every one of them, and the entity is bound to it
fn test_the_doip_buffers_follow_the_maximum_message() {
	conn := doip_conn.replace('functional_id = 0x7DF', 'functional_id = 0x7DF\nmax_message   = 4095')
	code, out, glue := generate('doip_4095', conn + doip_route)
	assert code == 0, out
	for g in ['g_doip_buf  [4107]u8', 'g_doip_in   [4107]u8', 'g_doip_out  [4120]u8',
		'g_doip_req  [4095]u8', 'g_doip_resp [4095]u8', 'g_doip.bind(&g_doip_buf[0], 4095)',
		'C.doip_mb_init(&g_doip_req[0], 4095, &g_doip_resp[0], 4095)', 'g_droute_buf [16380]u8',
		'g_droute.init(u8(1), u8(8), &g_droute_buf[0], 4095)',
		'C.doip_rt_init(&g_rt_req[0], 4095, &g_rt_ans[0], 4095)', 'g_diag_req [4095]u8'] {
		assert glue.contains(g), g
	}
}

// @verifies REQ-NET-021
// a node on 29-bit (or normal fixed) addressing: its route carries the format, which the router
// sends and receives in — and the route's ids are compared with the gateway's own [isotp] and the
// other routes' in their format, an 11-bit and a 29-bit id of one number being two frames
fn test_a_29_bit_route_carries_its_format() {
	ext := doip_route.replace('tx_id   = 0x7C0', 'tx_id   = 0x18DA20F1').replace('rx_id   = 0x7C8',
		'rx_id   = 0x18DAF120\next     = true')
	assert ext != doip_route, 'the fixture route changed shape — update this test'
	code, out, glue := generate('doip_route_ext', doip_conn + ext)
	assert code == 0, out
	assert glue.contains('tx_id:   u32(0x18da20f1)') && glue.contains('rx_id:   u32(0x18daf120)')
	assert glue.contains('ext:     true')
	code2, out2, _ := generate('doip_route_wide', doip_conn +
		doip_route.replace('tx_id   = 0x7C0', 'tx_id   = 0x800'))
	assert code2 != 0 && out2.contains('[[doip.route]] "zone_a" tx_id 0x800 must be a standard 11-bit id'), out2
	// on can0, the gateway's own [isotp] numbers (0x7B0 / 0x7B8) as 29-bit ids are other frames
	code3, out3, _ := generate_without_nm('doip_route_ext_can0', doip_conn +
		doip_route_can0.replace('tx_id   = 0x7C0', 'tx_id   = 0x7B8').replace('rx_id   = 0x7C8', 'rx_id   = 0x7C8\next     = true'))
	assert code3 == 0, out3
	// two routes on one bus with one number: accepted in two formats, refused in one
	twin := doip_route_more.replace('"zone_a"', '"twin"').replace('0x07C0', '0x07D0')
	code4, out4, _ := generate('doip_route_twin_ext', doip_conn + doip_route +
		twin.replace('rx_id   = 0x7C8', 'rx_id   = 0x7C8\next     = true'))
	assert code4 == 0, out4
	code5, out5, _ := generate('doip_route_twin', doip_conn + ext +
		twin.replace('tx_id   = 0x7C0', 'tx_id   = 0x18DA20F1').replace('rx_id   = 0x7C8', 'rx_id   = 0x18DAF121\next     = true'))
	assert code5 != 0 && out5.contains('share a diagnostic id'), out5
}

// @verifies REQ-NET-021
// a route's ids meet the gateway's other frames on the route bus in the route's format: a 29-bit
// route on the number of an 11-bit frame there — the [telemetry] frame, a DBC message — is another
// frame, an 11-bit one is that frame (a ThreadX gateway's DBC frames are 11-bit: its comm thread
// refuses an extended one)
fn test_a_routes_collisions_are_judged_in_its_format() {
	// can0 without NM: the [telemetry] id 0x7E0 and the DBC's WorkloadFrame (0x200) are there
	for id, want in {
		'0x7E0': 'tx_id 0x7e0 is also a [telemetry] frame id'
		'0x200': 'tx_id 0x200 is also DBC message "WorkloadFrame"'
	} {
		route := doip_route_can0.replace('tx_id   = 0x7C0', 'tx_id   = ${id}')
		code, out, _ := generate_without_nm('doip_route_ext_on', doip_conn +
			route.replace('rx_id   = 0x7C8', 'rx_id   = 0x7C8\next     = true'))
		assert code == 0, '${id}: ${out}'
		c11, o11, _ := generate_without_nm('doip_route_std_on', doip_conn + route)
		assert c11 != 0 && o11.contains('[[doip.route]] "zone_a" ${want}'), o11
	}
}

// [uds] ready on a DoIP node: the entity answers its diagnostic power mode from the readiness the
// comm thread keeps (Q11, SYS-REQ-PWR-026)
fn test_the_power_mode_follows_the_ready_signal() {
	code, out, glue := generate('ready', doip_conn.replace('[uds.services]', '[uds]\nready = "LoadCmd"\n\n[uds.services]'))
	assert code == 0, out
	assert glue.contains('g_doip.ready = power_ready_v'), glue
	assert glue.contains('fn power_ready_v() bool'), glue
	assert glue.contains('return C.power_ready_get() != 0'), glue
}
