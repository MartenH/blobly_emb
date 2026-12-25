module main

import comm.e2e
import comm.someip
import driver.eth
import net
import os
import time
import tools.sysmodel

// An eth [[frame]]'s own `peer` (rung 6: a segment of more than two members). A member that
// exchanges different events with different members sends each tx event to, and accepts each rx
// event only FROM, that event's peer — [someip].peer stays the default for the rest. The static
// filter is still static (REQ-NET-017): it now has one legal talker per EVENT rather than one per
// node, and a known talker must not be able to inject another member's event.
//
// Proven on the wire: examples/host_someip generated with BenchCmd moved to a second peer, built
// and run on loopback, then probed from the default peer, the event's peer and a stranger.
// @verifies REQ-NET-017

// four consecutive ports per process, so a parallel run (or host_someip's own e2e test on
// 30490/30491) never shares one
const fp_base = 20000 + (os.getpid() % 2000) * 4 // below the ephemeral range
const fp_app_port = fp_base
const fp_default_port = fp_base + 1 // [someip].peer — every event but BenchCmd
const fp_cmd_port = fp_base + 2 // BenchCmd's own peer
const fp_rogue_port = fp_base + 3
const fp_service = u16(0x0100)
const fp_id_echo = u16(0x8004)
const fp_id_cmd = u16(0x8010)
const fp_id_cmd_safe = u16(0x8011)

// someip_example generates + builds examples/host_someip in a scratch dir, on this process's ports
// and with the lines of `more` added to the [[frame]] each names; returns the scratch dir (bin at
// <dir>/app_bin) and the generated glue.
fn someip_example(more map[string]string) (string, string) {
	repo := @VMODROOT
	ex := os.join_path(repo, 'examples', 'host_someip')
	tmp := os.join_path(os.temp_dir(), 'eth_frame_peer_${os.getpid()}_${time.now().unix_nano()}')
	for sub in ['gen', 'ports', 'sig', 'app'] {
		os.mkdir_all(os.join_path(tmp, sub)) or { panic(err) }
	}
	os.cp(os.join_path(ex, 'main.v'), os.join_path(tmp, 'main.v')) or { panic(err) }
	for f in os.walk_ext(os.join_path(ex, 'app'), '.v') {
		os.cp(f, os.join_path(tmp, 'app', os.file_name(f))) or { panic(err) }
	}
	mut cfg := os.read_file(os.join_path(ex, 'ecu.toml')) or { panic(err) }
	cfg = cfg.replace('port    = 30490\npeer    = "127.0.0.1:30491"', 'port    = ${fp_app_port}\npeer    = "127.0.0.1:${fp_default_port}"')
	for frame, line in more {
		head := 'name    = "${frame}"\nbus     = "eth0"\n'
		assert cfg.contains(head), 'host_someip changed shape: ${frame} not found'
		cfg = cfg.replace(head, '${head}${line}\n')
	}
	assert cfg.contains('port    = ${fp_app_port}'), 'host_someip changed shape: [someip] not found'
	ecu := os.join_path(tmp, 'ecu.toml')
	os.write_file(ecu, cfg) or { panic(err) }
	vexe := @VEXE
	glue := os.join_path(tmp, 'gen', 'loom_gen.v')
	for cmd in [
		[tool('ecucheck'), ecu],
		[tool('cfg2v'), ecu, os.join_path(tmp, 'gen', 'ecu_gen.v')],
		[tool('loom2v'), ecu, os.join_path(tmp, 'bus.dbc'), os.join_path(tmp, 'sig', 'signals_gen.v'),
			os.join_path(tmp, 'ports', 'ports_gen.v'), glue, os.join_path(tmp, 'gen', 'manifest.csv')],
	] {
		r := os.exec(cmd)
		assert r.exit_code == 0, '${cmd.join(' ')}\n${r.output}'
	}
	r := os.exec([vexe, '-cc', 'cc', '-gc', 'none', '-enable-globals', '-path',
		'@vlib|@vmodules|${repo}|${tmp}', '-o', os.join_path(tmp, 'app_bin'), tmp])
	assert r.exit_code == 0, r.output
	return tmp, os.read_file(glue) or { '' }
}

fn fp_cmd(level u8) []u8 {
	h := someip.notification(fp_service, fp_id_cmd, 1, 1)
	mut d := []u8{len: someip.header_len + 1}
	someip.encode(h, unsafe { &d[0] })
	d[someip.header_len] = level
	return d
}

