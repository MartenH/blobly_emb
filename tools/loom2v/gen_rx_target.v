module main

import toml
import tools.ecumodel

// The ThreadX comm thread's receive path (docs/diagnostics.md §3.2): the host bridge's templates
// (gen_rx.v) over the target's seams. Every received frame somebody uses is decoded by the DBC codec,
// so a frame carries what its DBC says, as on the PC; one with a deadline, E2E or SecOC is judged by
// com.RxMonitor too. A signal crosses to the FBs in a word of the scalar IOC pool; where it has a
// status, a lost count or a wide value, as its whole struct through the byte IOC (boards/common/iocb.c);
// a queued one into its queue (gen_queue.v), which has no cell.

// fb_read_counts: how many FB handlers read each signal.
fn fb_read_counts(doc toml.Doc) map[string]int {
	mut n := map[string]int{}
	for fb in ecumodel.app_units(doc) {
		for h in (fb.as_map()['handler'] or { toml.Any([]toml.Any{}) }).array() {
			for r in (h.as_map()['reads'] or { toml.Any([]toml.Any{}) }).array() {
				n[r.string()]++
			}
		}
	}
	return n
}

// fb_reads_of: the signals each FB's handlers read.
fn fb_reads_of(doc toml.Doc) map[string][]string {
	mut out := map[string][]string{}
	for fb in ecumodel.app_units(doc) {
		fm := fb.as_map()
		name := (fm['name'] or { toml.Any('') }).string()
		for h in (fm['handler'] or { toml.Any([]toml.Any{}) }).array() {
			for r in (h.as_map()['reads'] or { toml.Any([]toml.Any{}) }).array() {
				if r.string() !in (out[name] or { []string{} }) {
					out[name] << r.string()
				}
			}
		}
	}
	return out
}

// rx_target_sigs: the signals a ThreadX comm thread receives on CAN for somebody — an FB reads
// it, or a signal-status fault watches it — by DBC message, in declaration order.
fn rx_target_sigs(m Model) map[string][]string {
	mut out := map[string][]string{}
	if !m.target.threadx {
		return out
	}
	sources := fault_sources(m)
	for sname in m.sig_names {
		si := m.sig_of[sname] or { continue }
		if !si.external || !si.rx || (m.eth != '' && si.bus == m.eth) {
			continue
		}
		if m.view != '' && !m.bus_here(si.bus) {
			continue // the owner receives it, and hands it down
		}
		// each core decodes what its own FBs read of a bus a satellite drives; of the owner's, the
		// owner decodes for both
		by_core := m.view != '' || si.bus in m.part.bus_part
		reads := if by_core { m.fb_reads_owner[sname] or { 0 } } else { m.fb_reads[sname] or { 0 } }
		if reads == 0 && sname !in sources {
			continue
		}
		out[si.dbc_msg] << sname
	}
	return out
}

// rx_checked_msgs: the received frames whose signals say more than a value, sorted — a frame the COM
// receive rule judges, a signal with a status or a lost count, or one a fault watches. Their silences
// matter, so NM's sleep gates them, and a fault's or a monitored one is received on [telemetry].bus.
fn rx_checked_msgs(m Model) []string {
	mut out := []string{}
	for msg, list in rx_target_sigs(m) {
		bus := (m.sig_of[list[0]] or { SigInfo{} }).bus
		mut checked := rx_monitored(m, msg, bus)
		for sname in list {
			si := m.sig_of[sname] or { continue }
			if si.has_status || si.lost_type != '' || sname in fault_sources(m) {
				checked = true
			}
		}
		if checked {
			out << msg
		}
	}
	out.sort()
	return out
}

// rx_checked_frames: those frames, each with the bus it is judged on: the comm thread's
// [telemetry].bus, or the bus another core drives (gen_satcomm.v).
fn rx_checked_frames(m Model) []RxFrame {
	mut out := []RxFrame{}
	sigs := rx_target_sigs(m)
	for msg in rx_checked_msgs(m) {
		bus := (m.sig_of[sigs[msg][0]] or { SigInfo{} }).bus
		out << RxFrame{msg, if bus in m.part.bus_part { bus } else { rx_target_bus(m) }}
	}
	return out
}

