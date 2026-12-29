module main

import comm.someip
import tools.ecumodel

// gen_event.v — the SOME/IP event path: each event's layout as code, its send and its receive, and the
// thread that runs them. One set of templates for the PC and the boards; EthSide is the whole of what
// differs, which is whom they call for the socket, the time and a wait (docs/someip.md).
//
// An event may fill one Ethernet packet (comm/someip max_event), so nothing here is sized by a CAN
// frame. A payload is packed where the datagram is built (g_eth_tx) and unpacked where it arrived
// (g_eth_rx), and each event has functions of its own, called one after another, so its signals are
// read or unpacked in one block shared by all of them (g_eth_sigs). All of it is in bss: the thread's
// stack does not grow with the events (gen_stack.v), and the map file says what they cost.

// EthSide: the calls that differ between a PC and a board.
struct EthSide {
	host  bool
	param string // the send function's further parameter: the PC's socket
	arg   string
	now   string
}

fn eth_side(m Model) EthSide {
	if m.target.on {
		return EthSide{
			now: 'C.board_now_us()'
		}
	}
	return EthSide{
		host:  true
		param: ', sock eth.Socket'
		arg:   ', sock'
		now:   'osal.now_us()'
	}
}

// recv: the next datagram into g_eth_rx, its length or below 0 with none waiting.
fn (s EthSide) recv() string {
	return if s.host {
		'sock.recv(mut rx_ip, &rx_port, &g_eth_rx[0], ${someip.max_datagram})'
	} else {
		'C.blob_eth_recv(0, &rx_ip[0], &rx_port, &g_eth_rx[0], ${someip.max_datagram})'
	}
}

// send: the condition that `len` bytes of g_eth_tx were taken, by `to` (an array of four) and `port`.
fn (s EthSide) send(to string, port string, len string) string {
	return if s.host {
		'sock.send(${to}, ${port}, &g_eth_tx[0], ${len})'
	} else {
		'C.blob_eth_send(0, &${to}[0], ${port}, &g_eth_tx[0], ${len}) == 0'
	}
}

// eth_crosses: the FB at the signal's other end is on a satellite, so its value rides a channel between
// the cores, and no byte-IOC cell.
fn eth_crosses(m Model, sname string) bool {
	return sname in m.xdown_off || sname in m.xcore_idx || sname in m.xcore_xw_off
}

// eth_up_var: the eth thread's reader of a sent signal that crosses: the read's seq, 0 until a first
// value, then its lanes (xup_state_lines).
fn eth_up_var(sname string) string {
	return 'g_ethx_${snake(sname)}'
}

// eth_sent_lines: signal `sname` read into its struct for the event that sends it, `any` set once it has
// a value.
fn eth_sent_lines(m Model, sname string) []string {
	s := 's_${snake(sname)}'
	if !eth_crosses(m, sname) {
		return ['\tif C.iocb_get_ever(${eth_sent_cell(m, sname)}, ${s}) != 0 {', '\t\tany = true', '\t}']
	}
	si := m.sig_of[sname] or { SigInfo{} }
	r := eth_up_var(sname)
	mut g := xup_state_lines(m, sname, r, '\t')
	g << '\tif ${r}[0] != 0 {'
	g << lane_unpack_lines(si, r, 1, s, '\t\t')
	g << ['\t\tany = true', '\t}']
	return g
}

// eth_sent_cell: the cell a sent event's signal is read from.
fn eth_sent_cell(m Model, sname string) string {
	return if m.target.on {
		'${eth_iocb_idx(m)[sname] or { 0 }}'
	} else {
		host_cell(m, sname, ecumodel.bus_reader(m.eth))
	}
}

// eth_pub_lines: a received signal, at pointer `p`, published to whoever reads it.
fn eth_pub_lines(m Model, sname string, p string) []string {
	if eth_crosses(m, sname) {
		return ['\txdown_pub_${snake(sname)}(*${p}) // read on the satellite']
	}
	cells := if m.target.on {
		['${eth_iocb_idx(m)[sname] or { 0 }}']
	} else {
		host_pub_cells(m, sname)
	}
	return cells.map('\tC.iocb_pub(${it}, ${p})')
}

// eth_sig_lines gives the event being sent or received its signals' structs, zeroed, in g_eth_sigs: one
// block for whichever event it is, so the thread's stack is the same for any event.
fn eth_sig_lines(m Model, fr EthFrame) []string {
	mut g := ['\tunsafe { vmemset(&g_eth_sigs[0], 0, ${eth_sigs_bytes(m, fr)}) }']
	mut at := 0
	for s in fr.signals {
		g << '\tmut s_${snake(s)} := unsafe { &sig.${s}(&g_eth_sigs[${at / 8}]) }'
		at += (signal_stack_bytes(m, s) + 7) / 8 * 8
	}
	return g
}

// eth_sigs_bytes: the event's signals' structs, each on 8 bytes.
fn eth_sigs_bytes(m Model, fr EthFrame) int {
	mut n := 0
	for s in fr.signals {
		n += (signal_stack_bytes(m, s) + 7) / 8 * 8
	}
	return n
}

// layout_len: the event's payload before any E2E trailer.
fn (fr EthFrame) layout_len() int {
	return if fr.e2e_on { fr.len - 2 } else { fr.len }
}

