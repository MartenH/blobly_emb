module main

import tools.candb

// The CAN send path — ONE template for both owners of a bus: the host COM bridge (emit_bridges) and
// the ThreadX comm thread (emit_run_target). A sent frame starts at its initial payload, each signal
// that has a value is packed by the DBC codec (gen/dbc_gen.v `_set`: position, width, byte order,
// scaling, saturation), its TX mode decides, its protections are stamped, and what the send changes
// is kept only once the channel took the frame. The PC therefore runs the code the boards run; only
// TxOwner differs — where a signal's latest value is read from. gen_rx.v is the receive half.
//
// One function per frame, not one body for all of them: its frame and its signals' values are on the
// stack only while that frame is sent, so the thread's stack does not grow with what the node sends.

// TxOwner is what an owner of a bus's send path supplies.
struct TxOwner {
	state  string // the type of its state struct (`st` in the template)
	prefix string // of the frame functions' names
	ch     string // the channel; 'ch' = handed to the function
	srv    string // the diagnostic server a 0x2F control is asked of ('' = none)
	source fn (si SigInfo, v string) TxSource @[required] // where `si`'s latest value is, for `v`
}

// TxSource reads one signal's latest value into a variable of its struct.
struct TxSource {
	setup []string // statements before the question
	have  string   // the expression: a value exists (it may read it, too)
	fill  []string // statements putting it into the variable, where `have` did not
}

// tx_mode_of: the frame's TX mode ([[frame]].tx.mode).
fn tx_mode_of(m Model, msg string) string {
	return m.frames.tx_mode[msg] or { 'cyclic' }
}

// tx_cycle_of: its period in microseconds, 100 ms where none is stated.
fn tx_cycle_of(m Model, msg string) int {
	c := m.frames.tx_cycle_us[msg] or { 0 }
	return if c > 0 { c } else { 100000 }
}

// tx_state_fields: the owner state of the sent frames `msgs` on `bname`. A cyclic frame needs only
// its last time; the other modes compare payloads (com.TxState).
fn tx_state_fields(m Model, msgs []string, bname string) []string {
	mut out := []string{}
	for msg in msgs {
		out << if tx_mode_of(m, msg) == 'cyclic' {
			'\ttx_${msg}_st com.TxCyclic'
		} else {
			'\ttx_${msg}_st com.TxState'
		}
		if m.frames.e2e_here(msg, bname) {
			out << '\te2e_tx_${msg} e2e.TxState'
		}
		if m.frames.secoc_here(msg, bname) {
			out << '\tsecoc_key_${msg} secoc.Key'
			out << '\tsecoc_tx_${msg} secoc.TxState'
		}
	}
	return out
}

// tx_state_init: the modes, and SecOC's keys, at the owner's start.
fn tx_state_init(m Model, msgs []string, bname string, ind string) []string {
	mut out := []string{}
	for msg in msgs {
		mode := tx_mode_of(m, msg)
		if mode != 'cyclic' {
			out << '${ind}st.tx_${msg}_st = com.TxState{'
			out << '${ind}\tmode: com.TxMode.${mode}'
			out << '${ind}\tcycle_us: ${tx_cycle_of(m, msg)}'
			out << '${ind}\tmin_delay_us: ${m.frames.tx_min_us[msg] or { 0 }}'
			out << '${ind}}'
		}
		if m.frames.secoc_here(msg, bname) {
			out << '${ind}st.secoc_key_${msg} = secoc.new_key(${byte16_lit(m.frames.secoc_key[msg] or {
				[]u8{}
			})})'
		}
	}
	return out
}

// TxPut is one field of a signal and the DBC signal that carries it.
struct TxPut {
	field string
	typ   string
	sg    string
}

