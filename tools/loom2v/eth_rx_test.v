module main

// @verifies REQ-NET-015

// The eth thread's receive loop on a ThreadX node, which no host run executes: it takes the messages
// of a datagram through the same generated lines as the PC's bridge, whose behaviour
// examples/host_someip's e2e_test.v holds on loopback.

const er_cmd = EthFrame{
	name: 'Cmd'
	id:   0x8010
	len:  1
}

fn er_model(frames []EthFrame) Model {
	return Model{
		eth:        'eth0'
		eth_iface:  '10.0.0.1'
		eth_frames: frames
		someip:     SomeipCfg{
			on:   true
			bus:  'eth0'
			peer: '10.0.0.2:30491'
		}
		target:     TargetCfg{
			threadx: true
		}
	}
}

// er_head: the receive loop up to a message being decoded, with the receive call and the drop
// counter, which are the platform's own, named alike
fn er_head(glue []string, recv string, drop string) []string {
	mut out := []string{}
	mut on := false
	for l in glue.join('\n').split_into_lines() {
		if l.contains('mut rx_walk := ') {
			on = true
		}
		if l.contains(' := someip.decode(') {
			break
		}
		if on {
			out << l.replace(recv, 'RECV').replace(drop, 'DROP')
		}
	}
	return out
}

fn test_a_board_takes_the_messages_of_a_datagram_as_the_pc_does() {
	m := er_model([er_cmd])
	pc := er_head(emit_eth_bridge(m), 'sock.recv(mut rx_ip, &rx_port, &g_eth_rx[0], 1472)', 'rx_drops++')
	board := er_head(emit_eth_thread_target(m), 'C.blob_eth_recv(0, &rx_ip[0], &rx_port, &g_eth_rx[0], 1472)',
		'g_eth_rx_drops++')
	assert pc.any(it.contains('rx_walk.next(&g_eth_rx[0])')), pc.join('\n')
	assert pc.any(it.contains('RECV')) && pc.any(it.contains('DROP')), pc.join('\n')
	assert board == pc
	// a pass is bounded in datagrams, never in messages: one left half read would keep the socket's
	// queue full, and on a board that queue holds the packets the node sends from
	head := pc.map(it.trim_space())
	at := head.index('rx_budget--')
	assert at > head.index('if rx_walk.done() {') && at < head.index('rx_len := RECV'), pc.join('\n')
	assert head.filter(it.starts_with('for ')) == ['for {'], pc.join('\n')
	assert head.filter(it.contains('rx_budget')).len == 3, pc.join('\n')
}

// a node that only sends has nothing to read: it drains its socket and holds no datagram
fn test_only_a_node_that_receives_holds_a_datagram() {
	sends := er_model([EthFrame{
		...er_cmd
		tx:      true
		tx_mode: 'cyclic'
	}])
	assert !eth_receives(sends)
	assert !emit_eth_thread_target(sends).join('\n').contains('g_eth_rx[')
	assert eth_receives(er_model([er_cmd]))
	mut shell := er_model([])
	shell.shell.on = true
	shell.shell.bus = 'eth0'
	assert eth_receives(shell), "the shell's requests arrive here too"
}

// a node joins the group of an event it receives once its endpoint is open and before it reads, one
// join a group however many events arrive on it; the event is still taken from its peer alone
// @verifies REQ-NET-022
fn test_a_received_group_is_joined_once_before_the_loop() {
	m := er_model([
		EthFrame{
			...er_cmd
			group: '239.77.0.1:30490'
		},
		EthFrame{
			name:  'Other'
			id:    0x8011
			len:   1
			group: '239.77.0.1:30490'
		},
	])
	board := emit_eth_thread_target(m).join('\n')
	open_at := board.index('C.blob_eth_open(') or { panic(board) }
	join_at := board.index('if C.blob_eth_join(0, &group_ip_cmd[0], cmd_group_port) != 0 {') or { panic(board) }
	assert open_at < join_at && join_at < board.index('mut rx_walk := ') or { panic(board) }, board
	pc := emit_eth_bridge(m).join('\n')
	assert pc.contains('if !sock.join(cmd_group_ip, cmd_group_port) {'), pc
	assert board.count('_join(') == 1 && pc.count('.join(') == 1
	codec := emit_eth_codec(m).join('\n')
	assert codec.contains('pub const cmd_group_ip = [u8(239), 77, 0, 1]!'), codec
	assert codec.contains('pub const cmd_group_port = u16(30490)'), codec
	// the source filter is the one it was without a group
	plain := er_model([er_cmd, EthFrame{
		name: 'Other'
		id:   0x8011
		len:  1
	}])
	assert er_head(emit_eth_thread_target(m), '', '') == er_head(emit_eth_thread_target(plain), '', '')
}

// the sender joins nothing: it sends to the group in place of its peer
// @verifies REQ-NET-022
fn test_an_event_with_a_group_is_sent_to_it() {
	m := er_model([EthFrame{
		...er_cmd
		tx:      true
		tx_mode: 'cyclic'
		group:   '239.77.0.1:30490'
	}])
	board := emit_eth_thread_target(m).join('\n')
	assert !board.contains('_join('), board
	assert board.contains('group_ip_cmd := cmd_group_ip'), board
	assert board.contains('C.blob_eth_send(0, &group_ip_cmd[0], cmd_group_port, '), board
	pc := emit_eth_bridge(m).join('\n')
	assert !pc.contains('.join('), pc
	assert pc.contains('sock.send(cmd_group_ip, cmd_group_port, '), pc
	assert someip_manifest(m).contains('ethgroup,Cmd,239.77.0.1:30490')
	assert !someip_manifest(er_model([er_cmd])).join('\n').contains('group')
}