// on_change: does the event's sending look at what its payload was?
fn (fr EthFrame) on_change() bool {
	return fr.tx_mode != 'cyclic'
}

// eth_globals: what the thread and its events keep, in bss: the datagram each way, and per event its
// schedule, its last payload where a change sends it, and its E2E state.
fn eth_globals(m Model) []string {
	mut g := []string{}
	if eth_receives(m) {
		g << 'g_eth_rx [${someip.max_datagram}]u8 // someip.max_datagram: a datagram may carry several messages'
	}
	mut largest := 0
	mut sigs := 0
	for fr in m.eth_frames {
		fb := snake(fr.name)
		if fr.pool.name != '' {
			g << eth_pool_global(fr)
			largest = int_max(largest, if fr.tx { fr.pool.bufsz } else { 0 })
			continue
		}
		sigs = int_max(sigs, eth_sigs_bytes(m, fr))
		if !fr.tx {
			if fr.e2e_on {
				g << 'g_eth_e2e_${fb} e2e.RxState'
			}
			continue
		}
		largest = int_max(largest, fr.len)
		for s in fr.signals.filter(eth_crosses(m, it)) {
			g << '${eth_up_var(s)} [${sig_lanes(m.sig_of[s] or { SigInfo{} }) + 1}]u32 // ${s}\'s up channel: seq, lanes'
		}
		if fr.on_change() {
			g << 'g_eth_due_${fb} com.TxEvent'
			g << 'g_eth_last_${fb} [${fr.layout_len()}]u8 // the payload last sent'
		} else {
			g << 'g_eth_due_${fb} com.TxCyclic'
		}
		if fr.e2e_on {
			g << 'g_eth_e2e_${fb} e2e.TxState'
		}
	}
	if largest > 0 {
		g << 'g_eth_tx [${someip.header_len + largest}]u8 // the header and the largest event sent'
	}
	if sigs > 0 {
		g << 'g_eth_sigs [${sigs / 8}]u64 // the signals of the event being sent or received'
	}
	return g
}

// eth_ram_lines: what each event wider than a CAN frame costs in RAM, said at every generation, since
// its price is several times its size (docs/multicore-perf.md "What a large event costs").
fn eth_ram_lines(m Model) []string {
	mut out := []string{}
	for fr in m.eth_frames {
		if fr.len <= ecumodel.signal_max {
			continue
		}
		if fr.pool.name != '' {
			out << 'event "${fr.name}" of up to ${fr.len} bytes costs ${bulk_bytes(fr.pool.nbuf, fr.pool.bufsz)} bytes for pool "${fr.pool.name}", ${fr.pool.nbuf} buffers, whatever its blocks hold'
			continue
		}
		mut cells := 0
		mut structs := 0
		for s in fr.signals {
			n := signal_stack_bytes(m, s)
			structs += n
			cells += 4 + iocb_mem_bytes(n)
		}
		mut what := '${cells} bytes for its signals between the threads'
		if fr.on_change() {
			what += ', ${fr.layout_len()} for the payload last sent'
		}
		handler := if fr.tx {
			'${structs} of application memory where a handler writes it'
		} else {
			'${structs} of application memory and as much stack where a handler reads it'
		}
		out << 'event "${fr.name}" of ${fr.len} bytes costs ${what}, and ${handler}'
	}
	return out
}

// emit_eth_codec emits the SOME/IP eth frame table + derived-layout codec
// (docs/someip.md): the [someip] identity consts, per-frame event-id/len
// consts, and per frame a no-alloc pack (sent) or unpack (received) fn over the
// payload's own bytes, each field at its natural width, little-endian, in
// canonical order (signals-list order, name-sorted fields). The DBC-codec
// analog for the eth bus.
fn emit_eth_codec(m Model) []string {
	mut glue := []string{}
	// identity keys on [someip] itself — a module-only eth service (trace/telem
	// bound, no [[frame]]) still needs its runtime identity/endpoint consts
	if !m.someip.on {
		return glue
	}
	glue << ''
	glue << '// --- SOME/IP eth frames (docs/someip.md): derived-layout codec ---'
	glue << ''
	glue << 'pub const someip_service = u16(0x${m.someip.service.hex()})'
	glue << 'pub const someip_version = u8(${m.someip.version})'
	glue << 'pub const someip_port = u16(${m.someip.port})'
	// the peer as fixed-width scalars — a `string` const in generated runtime
	// code would violate no-alloc (AGENTS.md), inferred type or not
	oct, pport := peer_parts(m.someip.peer)
	glue << 'pub const someip_peer_ip = [u8(${oct[0]}), ${oct[1]}, ${oct[2]}, ${oct[3]}]!'
	glue << 'pub const someip_peer_port = u16(${pport})'
	glue << eth_src_is_fn(m)
	for fr in m.eth_frames {
		fb := snake(fr.name)
		dir := if fr.tx { 'tx' } else { 'rx' }
		e2e_note := if fr.e2e_on { ' (incl. 2-byte E2E trailer)' } else { '' }
		glue << ''
		glue << if fr.pool.name != '' {
			'// ${fr.name}: ${dir} event 0x${fr.id.hex()}, a block of pool "${fr.pool.name}", up to ${fr.len} bytes'
		} else {
			'// ${fr.name}: ${dir} event 0x${fr.id.hex()}, ${fr.len}-byte payload${e2e_note}'
		}
		glue << 'pub const ${fb}_event_id = u16(0x${fr.id.hex()})'
		glue << 'pub const ${fb}_len = ${fr.len}'
		if fr.peer != '' {
			// this event's own static endpoint (docs/someip.md: a segment of more than two)
			foct, fport := peer_parts(fr.peer)
			glue << 'pub const ${fb}_peer_ip = [u8(${foct[0]}), ${foct[1]}, ${foct[2]}, ${foct[3]}]!'
			glue << 'pub const ${fb}_peer_port = u16(${fport})'
		}
		if fr.group != '' {
			// the multicast group it is sent to (docs/someip.md)
			goct, gport := peer_parts(fr.group)
			glue << 'pub const ${fb}_group_ip = [u8(${goct[0]}), ${goct[1]}, ${goct[2]}, ${goct[3]}]!'
			glue << 'pub const ${fb}_group_port = u16(${gport})'
		}
		if fr.e2e_on {
			// the trailer sits after the signal layout: counter, then CRC
			glue << 'pub const ${fb}_e2e_id = u16(0x${fr.e2e_id.hex()})'
			glue << 'pub const ${fb}_e2e_ctr = ${fr.len - 2}'
			glue << 'pub const ${fb}_e2e_crc = ${fr.len - 1}'
		}
		if fr.pool.name != '' {
			continue // a block's layout is its service's
		}
		if fr.tx {
			params := fr.signals.map('s_${snake(it)} &sig.${it}')
			glue << 'pub fn ${fb}_pack(d &u8, ${params.join(', ')}) {'
			glue << '\tunsafe {'
			for cell in fr.layout {
				glue << eth_pack_field(cell)
			}
		} else {
			// pack's exact inverse, from the same canonical offsets
			params := fr.signals.map('mut s_${snake(it)} sig.${it}')
			glue << 'pub fn ${fb}_unpack(d &u8, ${params.join(', ')}) {'
			glue << '\tunsafe {'
			for cell in fr.layout {
				glue << eth_unpack_field(cell)
			}
		}
		glue << '\t}'
		glue << '}'
	}
	return glue
}