// rx_iocb_idx: each signal crossing threads through the byte IOC — the eth signals first, at the
// indexes eth_iocb_idx gives them, then by name the CAN signals a word does not carry: a received one
// an FB reads (rx_word), a sent one an FB of this core writes (tx_word). The one numbering the FB
// glue, the comm and eth threads and boot share. A satellite's image has no pool of words: there every
// one is a byte cell, which holds a struct of one word as a word.
fn rx_iocb_idx(m Model) map[string]int {
	mut idx := eth_iocb_idx(m)
	mut names := []string{}
	for _, list in rx_target_sigs(m) {
		for sname in list {
			si := m.sig_of[sname] or { continue }
			if rx_read_alone(m, sname) && (!rx_word(si) || m.view != '') && si.queue == 0
				&& sname !in idx {
				names << sname
			}
		}
	}
	names << m.rx_groups.filter(!it.down).map(it.name)
	for _, list in tx_target_sigs(m) {
		for sname in list {
			si := m.sig_of[sname] or { continue }
			if !si.remote && (!tx_word(si) || m.view != '') && sname !in idx {
				names << sname
			}
		}
	}
	names.sort()
	base := idx.len
	for i, n in names {
		idx[n] = base + i
	}
	return idx
}

// CommStep is one step of the ThreadX comm thread's pass. comm_pass_order is the ONE order the
// generator emits them in (emit_run_target), with the reception gate re-sampled at every point that
// can change it, so no frame is judged by a stale gate:
//   housekeep  the routines' results read (a result published before a routine's deadline is in
//              its cell when the timeout is judged), then the connection's timers (S3, a pending
//              reset, a routine's timeout)
//   open       the pass clock; the gate's first sampling; signal-status faults' level steps
//   reports    the FBs' fault reports consumed, the routines' requests published
//   remote     a DoIP request served — then the gate re-sampled (a 0x28 over IP)
//   drain      the FIFO, frame by frame: a CAN request served re-samples the gate (a 0x28 on CAN);
//              an NM frame that wakes the network re-samples it and starts the operation cycle
//              (comm_nm_transition) before the next frame is judged
//   tick       NM's state machine
//   cycle      the operation cycle follows the tick — before settle consumes a deadline occurrence
//   settle     the gate's last sampling, the restart, the deadlines
//   persist    the snapshots after the pass's LAST consume, then the journal write — a DTC stored
//              is never one whose snapshot is still due
// (the producers — NM's gate, the diagnostic answer, telemetry, COM tx — follow, unchanged)
enum CommStep {
	housekeep
	open
	reports
	remote
	drain
	tick
	cycle
	settle
	persist
}

const comm_pass_order = [CommStep.housekeep, .open, .reports, .remote, .drain, .tick, .cycle, .settle,
	.persist]

// comm_nm_watched: an NM transition inside the drain matters to the pass — the gate waits on NM's
// sleep, or NM moves the operation cycle.
fn comm_nm_watched(m Model) bool {
	return m.nm.on && (rx_target_owner(m).awake != '' || (fault_target_on(m) && m.fault_cycle == ''))
}

// comm_nm_seen: NM's awake state as the drain last acted on it.
fn comm_nm_seen(m Model) []string {
	if !comm_nm_watched(m) {
		return []string{}
	}
	return ['\t\tmut nm_seen := g_nm.awake() // NM as the drain last acted on it']
}

// comm_nm_transition: after the NM arm, inside the drain — an NM frame that woke the network takes
// effect before the next frame: the gate re-sampled (the deadlines and loss suppression see the
// wake) and the operation cycle started, so an occurrence after the wake is recorded in it.
fn comm_nm_transition(m Model) []string {
	if !comm_nm_watched(m) {
		return []string{}
	}
	mut out := [
		'\t\t\tif g_nm.awake() != nm_seen { // an NM frame moved NM: what follows sees it',
		'\t\t\t\tnm_seen = g_nm.awake()',
	]
	out << rx_target_resample(m, '\t\t\t\t')
	if rx_target_owner(m).faults {
		// nothing from before the wake is a level a step may replay after it
		for src in fault_sources(m) {
			out << '\t\t\t\tst.fsrc_${snake(src)} = .never_received'
		}
	}
	out << fault_target_cycle(m, 'C.board_now_us()', '\t\t\t\t')
	out << '\t\t\t}'
	return out
}

// rx_target_bus: the bus the comm thread receives on (its telemetry bus).
fn rx_target_bus(m Model) string {
	return m.telem.bus
}

// rx_target_on: the comm thread has a receive path to keep state for — frames somebody uses, or a
// reception gate because a diagnostic server can switch reception off (0x28).
fn rx_target_on(m Model) bool {
	return m.target.threadx
		&& (rx_target_sigs(m).len > 0 || (m.isotp_conns.len > 0 && m.view == ''))
}