// tx_puts: which DBC signal each field of a sent signal goes out in — the same answer whichever core
// or build produces it (REQ-PLACE-005). A one-field signal is the DBC signal of its name. A signal of
// several fields owns the frame's 32-bit lanes, field j the DBC signal at bit 32j (dbc_msg_lane_issue);
// where the frame is not laid out so there is no DBC signal for its other fields, and it is refused
// rather than sent without them — unless those are only bookkeeping (`valid`, a status).
fn tx_puts(si SigInfo) []TxPut {
	if si.fields.len > 1 && si.dbc_lane_issue == '' {
		mut out := []TxPut{}
		for j, f in si.fields {
			sg := si.dbc_lanes[j] or { panic('loom2v: TX signal "${si.name}": lane ${j} of DBC message "${si.dbc_msg}" has no signal') }
			rr := sg.raw_range() or { panic('loom2v: TX signal "${si.name}": ${err}') }
			if rr.note != '' {
				panic('loom2v: TX signal "${si.name}": DBC signal "${sg.name}" ${rr.note} — a sent value is held to its signal\'s range, so the range must be one a value can be sent in')
			}
			out << TxPut{
				field: snake(f.name)
				typ:   f.typ
				sg:    snake(sg.name)
			}
		}
		return out
	}
	values := si.fields.filter(it.typ != 'RxStatus' && it.name != 'valid')
	if values.len > 1 {
		panic('loom2v: TX signal "${si.name}" has ${values.len} value fields, but DBC message ' +
			'"${si.dbc_msg}" cannot carry them one per 32-bit lane — ${si.dbc_lane_issue}. Lay the frame ' +
			'out in lanes, or send each field as a signal of its own')
	}
	return [TxPut{
		field: si.val_field
		typ:   si.val_type
		sg:    snake(si.name)
	}]
}

// tx_mux: the multiplexor among a frame's sent signals, '' = the node does not send it.
fn tx_mux(m Model, list []string) string {
	for sname in list {
		if ((m.sig_of[sname] or { SigInfo{} }).dbc_lanes[0] or { candb.Signal{} }).is_multiplexor {
			return sname
		}
	}
	return ''
}

// tx_mux_check: without its multiplexor, a multiplexed signal can only be sent on the page the initial
// payload selects. The codec writes a signal's bits and nothing else, so any other would go out under
// a page that is not its own.
fn tx_mux_check(m Model, list []string) {
	if tx_mux(m, list) != '' {
		return
	}
	for sname in list {
		if (m.sig_of[sname] or { SigInfo{} }).dbc_off_page {
			panic('loom2v: TX signal "${sname}" is multiplexed in the DBC, on another page than the frame\'s initial payload selects, and the node does not send the multiplexor — it would go out as another page\'s bits. Send the multiplexor too, or make its initial value select this page')
		}
	}
}

// tx_phys: a field as the physical value the codec takes.
fn tx_phys(typ string, expr string) string {
	return if typ == 'bool' { 'if ${expr} { f64(1) } else { f64(0) }' } else { 'f64(${expr})' }
}

// tx_frame_call: the owner's call of a frame's function, `gate` (0x28, NM) asked first.
fn tx_frame_call(msg string, owner TxOwner, gate string, ch string, now string, ind string) []string {
	arg := if owner.ch == 'ch' { ', mut ${ch}' } else { '' }
	call := '${owner.prefix}${msg}(mut st${arg}, ${now})'
	if gate == '' {
		return ['${ind}${call}']
	}
	return ['${ind}if ${gate} {', '${ind}\t${call}', '${ind}}']
}

