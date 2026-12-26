module main

// gen_pool_event.v — SOME/IP events that carry the blocks of a [[bulk]] pool (docs/someip.md "Blocks
// from a pool"). The Ethernet thread holds the pool's end itself, by the type behind a service's
// (comm/bulk's TxEnd or RxEnd), so a block crosses to or from it with the same checks. What is emitted here
// is the same on the PC and on a board but for the socket call (EthSide).

// eth_pool_burst: the most blocks of one pool a pass sends: a full pool goes out over a few passes, and
// what was received is looked at between them.
const eth_pool_burst = 4

fn eth_pool_end(fr EthFrame) string {
	return 'g_eth_pool_${snake(fr.name)}'
}

fn eth_pool_global(fr EthFrame) string {
	typ, what := if fr.tx { 'RxEnd', 'it sends' } else { 'TxEnd', 'it receives' }
	return '${eth_pool_end(fr)} bulk.${typ} // the blocks ${what} as ${fr.name}'
}

// eth_pool_attach_lines: at the entry of the thread, before the socket: whichever side fills a pool sets
// it up, and the other finds it not valid until then.
fn eth_pool_attach_lines(m Model) []string {
	mut g := []string{}
	for fr in m.eth_frames.filter(it.pool.name != '') {
		p := fr.pool
		geometry := 'u32(${p.nbuf}), u32(${p.bufsz})'
		if !fr.tx {
			g << '\tbulk.init(bulk_${p.name}_ptr(), ${geometry})'
		}
		peer := if fr.tx { p.prod_svc } else { p.cons_svc }
		g << '\t${eth_pool_end(fr)}.attach(bulk_${p.name}_ptr(), ${geometry}, bulk_wake, ${peer})'
		if !fr.tx {
			g << p.limit_line(eth_pool_end(fr))
		}
	}
	return g
}

// eth_pool_send_fn sends the published blocks in their order, each as one event. One that the socket
// refused is held and tried again on the next pass, so none is skipped; meanwhile the pool fills, which
// its service sees as a refused loan.
fn eth_pool_send_fn(side EthSide, fr EthFrame) []string {
	fb := snake(fr.name)
	end := eth_pool_end(fr)
	ip, port := eth_dest_consts(fr)
	mut g := ['', '// ${fr.name}: the blocks waiting in pool "${fr.pool.name}"', '@[noinline]',
		'fn eth_send_${fb}(${side.param.trim_left(', ')}) {']
	mut to := ip
	if !side.host {
		to = 'to'
		g << '\tto := ${ip}'
	}
	g << ['\tfor _ in 0 .. ${eth_pool_burst} {', '\t\tif !${end}.take() {', '\t\t\treturn', '\t\t}',
		'\t\tn := ${end}.len()', '\t\t${end}.read(0, unsafe { &g_eth_tx[someip.header_len] }, n)',
		'\t\tsomeip.encode(someip.notification(someip_service, ${fb}_event_id, someip_version, int(n)), &g_eth_tx[0])',
		'\t\tif !(${side.send(to, port, 'someip.header_len + int(n)')}) {',
		'\t\t\treturn // held: sent on a later pass', '\t\t}', '\t\t${end}.release()', '\t}', '}']
	return g
}

// eth_pool_take_fn copies a received payload into a free buffer and hands it to the service. It never
// waits: with every buffer in use, or a payload larger than one, the event is a counted drop.
fn eth_pool_take_fn(fr EthFrame) []string {
	end := eth_pool_end(fr)
	return ['', '// ${fr.name}, received: a block for pool "${fr.pool.name}"', '@[noinline]',
		'fn eth_take_${snake(fr.name)}(p &u8, n u32) {',
		'\tif !${end}.loan() || !${end}.write(0, p, n) || !${end}.publish(n) {', '\t\tg_eth_rx_drops++',
		'\t\treturn', '\t}', '\tg_eth_rx_ok++', '}']
}