// eth_pack_field: one field written at its offset. An array and a float are copied as they lie in
// memory (little-endian on the PC and on every board), an integer byte by byte, a bool as 0 or 1.
fn eth_pack_field(c EthField) []string {
	src := 's_${snake(c.sig)}.${c.field}'
	if elem, n := ecumodel.array_type(c.typ) {
		if elem == 'bool' {
			return ['\t\tfor i in 0 .. ${n} {',
				'\t\t\td[${c.offset} + i] = if ${src}[i] { u8(1) } else { u8(0) }', '\t\t}']
		}
		return ['\t\tvmemcpy(d + ${c.offset}, &${src}, ${c.width})']
	}
	return match c.typ {
		'bool' { ['\t\td[${c.offset}] = if ${src} { u8(1) } else { u8(0) }'] }
		'f32', 'f64' { ['\t\tvmemcpy(d + ${c.offset}, &${src}, ${c.width})'] }
		else {
			[]string{len: c.width, init: '\t\td[${c.offset + index}] = ' +
				if index == 0 { 'u8(${src})' } else { 'u8(u64(${src}) >> ${index * 8})' }}
		}
	}
}

// eth_unpack_field: eth_pack_field's inverse.
fn eth_unpack_field(c EthField) []string {
	dst := 's_${snake(c.sig)}.${c.field}'
	if elem, n := ecumodel.array_type(c.typ) {
		if elem == 'bool' {
			return ['\t\tfor i in 0 .. ${n} {', '\t\t\t${dst}[i] = d[${c.offset} + i] != 0', '\t\t}']
		}
		return ['\t\tvmemcpy(&${dst}, d + ${c.offset}, ${c.width})']
	}
	return match c.typ {
		'bool' {
			['\t\t${dst} = d[${c.offset}] != 0']
		}
		'f32', 'f64' {
			['\t\tvmemcpy(&${dst}, d + ${c.offset}, ${c.width})']
		}
		else {
			parts := []string{len: c.width, init: if index == 0 {
				'u64(d[${c.offset}])'
			} else {
				'(u64(d[${c.offset + index}]) << ${index * 8})'
			}}
			['\t\t${dst} = ${c.typ}(${parts.join(' | ')})']
		}
	}
}