// tx_frame_fn: the function that sends frame `msg` when it is due, from the signals `list`.
//
// A cyclic or mixed frame goes out from boot, at its initial payload until a signal has a value
// (REQ-PLACE-005, REQ-COM-011); an event one says something happened, so it waits for one.
// tx_ready() is asked BEFORE the decision, so a full Tx FIFO neither advances the E2E / SecOC counter
// nor consumes the change or the trigger: the frame retries on the next pass (REQ-COM-006).
fn tx_frame_fn(m Model, msg string, list []string, bname string, owner TxOwner) []string {
	tx_mux_check(m, list)
	// the multiplexor first: which page the frame is decides which of the others are in it
	mux := tx_mux(m, list)
	mut order := if mux != '' { [mux] } else { []string{} }
	order << list.filter(it != mux)
	mode := tx_mode_of(m, msg)
	cyclic := mode == 'cyclic'
	waits := mode == 'event'
	first := m.sig_of[list[0]] or { SigInfo{} }
	// a frame built here for a bus another core drives goes into the queue to it (gen_satcomm.v)
	crosses := m.view == '' && bname in m.part.bus_part
	chan := if crosses { sat_tx_type(bname) } else { 'can.Channel' }
	arg := if owner.ch == 'ch' { ', mut ch ${chan}' } else { '' }
	mut g := ['']
	g << '// ${owner.prefix}${msg}: sends the frame on "${bname}" when it is due (${mode}): ${list.join(', ')}'
	g << '@[noinline]'
	g << 'fn ${owner.prefix}${msg}(mut st ${owner.state}${arg}, now u64) {'
	if cyclic {
		g << '\tif !st.tx_${msg}_st.due(now, ${tx_cycle_of(m, msg)}) || !${owner.ch}.tx_ready() {'
	} else {
		g << '\tif !${owner.ch}.tx_ready() {'
	}
	g << '\t\treturn'
	g << '\t}'
	g << '\tmut fr := can.Frame{'
	g << '\t\tid:  ${msg}_id'
	g << '\t\tlen: ${msg}_dlc'
	if first.dbc_ext {
		g << '\t\text: true // an extended (29-bit) DBC message'
	}
	g << '\t}'
	g << pdu_init_lines(first, 'fr', '\t')
	g << '\tmut sat := u32(0) // values com.encode_raw saturated'
	if waits {
		g << '\tmut any := false // a signal has a value'
	}
	for sname in order {
		si := m.sig_of[sname] or { continue }
		v := 'v_${snake(sname)}'
		src := owner.source(si, v)
		g << '\tmut ${v} := sig.${sname}{}'
		for l in src.setup {
			g << '\t${l}'
		}
		k := io_index(m, sname) or { -1 }
		if k >= 0 {
			g << '\tif ${src.have} || ${owner.srv}.io_on(${k}) { // 0x2F'
		} else {
			g << '\tif ${src.have} {'
		}
		for l in src.fill {
			g << '\t\t${l}'
		}
		if k >= 0 {
			// a 0x2F control (gen_ioctl.v): the tester's value in place of the FB's, in this frame
			// alone — the FB keeps publishing its own and never sees it
			g << '\t\tif ${owner.srv}.io_on(${k}) {'
			g << '\t\t\t${v}.${si.val_field} = ${io_field_of(si.val_type, '${owner.srv}.io_published(${k})')}'
			g << '\t\t}'
		}
		sg := si.dbc_lanes[0] or { candb.Signal{} }
		page := if mux != '' && sg.is_multiplexed {
			'${msg}_${snake(mux)}_raw(fr.data) == ${sg.multiplexor_value} && '
		} else {
			''
		}
		for p in tx_puts(si) {
			g << '\t\tif ${page}${msg}_${p.sg}_set(mut fr.data, ${tx_phys(p.typ, '${v}.${p.field}')}) {'
			g << '\t\t\tsat++'
			g << '\t\t}'
		}
		if waits {
			g << '\t\tany = true'
		}
		g << '\t}'
	}
	if !cyclic {
		g << if waits {
			'\tif !any || !st.tx_${msg}_st.should_send(now, fr.data, ${msg}_dlc) {'
		} else {
			'\tif !st.tx_${msg}_st.should_send(now, fr.data, ${msg}_dlc) {'
		}
		g << '\t\treturn'
		g << '\t}'
	}
	e2e_here := m.frames.e2e_here(msg, bname)
	secoc_here := m.frames.secoc_here(msg, bname)
	if !cyclic && (e2e_here || secoc_here) {
		g << '\tpre := fr.data // what change detection compares: the counter would make every frame look changed'
	}
	if e2e_here {
		// protect() advances the alive counter: kept, to rewind it if the send is refused. With SecOC on
		// the same frame the CRC leaves out the bytes SecOC stamps after it (REQ-E2E-004)
		g << '\te2e_save := st.e2e_tx_${msg}'
		pm, pa := m.frames.e2e_call(msg, 'protect', secoc_here)
		g << '\tst.e2e_tx_${msg}.${pm}(&fr.data[0], int(${msg}_dlc), u16(0x${(m.frames.e2e_id[msg] or {
			0
		}).hex()}), ${pa})'
	}
	if secoc_here {
		// the freshness and the truncated AES-CMAC, last; the freshness kept for the same rewind
		g << '\tsecoc_save := st.secoc_tx_${msg}'
		g << '\tst.secoc_tx_${msg}.protect(&st.secoc_key_${msg}, &fr.data[0], int(${msg}_dlc), u16(0x${(m.frames.secoc_id[msg] or {
			0
		}).hex()}), ${m.frames.secoc_fresh[msg] or { 0 }}, ${m.frames.secoc_mac[msg] or { 0 }}, ${m.frames.secoc_maclen[msg] or {
			0
		}})'
	}
	g << '\tif ${owner.ch}.send(fr) {'
	if cyclic {
		g << '\t\tst.tx_${msg}_st.mark_sent(now, ${tx_cycle_of(m, msg)})'
	} else {
		data := if e2e_here || secoc_here { 'pre' } else { 'fr.data' }
		g << '\t\tst.tx_${msg}_st.mark_sent(now, ${data}, ${msg}_dlc)'
	}
	g << '\t\tst.tx_sat.add(sat)'
	if e2e_here || secoc_here {
		// refused after tx_ready() (a bus race, a write that lost its queue space): rewind, so the retry
		// carries the SAME counter — a receiver would read a skipped one as a lost frame
		g << '\t} else {'
		if e2e_here {
			g << '\t\tst.e2e_tx_${msg} = e2e_save'
		}
		if secoc_here {
			g << '\t\tst.secoc_tx_${msg} = secoc_save'
		}
	}
	g << '\t}'
	g << '}'
	return g
}