fn fp_cmd_safe(mut tx e2e.TxState, level u8) []u8 {
	h := someip.notification(fp_service, fp_id_cmd_safe, 1, 3)
	mut d := []u8{len: someip.header_len + 3}
	someip.encode(h, unsafe { &d[0] })
	d[someip.header_len] = level
	tx.protect(unsafe { &d[someip.header_len] }, 3, 0x22, 2, 1)
	return d
}

// fp_echoes: every BenchEcho level arriving at the default peer within the window
fn fp_echoes(mut c net.UdpConn, window time.Duration) []u8 {
	mut out := []u8{}
	mut buf := []u8{len: 2048}
	start := time.now()
	for time.since(start) < window {
		n, _ := c.read(mut buf) or { continue }
		if n < someip.header_len + 1 {
			continue
		}
		h, ok := someip.decode(unsafe { &buf[0] }, n)
		if ok && h.method == fp_id_echo {
			out << buf[someip.header_len]
		}
	}
	return out
}

fn test_an_event_is_accepted_only_from_its_own_peer() {
	dir, glue := someip_example({
		'BenchCmd': 'peer    = "127.0.0.1:${fp_cmd_port}"'
	})
	defer {
		os.rmdir_all(dir) or {}
	}
	// the shape: BenchCmd's own consts, a filter admitting both talkers, a per-event check
	assert glue.contains('pub const bench_cmd_peer_port = u16(${fp_cmd_port})'), glue
	assert glue.contains('eth_src_is(rx_ip, rx_port, bench_cmd_peer_ip, bench_cmd_peer_port)'), glue

	mut def := net.listen_udp('127.0.0.1:${fp_default_port}')!
	def.set_read_timeout(100 * time.millisecond)
	defer {
		def.close() or {}
	}
	mut cmdp := net.listen_udp('127.0.0.1:${fp_cmd_port}')!
	defer {
		cmdp.close() or {}
	}
	mut rogue := net.listen_udp('127.0.0.1:${fp_rogue_port}')!
	defer {
		rogue.close() or {}
	}
	app := net.resolve_addrs('127.0.0.1:${fp_app_port}', .ip, .udp)![0]
	mut p := os.new_process(os.join_path(dir, 'app_bin'))
	p.set_redirect_stdio()
	p.run()
	defer {
		p.signal_kill()
		p.wait()
	}
	// BenchCmd from ITS peer is accepted (and echoed to the default peer). Resent until the
	// echo shows, so a slow start-up (the app not bound yet) is waited out, not failed.
	mut echoes := []u8{}
	for _ in 0 .. 20 {
		cmdp.write_to(app, fp_cmd(42))!
		echoes = fp_echoes(mut def, 500 * time.millisecond)
		if 42 in echoes {
			break
		}
	}
	assert 42 in echoes, 'BenchCmd from its own peer was not accepted'
	// ...from the DEFAULT peer it is not: a known talker, but not this event's producer
	def.write_to(app, fp_cmd(77))!
	// ...nor from a stranger
	rogue.write_to(app, fp_cmd(78))!
	echoes = fp_echoes(mut def, 1000 * time.millisecond)
	assert 77 !in echoes, "BenchCmd accepted from the default peer — a known talker injected another member's event"
	assert 78 !in echoes, 'BenchCmd accepted from a stranger'

	// BenchCmdSafe has no peer of its own: the default peer's alone (echo = 42 + safe level)
	mut prot := e2e.TxState{}
	cmdp.write_to(app, fp_cmd_safe(mut prot, 100))!
	echoes = fp_echoes(mut def, 1000 * time.millisecond)
	assert 142 !in echoes, "BenchCmdSafe accepted from BenchCmd's peer"
	mut prot2 := e2e.TxState{}
	def.write_to(app, fp_cmd_safe(mut prot2, 50))!
	echoes = fp_echoes(mut def, 2000 * time.millisecond)
	assert 92 in echoes, 'BenchCmdSafe from the default peer was not accepted'
}