// eth_send_fn sends event `fr` when it is due (comm/com's rule, a CAN frame's too). Its signals are
// read, and the payload packed, only when it could go out: a cyclic one's period is over, or an
// `event` one's spacing.
fn eth_send_fn(m Model, side EthSide, fr EthFrame) []string {
	fb := snake(fr.name)
	due := 'g_eth_due_${fb}'
	timing := '.${fr.tx_mode}, ${fr.tx_cycle_us}, ${fr.tx_min_us}'
	mut g := ['', '// ${fr.name}, sent when it is due', '@[noinline]',
		'fn eth_send_${fb}(now u64${side.param}) {']
	g << if fr.on_change() {
		'\tif !${due}.ready(now, ${timing}) {'
	} else {
		'\tif !${due}.due(now, ${fr.tx_cycle_us}) {'
	}
	g << ['\t\treturn', '\t}', '\tmut any := false']
	g << eth_sig_lines(m, fr)
	for s in fr.signals {
		g << eth_sent_lines(m, s)
	}
	g << ['\tif !any {', '\t\treturn // nothing published yet', '\t}']
	g << '\tpay := unsafe { &g_eth_tx[${someip.header_len}] }'
	g << '\t${fb}_pack(pay, ${fr.signals.map('s_${snake(it)}').join(', ')})'
	if fr.on_change() {
		g << '\tif !${due}.should_send(now, ${timing}, com.differs(pay, &g_eth_last_${fb}[0], ${fr.layout_len()})) {'
		g << ['\t\treturn', '\t}']
	}
	if fr.e2e_on {
		g << '\te2e_was := g_eth_e2e_${fb}'
		g << '\tunsafe { vmemset(pay + ${fr.layout_len()}, 0, 2) } // the trailer: g_eth_tx last held another event'
		g << '\tg_eth_e2e_${fb}.protect(pay, ${fb}_len, ${fb}_e2e_id, ${fb}_e2e_crc, ${fb}_e2e_ctr)'
	}
	g << '\tsomeip.encode(someip.notification(someip_service, ${fb}_event_id, someip_version, ${fb}_len), &g_eth_tx[0])'
	ip, port := eth_dest_consts(fr)
	mut to := ip
	if !side.host {
		to = 'to'
		g << '\tto := ${ip}'
	}
	g << '\tif ${side.send(to, port, '${someip.header_len} + ${fb}_len')} {'
	g << if fr.on_change() {
		'\t\t${due}.mark_sent(now)'
	} else {
		'\t\t${due}.mark_sent(now, ${fr.tx_cycle_us})'
	}
	if fr.on_change() {
		g << '\t\tunsafe { vmemcpy(&g_eth_last_${fb}[0], pay, ${fr.layout_len()}) }'
	}
	if fr.e2e_on {
		g << '\t} else {'
		g << '\t\tg_eth_e2e_${fb} = e2e_was // unsent: the counter stands'
	}
	g << ['\t}', '}']
	return g
}

// --- the receive path's E2E and receive status (REQ-E2E-002, #299): the decision itself is comm/e2e's
// RxState.receive — the rule lives in one tested function, the templates only map its verdict to a
// publish. Signals without a `status` field get values only; on an E2E frame every signal has one
// (validate_e2e_timeouts).

// eth_lost: a signal's `lost` counter from the E2E sequence's count of frames it showed missing
// (REQ-E2E-002's skipped-sequence report), as the CAN bridge carries it — a `lost` verdict is
// otherwise indistinguishable from `ok`. '' where the signal has none.
fn eth_lost(fr EthFrame, si SigInfo) string {
	if si.lost_type == '' || !fr.e2e_on {
		return ''
	}
	return '${si.lost_type}(g_eth_e2e_${snake(fr.name)}.lost_frames)'
}

// eth_take_fns: what is done with event `fr` once its payload is at `p`, checked for its length and its
// sender: the E2E check, the unpack, the publish. A frame withheld publishes its signals' status alone,
// the value left out, as the CAN bridge withholds one.
fn eth_take_fns(m Model, fr EthFrame) []string {
	fb := snake(fr.name)
	mut g := []string{}
	if fr.e2e_on {
		g << ['', '// ${fr.name} without a value: only its status', '@[noinline]',
			'fn eth_withhold_${fb}(st sig.RxStatus) {']
		g << eth_sig_lines(m, fr)
		for s in fr.signals {
			si := m.sig_of[s] or { SigInfo{} }
			lost := eth_lost(fr, si)
			g << '\ts_${snake(s)}.status = st'
			if lost != '' {
				g << '\ts_${snake(s)}.lost = ${lost}'
			}
			g << eth_pub_lines(m, s, 's_${snake(s)}')
		}
		g << '}'
	}
	g << ['', '// ${fr.name}, received', '@[noinline]', 'fn eth_take_${fb}(now u64, p &u8) {']
	if fr.e2e_on {
		g << '\tst := g_eth_e2e_${fb}.check(p, ${fb}_len, ${fb}_e2e_id, ${fb}_e2e_crc, ${fb}_e2e_ctr)'
		g << '\tmatch g_eth_e2e_${fb}.receive(now, st) {'
		g << '\t\t.ok {}'
		g << '\t\t.timeout {'
		g << '\t\t\teth_withhold_${fb}(.timeout)'
		g << '\t\t\treturn'
		g << '\t\t}'
		g << '\t\t.integrity {'
		g << '\t\t\tg_eth_rx_drops++'
		g << '\t\t\teth_withhold_${fb}(.integrity)'
		g << '\t\t\treturn'
		g << '\t\t}'
		g << '\t\t.none {'
		g << '\t\t\tg_eth_rx_drops++ // a repeat: the last value stands'
		g << '\t\t\treturn'
		g << '\t\t}'
		g << '\t}'
	}
	g << eth_sig_lines(m, fr)
	g << '\t${fb}_unpack(p, ${fr.signals.map('mut s_${snake(it)}').join(', ')})'
	for s in fr.signals {
		si := m.sig_of[s] or { SigInfo{} }
		if si.has_status {
			g << '\ts_${snake(s)}.status = .ok'
		}
		lost := eth_lost(fr, si)
		if lost != '' {
			g << '\ts_${snake(s)}.lost = ${lost}'
		}
		g << eth_pub_lines(m, s, 's_${snake(s)}')
	}
	g << ['\tg_eth_rx_ok++', '}']
	return g
}