// word_field: field type `typ` crosses threads in a one-word cell of the scalar pool (5 bytes).
fn word_field(typ string) bool {
	return typ in lane_field_types
}

// rx_word: a received CAN signal reaches this core's FBs in a word: only its value is ever set (no
// status, no lost count) and the value fits. Any other is the whole struct, in a byte-IOC cell.
fn rx_word(si SigInfo) bool {
	return !si.has_status && si.lost_type == '' && word_field(si.val_type)
}

// tx_word: a sent CAN signal reaches the comm thread in a word: it is one field that fits.
fn tx_word(si SigInfo) bool {
	return si.fields.len == 1 && word_field(si.val_type)
}

// word_of: a field's value as the word the scalar pool carries, and field_of_word back.
fn word_of(typ string, expr string) string {
	return if typ == 'bool' { 'if ${expr} { u32(1) } else { u32(0) }' } else { 'u32(${expr})' }
}

fn field_of_word(typ string, expr string) string {
	return if typ == 'bool' { '${expr} != 0' } else { '${typ}(${expr})' }
}

// tx_target_sigs: the signals the ThreadX comm thread sends on CAN, by DBC message in declaration
// order — an FB's of this core and a satellite's alike.
fn tx_target_sigs(m Model) map[string][]string {
	mut out := map[string][]string{}
	if !m.target.threadx {
		return out
	}
	for sname in m.sig_names {
		si := m.sig_of[sname] or { continue }
		if si.external && !si.rx && (m.eth == '' || si.bus != m.eth) {
			if (m.sat_tx[si.dbc_msg] or { '' }) != m.view {
				continue // the other core builds it (gen_satcomm.v)
			}
			if list := out[si.dbc_msg] {
				first := m.sig_of[list[0]] or { SigInfo{} }
				if first.bus != si.bus {
					// one function, one schedule and one protection counter per DBC message
					panic('loom2v: [target] kind="threadx": DBC message "${si.dbc_msg}" is sent on two buses ("${first.name}" on "${first.bus}", "${sname}" on "${si.bus}") — the comm thread sends a message on one; give the other bus a message of its own')
				}
			}
			out[si.dbc_msg] << sname
		}
	}
	return out
}

// tx_target_bus: the bus a frame the comm thread sends goes out on.
fn tx_target_bus(m Model, list []string) string {
	return (m.sig_of[list[0]] or { SigInfo{} }).bus
}