// rx_target_owner: the comm thread as an owner of the receive path — the fault memory g_fmem, the
// server's 0x28 gate, NM's sleep, the byte IOC.
fn rx_target_owner(m Model) RxOwner {
	idx := rx_iocb_idx(m)
	words := m.word_cells.clone()
	down := m.xdown_names.clone()
	return RxOwner{
		fmem: 'g_fmem'
		rx_on: if m.isotp_conns.len == 0 {
			''
		} else if m.view != '' {
			'rx_on' // from the gate word (gen_satcomm.v)
		} else {
			'g_diag.server.rx_enabled()'
		}
		awake: if !m.nm.on || rx_checked_msgs(m).len == 0 {
			''
		} else if m.view != '' {
			'awake'
		} else {
			'g_nm.awake()'
		}
		faults: m.faults.any(it.signal != '')
		publish: fn [m, idx, words, down] (si SigInfo, fld string) string {
			if si.queue > 0 {
				return queue_publish(m, si, '&${fld}')
			}
			mut lines := []string{}
			if i := idx[si.name] {
				lines << 'C.iocb_pub(${i}, &${fld}) // to the FBs, status and all'
			} else if i := words[si.name] {
				lines << 'C.ioc_pub(${i}, ${word_of(si.val_type, fld + '.' + si.val_field)}, u32(0)) // to the FBs'
			}
			if si.name in down {
				lines << 'xdown_pub_${snake(si.name)}(${fld}) // to the satellite readers, status and all'
			}
			return lines.join('\n')
		}
	}
}

// comm_state_fields: the comm thread's state for its CAN paths — the receive templates' (gen_rx.v),
// the send template's (gen_tx.v). In bss, never on its stack: it grows with the node.
fn comm_state_fields(m Model) []string {
	mut out := []string{}
	if rx_target_on(m) {
		out << rx_state_fields(m, rx_checked_frames(m), rx_target_owner(m))
		out << signal_fault_fields(m)
	}
	out << tx_target_fields(m)
	return out
}

// comm_state_struct: a type of its own, so the shared templates' `st.` reaches it (the thread points
// `st` at its bss instance).
fn comm_state_struct(m Model) []string {
	fields := comm_state_fields(m)
	if fields.len == 0 {
		return []string{}
	}
	mut out := ['', "// the comm thread's CAN state (gen_rx.v, gen_tx.v templates): what it receives, the reception",
		"// gate, the signal-status faults' debouncers, and each sent frame's schedule and protection",
		'struct Comm_state {', 'mut:']
	out << fields
	out << '}'
	return out
}

// comm_state_global: its bss instance.
fn comm_state_global(m Model) []string {
	if comm_state_fields(m).len == 0 {
		return []string{}
	}
	return ["\tg_comm_st Comm_state // the comm thread's CAN state (bss)"]
}

// comm_state_init: at the comm thread's start, after the fault memory is configured — the
// deadlines armed from now, the debouncers set, the sent frames' modes and keys.
fn comm_state_init(m Model) []string {
	if comm_state_fields(m).len == 0 {
		return []string{}
	}
	mut out := ['\tmut st := &g_comm_st']
	if rx_target_on(m) {
		out << rx_state_init(m, rx_checked_frames(m), 'C.board_now_us()', '\t')
		out << signal_fault_init(m, '\t')
	}
	out << tx_target_init(m)
	return out
}

// rx_target_top: the top of a pass, after the connection's housekeeping and before the fault
// memory consumes the FBs' reports — the clock, the gate's first sampling, and the signal-status
// faults' level steps (the host bridge's order).
fn rx_target_top(m Model) []string {
	if !rx_target_on(m) {
		return []string{}
	}
	owner := rx_target_owner(m)
	mut out := []string{}
	if rx_checked_frames(m).any(rx_monitored(m, it.msg, it.bus)) || owner.faults {
		out << "\t\tnow := C.board_now_us() // the receive rule's clock for this pass"
	}
	out << rx_gate_lines(m, rx_checked_frames(m), owner, '\t\t')
	if owner.faults {
		out << signal_fault_step_lines(m, owner, '\t\t')
	}
	return out
}