// emit_eth_thread emits each event's functions and the thread that calls them: on the PC a partition
// run() spawns, on a board the ThreadX thread emit_eth_target_create makes. A pass takes what was
// received (source filter, REQ-NET-017; envelope gate, REQ-NET-015; route by event id; every refusal a
// counted drop, never a fault) and then sends what is due.
fn emit_eth_thread(m Model) []string {
	side := eth_side(m)
	if side.host && m.eth_frames.len == 0 {
		return []
	}
	if !side.host && !eth_thread_on(m) {
		return []
	}
	rx_frames := m.eth_frames.filter(!it.tx)
	tx_frames := m.eth_frames.filter(it.tx)
	mut glue := ['', '// --- the SOME/IP thread (${m.eth}, docs/someip.md) ---']
	if side.host {
		glue << thread_globals(eth_globals(m))
		glue << exported_global('g_eth_rx_ok', 'u32')
		glue << exported_global('g_eth_rx_drops', 'u32')
	}
	for fr in rx_frames {
		glue << if fr.pool.name != '' { eth_pool_take_fn(fr) } else { eth_take_fns(m, fr) }
	}
	for fr in tx_frames {
		glue << if fr.pool.name != '' {
			eth_pool_send_fn(side, fr)
		} else {
			eth_send_fn(m, side, fr)
		}
	}
	glue << ''
	if side.host {
		glue << 'pub fn partition_${snake(m.eth)}(sock eth.Socket) {'
		glue << '\tosal.pin_to_core(${m.bus_core[m.eth] or { 0 }})'
		glue << eth_pool_attach_lines(m)
	} else {
		glue << 'fn eth_thread_entry(_ u32) {'
		glue << watch_park_lines(m, eth_tcb, '\t') // the open waits for the link, however long
		glue << eth_pool_attach_lines(m)
		glue << "\tif C.blob_eth_open(c'${m.eth_iface}', someip_port) != 0 {"
		glue << '\t\tfor {'
		glue << '\t\t\tC._tx_thread_sleep(1000) // dead endpoint — park, never fake a service'
		glue << '\t\t}'
		glue << '\t}'
	}
	for fr in group_joins(rx_frames) {
		fb := snake(fr.name)
		if side.host {
			glue << '\tif !sock.join(${fb}_group_ip, ${fb}_group_port) {'
			glue << "\t\teprintln('someip: failed to join the multicast group ${fr.group}')"
			glue << '\t\treturn // a dead endpoint, as on a board: the rest of the node runs on'
		} else {
			glue << '\tgroup_ip_${fb} := ${fb}_group_ip // ${fr.group}'
			glue << '\tif C.blob_eth_join(0, &group_ip_${fb}[0], ${fb}_group_port) != 0 {'
			glue << '\t\tfor {'
			glue << '\t\t\tC._tx_thread_sleep(1000) // as a dead endpoint: never a service that misses its events'
			glue << '\t\t}'
		}
		glue << '\t}'
	}
	if !side.host {
		glue << shell_eth_init(m)
		if shell_on_eth(m) {
			glue << '\tpeer_ip := someip_peer_ip // local copy: a stable address for the send seam'
			glue << '\tmut rpc_buf := [1040]u8{} // someip.header_len + someip.max_rpc: ONE response datagram'
		}
	}
	for fr in rx_frames.filter(it.e2e_on) {
		fb := snake(fr.name)
		glue << '\tg_eth_e2e_${fb}.timeout_us = ${fr.e2e_tmo_us}'
		glue << '\tg_eth_e2e_${fb}.arm(${side.now}) // from start: a sender absent since then times out too'
	}
	if side.host && rx_frames.len > 0 {
		glue << '\tmut drops_told := u32(0)'
		glue << '\tmut told_at := u64(0)'
	}
	if eth_receives(m) || !side.host {
		glue << '\tmut rx_ip := [4]u8{}'
		glue << '\tmut rx_port := u16(0)'
	}
	if !side.host && !eth_receives(m) {
		glue << '\tmut rx_buf := [16]u8{} // nothing routes here: a datagram is counted, not read'
	}
	glue << '\tfor {'
	if !side.host {
		glue << '\t\tC._tx_thread_sleep(1) // one kernel tick — the [target] tick_ms pace'
	}
	if m.eth_frames.len > 0 || shell_on_eth(m) {
		glue << '\t\tnow := ${side.now}'
	}
	if eth_receives(m) {
		glue << eth_receive_lines(m, side, rx_frames)
	} else if !side.host {
		// a tx-only endpoint still drains its bound socket: NetX queues unsolicited datagrams out of the
		// same fixed packet pool the sends allocate from, so an undrained queue starves tx
		glue << '\t\t// tx-only endpoint: drain and count unsolicited datagrams (bounded) —'
		glue << '\t\t// nothing routes here, but the pool packets must come back'
		glue << '\t\tfor _ in 0 .. ${eth_rx_datagrams} {'
		glue << '\t\t\tif C.blob_eth_recv(0, &rx_ip[0], &rx_port, &rx_buf[0], 16) < 0 {'
		glue << '\t\t\t\tbreak'
		glue << '\t\t\t}'
		glue << '\t\t\tg_eth_rx_drops++'
		glue << '\t\t}'
	}
	for fr in rx_frames.filter(it.e2e_on) {
		fb := snake(fr.name)
		glue << '\t\tif g_eth_e2e_${fb}.expired(now) {'
		glue << '\t\t\teth_withhold_${fb}(.timeout) // nothing valid within its timeout'
		glue << '\t\t}'
	}
	if side.host && rx_frames.len > 0 {
		glue << '\t\tif g_eth_rx_drops != drops_told && now - told_at > 1_000_000 {'
		glue << "\t\t\teprintln('someip: rx drops counted') // no count in the text: -gc none forbids interpolation"
		glue << '\t\t\tdrops_told = g_eth_rx_drops'
		glue << '\t\t\ttold_at = now'
		glue << '\t\t}'
	}
	for fr in tx_frames {
		now := if fr.pool.name != '' { side.arg.trim_left(', ') } else { 'now${side.arg}' }
		glue << '\t\teth_send_${snake(fr.name)}(${now})'
	}
	if side.host {
		glue << '\t\tosal.sleep_us(1000)'
	} else {
		glue << watch_pass_lines(m, eth_tcb, '\t\t')
	}
	glue << '\t}'
	glue << '}'
	return glue
}