// said waits up to `window` for an event `id` on the endpoint, and returns who sent it
fn said(s eth.Socket, id u16, window time.Duration) ?u16 {
	mut buf := [256]u8{}
	start := time.now()
	for time.since(start) < window {
		mut ip := [4]u8{}
		mut port := u16(0)
		n := s.recv(mut ip, &port, &buf[0], 256)
		if n < 0 {
			time.sleep(5 * time.millisecond)
			continue
		}
		h, ok := someip.decode(&buf[0], n)
		if ok && h.method == id {
			return port
		}
	}
	return none
}

fn fp_opened(port int) eth.Socket {
	mut s := eth.Socket{}
	assert s.open('127.0.0.1', u16(port)), 'port ${port} did not open'
	return s
}

// An event sent to a multicast group: every node that joined receives the one datagram, a listener
// that is no part of the segment hears it too, and the source filter still holds a received event
// to its producer. Two copies of the image are the two receivers, on 127.0.0.1 and 127.0.0.2.
// @verifies REQ-NET-022
fn test_an_event_sent_to_a_group_reaches_every_node_that_joined() {
	telem := [u8(239), 77, 0, 1]!
	cmd := [u8(239), 77, 0, 2]!
	dir, glue := someip_example({
		'BenchTelem': 'group   = "239.77.0.1:${fp_cmd_port}"' // sent to a group
		'BenchCmd':   'group   = "239.77.0.2:${fp_app_port}"' // received from one
	})
	defer {
		os.rmdir_all(dir) or {}
	}
	// joined once, before the loop, and no per-event source: BenchCmd is the default peer's
	assert glue.count('sock.join(') == 1, glue
	assert glue.contains('if !sock.join(bench_cmd_group_ip, bench_cmd_group_port) {'), glue
	assert glue.contains('sock.send(bench_telem_group_ip, bench_telem_group_port,'), glue
	assert !glue.contains('eth_src_is'), glue

	mut peer := fp_opened(fp_default_port)
	mut listener := fp_opened(fp_cmd_port + 1) // no node of the segment
	defer {
		peer.close()
		listener.close()
	}
	assert listener.join(telem, u16(fp_cmd_port))
	mut nodes := []&os.Process{}
	defer {
		for mut p in nodes {
			p.signal_kill()
			p.wait()
		}
	}
	for addr in ['127.0.0.1', '127.0.0.2'] {
		mut p := os.new_process(os.join_path(dir, 'app_bin'))
		p.set_args([addr])
		p.set_redirect_stdio()
		p.run()
		nodes << p
	}
	// the listener hears BenchTelem, from the node's own endpoint; the peer does not get it as well
	assert said(listener, 0x8001, 10 * time.second) or { 0 } == u16(fp_app_port)
	assert said(peer, 0x8001, 700 * time.millisecond) == none
	// one BenchCmd, sent once to the group, is echoed by both nodes. Resent until both have
	// answered one and the same send, so a slow start-up is waited out, not failed.
	mut heard := map[u8]map[u8]bool{} // level -> the nodes that echoed it, by last octet
	for level in u8(1) .. 20 {
		d := fp_cmd(level)
		assert peer.send(cmd, u16(fp_app_port), d.data, d.len)
		collect_echoes(peer, 600 * time.millisecond, mut heard)
		if heard[level].len == 2 {
			break
		}
	}
	assert heard.values().any(it.len == 2), heard.str()
	// ...and from any other endpoint, though it came to the group, by neither
	d := fp_cmd(99)
	assert listener.send(cmd, u16(fp_app_port), d.data, d.len)
	collect_echoes(peer, 800 * time.millisecond, mut heard)
	assert 99 !in heard, heard.str()
}

// collect_echoes notes which node echoed which level on the default peer within the window
fn collect_echoes(peer eth.Socket, window time.Duration, mut heard map[u8]map[u8]bool) {
	mut buf := [256]u8{}
	start := time.now()
	for time.since(start) < window {
		mut ip := [4]u8{}
		mut port := u16(0)
		n := peer.recv(mut ip, &port, &buf[0], 256)
		if n < 0 {
			time.sleep(5 * time.millisecond)
			continue
		}
		h, ok := someip.decode(&buf[0], n)
		if ok && h.method == fp_id_echo && n > someip.header_len {
			heard[buf[someip.header_len]][ip[3]] = true
		}
	}
}

// tool: the repo tool `name`, one binary shared with every other caller (sysmodel.tool_binary)
fn tool(name string) string {
	return sysmodel.tool_binary(name) or { panic(err) }
}