// rx_target_arms: the drain's branch per frame received on `bus` — decoded and published by the
// shared template where somebody uses it, and only counted where the node declares a signal of it that
// nobody reads. g_rx_count and g_rx_last are for an SWD reader (docs/bench.md): a frame arrived.
fn rx_target_arms(m Model, bus string) []string {
	mut out := []string{}
	owner := rx_target_owner(m)
	used := rx_target_sigs(m)
	mut seen := []string{}
	for sname in m.sig_names {
		si := m.sig_of[sname] or { continue }
		if !si.external || !si.rx || si.bus != bus || si.dbc_msg in seen
			|| (m.eth != '' && si.bus == m.eth) {
			continue
		}
		if m.view == '' && bus in m.part.bus_part && si.dbc_msg !in used {
			continue // it never crosses: the core that drives the bus counts it
		}
		seen << si.dbc_msg
		arm := if list := used[si.dbc_msg] {
			rx_frame_arm(m, si.dbc_msg, list, si.dbc_ext, bus, owner, '\t\t\t')
		} else {
			['\t\t\tif rx.id == ${si.dbc_msg}_id && rx.len == ${si.dbc_msg}_dlc && rx.ext == ${si.dbc_ext} { // read by nobody here',
				'\t\t\t}']
		}
		out << arm[0]
		out << '\t\t\t\tg_rx_count++'
		out << '\t\t\t\tg_rx_last = u32(rx.data[0]) | (u32(rx.data[1]) << 8) | (u32(rx.data[2]) << 16) | (u32(rx.data[3]) << 24)'
		out << arm[1..]
	}
	return out
}

// rx_target_resample: the gate re-sampled where a request was served inside the drain — a 0x28
// answered on arrival gates the frames queued behind it.
fn rx_target_resample(m Model, ind string) []string {
	if !rx_target_on(m) {
		return []string{}
	}
	return rx_gate_lines(m, rx_checked_frames(m), rx_target_owner(m), ind)
}

// rx_target_settle: after the drain, NM's tick and the cycle it moves — the gate's last sampling,
// the restart and the deadlines (their occurrences are captured at .persist).
fn rx_target_settle(m Model) []string {
	if !rx_target_on(m) {
		return []string{}
	}
	mut out := []string{}
	owner := rx_target_owner(m)
	sigs := rx_target_sigs(m)
	mut list_of := map[string][]string{}
	for msg in rx_checked_msgs(m) {
		list_of[msg] = sigs[msg] or { []string{} }
	}
	out << rx_settle_lines(m, rx_checked_frames(m), list_of, owner, '\t\t')
	return out
}

// rx_target_boot: the byte-IOC arena of each CAN signal that crosses whole, sized to its struct.
fn rx_target_boot(m Model) []string {
	mut out := []string{}
	eth := eth_iocb_idx(m)
	idx := rx_iocb_idx(m)
	mut names := idx.keys().filter(it !in eth)
	names.sort()
	for n in names {
		out << '\tC.iocb_cfg(${idx[n]}, u16(sizeof(${m.v_type(n)}))) // ${n}'
	}
	return out
}

// diag_tx_gate: the comm thread's application producers wait on 0x28's transmit gate too.
fn diag_tx_gate(m Model) string {
	if m.target.threadx && m.isotp_conns.len > 0 && m.view == '' {
		return 'g_diag.server.tx_enabled() && '
	}
	return ''
}

// validate_rx_target: each byte-IOC cell has ONE reader slot, so a received signal that crosses whole
// is read from one FB thread — unless the struct is one word, which any number of threads may read.
fn validate_rx_target(m Model) {
	idx := rx_iocb_idx(m)
	eth := eth_iocb_idx(m)
	for sname, _ in idx {
		si := m.sig_of[sname] or { continue }
		if sname in eth || ecumodel.signal_struct_size(si.fields.map(it.typ)) <= 4 {
			continue // a struct of one word is one plain load, for any number of readers
		}
		mut threads := []string{}
		for fb, thr in m.part.fb_thread {
			if !m.part_here(m.part.thread_part[thr] or { '' }) {
				continue // a satellite reader has its owner->satellite channel, not this cell
			}
			if sname in (m.fb_reads_by[fb] or { []string{} }) && thr !in threads
				&& rx_group_of(m, sname, thr, false) == none {
				threads << thr
			}
		}
		if threads.len > 1 {
			threads.sort()
			panic('loom2v: [target] kind="threadx": received signal "${sname}" is read on ${threads.len} threads (${threads.join(', ')}) — its byte-IOC cell has one reader slot; read it on one thread')
		}
	}
}