// eth_receive_lines: a pass's receiving, BOUNDED, so a flood cannot starve the sending after it. Each
// message is published as it is taken: a cell keeps the latest.
fn eth_receive_lines(m Model, side EthSide, rx_frames []EthFrame) []string {
	drop := 'g_eth_rx_drops++'
	mut g := eth_rx_next_message(m, rx_frames, side.recv(), drop)
	g << '\t\t\trh, rh_ok := someip.decode(&g_eth_rx[rx_at], rx_n)'
	g << '\t\t\tif !rh_ok {'
	g << '\t\t\t\t${drop}'
	g << '\t\t\t\tcontinue'
	g << '\t\t\t}'
	g << emit_eth_rpc_branch(m)
	g << '\t\t\tif someip.check_event(rh, rx_n, someip_service, someip_version) != .none {'
	g << '\t\t\t\t${drop}'
	g << '\t\t\t\tcontinue'
	g << '\t\t\t}'
	if rx_frames.len == 0 {
		// rpc-only image: a valid event NOTIFICATION has nowhere to route
		g << '\t\t\t${drop} // no rx event frames configured'
	}
	for i, fr in rx_frames {
		fb := snake(fr.name)
		kw := if i == 0 { 'if' } else { '} else if' }
		g << '\t\t\t${kw} rh.method == ${fb}_event_id {'
		if fr.pool.name != '' {
			g << eth_src_check(m, fr, drop)
			g << '\t\t\t\teth_take_${fb}(unsafe { &g_eth_rx[0] + rx_at + someip.header_len }, u32(rx_n - someip.header_len)) // an empty one may end the buffer'
			continue
		}
		g << '\t\t\t\tif rx_n - someip.header_len != ${fb}_len {'
		g << '\t\t\t\t\t${drop} // the router: the payload IS the frame, exactly'
		g << '\t\t\t\t\tcontinue'
		g << '\t\t\t\t}'
		g << eth_src_check(m, fr, drop)
		g << '\t\t\t\teth_take_${fb}(now, unsafe { &g_eth_rx[rx_at + someip.header_len] })'
	}
	if rx_frames.len > 0 {
		g << '\t\t\t} else {'
		g << '\t\t\t\t${drop} // an event id the config does not route'
		g << '\t\t\t}'
	}
	g << '\t\t}'
	return g
}

// eth_iocb_idx assigns each eth-frame signal that stays on the owner's core its byte-IOC channel index —
// deterministic (sorted names), derived identically by the FB glue and the
// eth thread so the two sides can never disagree. Empty off the ThreadX
// target (the host bridge rides osal channels instead).
fn eth_iocb_idx(m Model) map[string]int {
	mut idx := map[string]int{}
	if !(m.target.threadx && m.eth_frames.len > 0) || m.view != '' {
		return idx // the owner's
	}
	mut names := []string{}
	for fr in m.eth_frames {
		for s in fr.signals {
			if s !in names && !eth_crosses(m, s) {
				names << s
			}
		}
	}
	names.sort()
	for i, n in names {
		idx[n] = i
	}
	return idx
}

// emit_eth_target_create emits the eth comm thread's tx_thread_create line
// (both tx_application_define shapes call it; prio is the caller's platform
// slot — comm-thread class).
fn emit_eth_target_create(m Model, prio int) []string {
	mut glue := []string{}
	if !eth_thread_on(m) {
		return glue
	}
	if prio < 0 {
		panic('loom2v: the eth comm thread priority fell below 0 — it sits above the io ' +
			'thread (min FB - 2 without a CAN comm thread), so use FB priorities >= 2')
	}
	glue << "\tC._tx_thread_create(&g_eth_tcb[0], c'eth', eth_thread_entry, u32(0),"
	glue << '\t\t&g_eth_stack[0], u32(g_eth_stack.len), u32(${prio}), u32(${prio}), u32(0), u32(1))'
	return glue
}