// tx_target_owner: the comm thread as an owner of the send path — the scalar pool, the byte IOC and
// the satellite's window as the sources of values.
fn tx_target_owner(m Model) TxOwner {
	bytes := rx_iocb_idx(m)
	words := m.word_cells.clone()
	slots := m.xcore_idx.clone()
	offs := m.xcore_xw_off.clone()
	return TxOwner{
		state:  'Comm_state'
		prefix: 'comm_tx_'
		ch:     'ch'
		srv:    'g_diag.server'
		source: fn [bytes, words, slots, offs] (si SigInfo, v string) TxSource {
			n := snake(si.name)
			if si.remote {
				// polled behind the layout gate, the last value kept: a satellite that stops publishing
				// repeats it, as a stalled FB of this core does (REQ-PLACE-005)
				word := sig_lanes(si) == 1 // read whole every time: no read sequence to keep
				seq := if word { '${v}_seq' } else { 'st.xs_${n}_seq' }
				mut setup := []string{}
				if word {
					setup << 'mut ${seq} := u32(0)'
				}
				poll := if si.wide {
					'C.xcore_poll_n(u32(${offs[si.name]}), ${sig_lanes(si)}, &${seq}, &st.xs_${n}_lanes[0])'
				} else {
					'C.xcore_poll(${slots[si.name]}, &st.xs_${n}_lanes[0], &st.xs_${n}_lanes[1])'
				}
				setup << ['if C.xcore_layout_ok() != 0 && ${poll} != 0 {', '\tst.xs_${n}_have = true', '}']
				return TxSource{
					setup: setup
					have:  'st.xs_${n}_have'
					fill:  lane_unpack_lines(si, 'st.xs_${n}_lanes', 0, v, '')
				}
			}
			if i := words[si.name] {
				return TxSource{
					setup: ['mut ${v}_a := u32(0)', 'mut ${v}_b := u32(0)']
					have:  'C.ioc_get_ever(${i}, &${v}_a, &${v}_b) != 0'
					fill:  ['${v}.${si.val_field} = ${field_of_word(si.val_type, v + '_a')}']
				}
			}
			i := bytes[si.name] or { panic('loom2v: internal: sent signal "${si.name}" has no cell') }
			return TxSource{
				have: 'C.iocb_get_ever(${i}, &${v}) != 0'
			}
		}
	}
}

// tx_target_fields: the send path's state in the comm thread's struct — each frame's, what was last
// polled from a satellite, and the saturation count (a gateway's signal routes add to it too).
fn tx_target_fields(m Model) []string {
	mut out := []string{}
	for msg, list in tx_target_sigs(m) {
		out << tx_state_fields(m, [msg], tx_target_bus(m, list))
		for sname in list {
			si := m.sig_of[sname] or { continue }
			if !si.remote {
				continue
			}
			n := snake(sname)
			out << '\txs_${n}_have bool // a value has come from the satellite'
			if si.wide {
				if sig_lanes(si) > 1 {
					out << '\txs_${n}_seq u32'
				}
				out << '\txs_${n}_lanes [${sig_lanes(si)}]u32'
			} else {
				out << '\txs_${n}_lanes [2]u32'
			}
		}
	}
	if target_encodes(m) {
		out << '\ttx_sat com.TxSaturations // sent values com.encode_raw saturated (docs/communication.md)'
	}
	return out
}

// target_encodes: the comm thread encodes a sent value — a frame's, or a signal a gateway route
// forwards (route_reencode_lines).
fn target_encodes(m Model) bool {
	return tx_target_sigs(m).len > 0 || m.routes.any(it.signal != '')
}

// tx_target_init: at the comm thread's start.
fn tx_target_init(m Model) []string {
	mut out := []string{}
	for msg, list in tx_target_sigs(m) {
		out << tx_state_init(m, [msg], tx_target_bus(m, list), '\t')
	}
	return out
}

// tx_target_fns: a function per frame the comm thread sends.
fn tx_target_fns(m Model) []string {
	owner := tx_target_owner(m)
	mut out := []string{}
	for msg, list in tx_target_sigs(m) {
		out << tx_frame_fn(m, msg, list, tx_target_bus(m, list), owner)
	}
	return out
}

// tx_target_produce: the comm thread's pass over them, each behind 0x28 and its bus's NM (REQ-COM-007).
fn tx_target_produce(m Model) []string {
	owner := tx_target_owner(m)
	mut out := []string{}
	for msg, list in tx_target_sigs(m) {
		bus := tx_target_bus(m, list)
		// on [telemetry].bus, [nm]'s post-tick state; on a route bus, its own instance's; a bus
		// the satellite drives sleeps with the node
		crosses := m.view == '' && bus in m.part.bus_part
		nm := if m.view != '' {
			if sat_gate_on(m) { 'tx_on && ' } else { '' } // the gate word, sampled this pass
		} else if bus != m.telem.bus && !crosses {
			nm_route_gate(m, bus)
		} else if m.nm.on {
			'nm_up && '
		} else {
			''
		}
		gate := (nm + diag_tx_gate(m)).trim_string_right(' && ')
		out << tx_frame_call(msg, owner, gate, if crosses { sat_tx_var(bus) } else { gw_var(bus, m.telem.bus) }, 't1', '\t\t')
	}
	return out
}
