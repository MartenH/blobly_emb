module main

// Events that carry the blocks of a pool: the code a board and the PC get. What it does is held by
// examples/host_someip's e2e_test.v on loopback; no host run executes a board's.
// @verifies REQ-NET-024

fn pe_model(board bool, bufsz int) Model {
	out := BulkPoolCfg{
		name:     'blocks_out'
		producer: 'relay'
		consumer: 'eth0'
		bufsz:    bufsz
		nbuf:     4
		prod_svc: 0
		cons_eth: true
		host:     !board
	}
	inp := BulkPoolCfg{
		name:     'blocks_in'
		producer: 'eth0'
		consumer: 'relay'
		bufsz:    bufsz
		nbuf:     4
		cons_svc: 0
		prod_eth: true
		host:     !board
	}
	return Model{
		eth:        'eth0'
		eth_iface:  '10.0.0.1'
		eth_frames: [
			EthFrame{
				name: 'BlockOut'
				id:   0x8006
				len:  out.event_len()
				tx:   true
				pool: out
			},
			EthFrame{
				name: 'BlockIn'
				id:   0x8013
				len:  inp.event_len()
				pool: inp
			},
		]
		bulk:       [out, inp]
		someip:     SomeipCfg{
			on:   true
			bus:  'eth0'
			peer: '10.0.0.2:30491'
		}
		target:     TargetCfg{
			on:      board
			threadx: board
		}
	}
}

// fn_of is one generated function, its lines trimmed
fn fn_of(glue []string, name string) string {
	mut out := []string{}
	for l in glue.join('\n').split_into_lines() {
		if l.starts_with('fn ${name}(') || out.len > 0 {
			out << l.trim_space()
		}
		if l == '}' && out.len > 0 {
			break
		}
	}
	return out.join('\n')
}

fn test_a_board_sends_and_takes_blocks_as_the_pc_does() {
	board := emit_eth_thread(pe_model(true, 1408))
	pc := emit_eth_thread(pe_model(false, 1408))
	take := fn_of(board, 'eth_take_block_in')
	assert take != '' && take == fn_of(pc, 'eth_take_block_in')
	send := fn_of(board, 'eth_send_block_out').replace('C.blob_eth_send(0, &to[0], ', 'SEND(').replace(' == 0) {',
		') {')
	want := fn_of(pc, 'eth_send_block_out').replace('sock.send(someip_peer_ip, ', 'SEND(').replace('(sock eth.Socket)',
		'()')
	assert send.replace('to := someip_peer_ip\n', '') == want
	// a block goes back to its service only once the network has taken it
	assert want.index('return // held')? < want.index('.release()')?
}

fn test_each_pool_is_set_up_by_the_end_that_fills_it() {
	for board in [true, false] {
		m := pe_model(board, 1408)
		glue := emit_eth_thread(m).join('\n')
		assert glue.contains('bulk.init(bulk_blocks_in_ptr(), u32(4), u32(1408))')
		assert !glue.contains('bulk.init(bulk_blocks_out_ptr()'), 'its service does that'
		assert glue.contains('g_eth_pool_block_in.limit(1400)')
		if board {
			assert glue.index('.limit(1400)')? < glue.index('C.blob_eth_open(')?, 'before the socket'
		}
		assert !emit_eth_thread(pe_model(board, 1376)).join('\n').contains('.limit('), 'a smaller buffer is its own limit'
		assert bulk_wake_fn(m).len > 0
	}
}