// emit_eth_rpc_branch: the request path inside the eth thread's drain
// (docs/someip.md P3): a REQUEST message type takes this branch — envelope
// gate (check_request: live Request ID, bit-15-clear method), the router's
// method match (unknown method ANSWERS rc_unknown_method — a served port is
// never a silent drop), the REQ-NET-018 access gate (rc_denied before the
// command runs), then dispatch -> ONE response datagram (correlation
// mirrored by someip.response). Single in-flight per method by construction:
// dispatch is synchronous on this thread.
fn emit_eth_rpc_branch(m Model) []string {
	mut glue := []string{}
	if !shell_on_eth(m) {
		return glue
	}
	am := if m.shell.allow_mutate { 'true' } else { 'false' }
	glue << '\t\t\tif rh.mtype == someip.mt_request {'
	if m.eth_frames.any(it.peer != '') {
		// the pre-filter admits every event's peer; a request is the DEFAULT peer's alone
		glue << '\t\t\t\tif !eth_src_is(rx_ip, rx_port, someip_peer_ip, someip_peer_port) {'
		glue << '\t\t\t\t\tg_eth_rx_drops++'
		glue << '\t\t\t\t\tcontinue'
		glue << '\t\t\t\t}'
	}
	glue << '\t\t\t\tif someip.check_request(rh, rx_n, someip_service, someip_version) != .none {'
	glue << '\t\t\t\t\tg_eth_rx_drops++'
	glue << '\t\t\t\t\tcontinue'
	glue << '\t\t\t\t}'
	glue << '\t\t\t\tif rh.method != u16(0x${m.shell.method.hex()}) {'
	glue << '\t\t\t\t\teh := someip.error_response(rh, someip.rc_unknown_method)'
	glue << '\t\t\t\t\ten := someip.encode(eh, &rpc_buf[0])'
	glue << '\t\t\t\t\tC.blob_eth_send(0, &peer_ip[0], someip_peer_port, &rpc_buf[0], en)'
	glue << '\t\t\t\t\tcontinue'
	glue << '\t\t\t\t}'
	glue << '\t\t\t\t// the payload IS the command line (requests stay <= max_payload)'
	glue << '\t\t\t\tmut cmd_line := [64]u8{}'
	glue << '\t\t\t\tcl := rx_n - someip.header_len'
	glue << '\t\t\t\tfor i in 0 .. cl {'
	glue << '\t\t\t\t\tcmd_line[i] = g_eth_rx[rx_at + someip.header_len + i]'
	glue << '\t\t\t\t}'
	glue << '\t\t\t\tg_sh.rsp.len = 0 // module-sized Rsp lives IN the module __global, never on the 4 KB comm stack (codex #206)'
	glue << '\t\t\t\tif !g_sh.dispatch(cmd_line, cl, now, ${am}, mut g_sh.rsp) {'
	glue << '\t\t\t\t\t// the access gate refused a state-changing command (REQ-NET-018)'
	glue << '\t\t\t\t\teh := someip.error_response(rh, someip.rc_denied)'
	glue << '\t\t\t\t\ten := someip.encode(eh, &rpc_buf[0])'
	glue << '\t\t\t\t\tC.blob_eth_send(0, &peer_ip[0], someip_peer_port, &rpc_buf[0], en)'
	glue << '\t\t\t\t\tcontinue'
	glue << '\t\t\t\t}'
	glue << '\t\t\t\tmut rl := int(g_sh.rsp.len)'
	glue << '\t\t\t\tif rl > shell.max_rsp {'
	glue << '\t\t\t\t\trl = shell.max_rsp // the Rsp BUFFER bound: an over-reporting C command must not read past it'
	glue << '\t\t\t\t}'
	glue << '\t\t\t\tif rl > someip.max_rpc {'
	glue << '\t\t\t\t\trl = someip.max_rpc // one datagram, never segmentation'
	glue << '\t\t\t\t}'
	glue << '\t\t\t\tph := someip.response(rh, rl)'
	glue << '\t\t\t\tpn := someip.encode(ph, &rpc_buf[0])'
	glue << '\t\t\t\tfor i in 0 .. rl {'
	glue << '\t\t\t\t\trpc_buf[pn + i] = g_sh.rsp.buf[i]'
	glue << '\t\t\t\t}'
	glue << '\t\t\t\tC.blob_eth_send(0, &peer_ip[0], someip_peer_port, &rpc_buf[0], pn + rl)'
	glue << '\t\t\t\tcontinue'
	glue << '\t\t\t}'
	return glue
}

// eth_receives: does the node's eth thread read what arrives — received events, or the shell's
// requests? One that only sends still drains its socket, and reads nothing out of it.
fn eth_receives(m Model) bool {
	return shell_on_eth(m) || m.eth_frames.any(!it.tx)
}

// eth_rx_datagrams is how many datagrams a pass takes. It is a bound in datagrams, not in messages:
// each is read to its end, so a pass empties the socket's queue whatever the datagrams hold. On a
// board what waits there holds the packet pool the node sends from (driver/eth/eth_netx.c).
const eth_rx_datagrams = 16

// eth_rx_next_message is the head of the receive loop, one for the host bridge and the ThreadX eth
// thread: the next message of the datagram being read, or the first of a new one, taken by `recv`
// and held to its source. What follows sees one message: g_eth_rx[rx_at], rx_n bytes.
fn eth_rx_next_message(m Model, rx_frames []EthFrame, recv string, drop string) []string {
	mut out := [
		'\t\tmut rx_walk := someip.Walk{}',
		"\t\tmut rx_budget := ${eth_rx_datagrams} // datagrams, each read to its end: a pass empties the socket's queue",
		'\t\tfor {',
		'\t\t\tif rx_walk.done() {',
		'\t\t\t\tif rx_budget == 0 {',
		'\t\t\t\t\tbreak',
		'\t\t\t\t}',
		'\t\t\t\trx_budget--',
		'\t\t\t\trx_len := ${recv}',
		'\t\t\t\tif rx_len < 0 {',
		'\t\t\t\t\tbreak // nothing pending — a zero-length datagram is REAL, and counted below',
		'\t\t\t\t}',
		'\t\t\t\tif rx_len > ${someip.max_datagram} {',
		'\t\t\t\t\t${drop} // the REAL length: the buffer holds a prefix, never decoded',
		'\t\t\t\t\tcontinue',
		'\t\t\t\t}',
		'\t\t\t\t// static-peer source filter (REQ-NET-017): SD-less, a configured endpoint is',
		'\t\t\t\t// the only legal talker — anyone else is a counted drop',
	]
	for l in eth_src_filter(m, rx_frames, drop) {
		out << '\t' + l
	}
	out << [
		'\t\t\t\trx_walk.begin(rx_len)',
		'\t\t\t}',
		'\t\t\trx_at, rx_n := rx_walk.next(&g_eth_rx[0])',
		'\t\t\tif rx_n == 0 {',
		'\t\t\t\t${drop} // not a whole message: nothing says where another would begin',
		'\t\t\t\tcontinue',
		'\t\t\t}',
	]
	return out
}

// group_joins: one received event for each multicast group the node joins, in the order declared.
fn group_joins(rx_frames []EthFrame) []EthFrame {
	mut out := []EthFrame{}
	for fr in rx_frames {
		if fr.group != '' && !out.any(it.group == fr.group) {
			out << fr
		}
	}
	return out
}

// eth_dest_consts: the generated consts naming where tx event `fr` is sent — its multicast group
// when it has one, else its peer.
fn eth_dest_consts(fr EthFrame) (string, string) {
	if fr.group != '' {
		return '${snake(fr.name)}_group_ip', '${snake(fr.name)}_group_port'
	}
	return eth_peer_consts(fr)
}

// eth_peer_consts: the generated consts naming the node event `fr` is exchanged with — its own peer
// when it has one, else [someip].peer. A received event is accepted from there alone, whether it
// came to the node's address or to a group.
fn eth_peer_consts(fr EthFrame) (string, string) {
	if fr.peer != '' {
		return '${snake(fr.name)}_peer_ip', '${snake(fr.name)}_peer_port'
	}
	return 'someip_peer_ip', 'someip_peer_port'
}

// eth_src_filter: the bridge's static-peer source filter (REQ-NET-017), ahead of any decode. With
// one peer it is the one compare it has always been (and generates byte-identically); when events
// carry their own peers it admits each of those and the default, and eth_src_check then holds
// each event to its own — a known talker cannot inject another member's event.
fn eth_src_filter(m Model, rx_frames []EthFrame, drop string) []string {
	if !m.eth_frames.any(it.peer != '') {
		return [
			'\t\t\tif rx_ip[0] != someip_peer_ip[0] || rx_ip[1] != someip_peer_ip[1] || rx_ip[2] != someip_peer_ip[2] || rx_ip[3] != someip_peer_ip[3] || rx_port != someip_peer_port {',
			'\t\t\t\t${drop}',
			'\t\t\t\tcontinue',
			'\t\t\t}',
		]
	}
	mut terms := ['eth_src_is(rx_ip, rx_port, someip_peer_ip, someip_peer_port)']
	mut seen := map[string]bool{}
	for fr in rx_frames {
		if fr.peer == '' || fr.peer in seen {
			continue
		}
		seen[fr.peer] = true
		ip, port := eth_peer_consts(fr)
		terms << 'eth_src_is(rx_ip, rx_port, ${ip}, ${port})'
	}
	return [
		'\t\t\tif !(${terms.join(' || ')}) {',
		'\t\t\t\t${drop}',
		'\t\t\t\tcontinue',
		'\t\t\t}',
	]
}

// eth_src_check: inside an rx event's branch, the event's OWN source — emitted only when events
// carry their own peers (otherwise the pre-filter already admitted exactly one talker).
fn eth_src_check(m Model, fr EthFrame, drop string) []string {
	if !m.eth_frames.any(it.peer != '') {
		return []string{}
	}
	ip, port := eth_peer_consts(fr)
	return [
		'\t\t\t\tif !eth_src_is(rx_ip, rx_port, ${ip}, ${port}) {',
		"\t\t\t\t\t${drop} // a known talker, but not this event's producer",
		'\t\t\t\t\tcontinue',
		'\t\t\t\t}',
	]
}

// eth_src_is_fn: the compare eth_src_filter / eth_src_check call, emitted beside the codec when
// events carry their own peers.
fn eth_src_is_fn(m Model) []string {
	if !m.eth_frames.any(it.peer != '') {
		return []string{}
	}
	return [
		'',
		'// is a datagram from ip:port? (the static-peer filter, per event — docs/someip.md)',
		'fn eth_src_is(ip [4]u8, port u16, want [4]u8, want_port u16) bool {',
		'\treturn ip[0] == want[0] && ip[1] == want[1] && ip[2] == want[2] && ip[3] == want[3] && port == want_port',
		'}',
	]
}
