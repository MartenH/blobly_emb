// loom2v's owner -> satellite signal emission — the "down" half of the cross-core transport.
//
// A signal produced on the OWNER image (by an owner FB, or decoded from a bus by the comm thread)
// that an FB in a satellite image READS gets a down channel in the board's owner-written window
// (xcore_map.h XCORE_OW_*): a word cell when it has one lane, an xioc_n ring when wider; written by the one owner context that produces the
// signal and read by the satellite FB wrapper. Readers are derived from the FBs' `reads`, never
// from a signal's single `to`, so an owner FB and a satellite FB may read one signal (the writer
// feeds both). Nothing is configured: the channel exists because of where the FBs are placed
// (docs/multi-image.md, REQ-INV-006).
//
// The seams are shared C, linked by symbol (glue_build_lines): boards/common/xcore_owner.c
// (begin / per-channel init / commit at boot, the writer) and boards/common/xcore_sat.c (the
// gated reader, whose state the reading thread holds).
module main

import toml
import tools.ecumodel

// xlane_types: the field types a cross-core channel carries, packed into its u32 lanes (lane_layout;
// a 64-bit one takes two, low word first). A channel is copied whole under its sequence stamp, so a 64-bit field never
// tears across its two lanes.
const xlane_types = ['bool', 'u8', 'u16', 'u32', 'i8', 'i16', 'i32', 'f32', 'u64', 'i64', 'f64']

// rx_status_names: RxStatus in declaration order (its value is the index) — the ONE list the enum
// (emit_signals) and its cross-core lane decode (xlane_helpers) are both written from
const rx_status_names = ['never_received', 'ok', 'timeout', 'integrity']
const rx_status_notes = ['no good frame yet', 'the value came from a good frame',
	'the reception deadline passed (silence is the newest fact)',
	'the newest frame failed its E2E CRC or its SecOC check']

// xlane_max: lanes per channel — one 64 B PDU (xioc.h XIOC_MAX_WORDS).
const xlane_max = 16

// field_bytes: the bytes a field takes in a channel.
fn field_bytes(typ string) int {
	return match typ {
		'u64', 'i64', 'f64' { 8 }
		'u16', 'i16' { 2 }
		'u8', 'i8', 'bool', 'RxStatus' { 1 }
		else { 4 }
	}
}

// LanePos is where a field sits in its signal's lanes: the lane, and the bit in it (0 but for a
// field narrower than the lane).
struct LanePos {
	lane  int
	shift int
}

// lane_layout: where each field of a signal sits and the lanes they take together: the widest
// fields first, then in declaration order, each beside the last, so no field straddles two lanes
// but a 64-bit one, which takes two whole ones. The one layout both cores' code is written from.
fn lane_layout(fields []SigField) ([]LanePos, int) {
	mut pos := []LanePos{len: fields.len}
	mut at := 0 // bytes
	for width in [8, 4, 2, 1] {
		for i, f in fields {
			if field_bytes(f.typ) == width {
				pos[i] = LanePos{at / 4, 8 * (at % 4)}
				at += width
			}
		}
	}
	return pos, (at + 3) / 4
}

// sig_lanes: the u32 lanes a signal's whole struct takes.
fn sig_lanes(si SigInfo) int {
	_, n := lane_layout(si.fields)
	return n
}

// field_value: field `name` of the signal whose lanes start at `arr`[base].
fn field_value(si SigInfo, name string, arr string, base int) string {
	pos, _ := lane_layout(si.fields)
	for i, f in si.fields {
		if f.name == name {
			return lane_value(f.typ, arr, LanePos{base + pos[i].lane, pos[i].shift})
		}
	}
	panic('loom2v: signal "${si.name}" has no field "${name}"')
}

// xioc_n_bytes: one xioc_n channel's footprint (xioc.h XIOC_N_BYTES): a 32 B header plus four
// slots of one seq word and the lanes, rounded up to the 32 B line.
fn xioc_n_bytes(lanes int) int {
	return (32 + 4 * 4 * (1 + lanes) + 31) & ~31
}

// XWin is one window's layout (boards/common/xioc.h "a window of channels"): each channel's byte
// offset, how many of them are word cells, and the bytes taken.
struct XWin {
mut:
	off   map[string]int
	cells int
	total int
}

// xwin_layout lays `names` out by their lanes, in order: the one-lane channels first as word cells
// — a word each, then a published byte each, rounded up to 32 B — and a ring for every wider one.
fn xwin_layout(names []string, lanes map[string]int) XWin {
	mut w := XWin{}
	for n in names {
		if lanes[n] or { 0 } == 1 {
			w.off[n] = 4 * w.cells
			w.cells++
		}
	}
	w.total = (5 * w.cells + 31) & ~31
	for n in names {
		if n !in w.off {
			w.off[n] = w.total
			w.total += xioc_n_bytes(lanes[n] or { 0 })
		}
	}
	return w
}

// lane_type_issue: why a field cannot ride a lane ('' = it can). `status_ok` admits a received
// signal's RxStatus, which a down channel carries as one byte.
fn lane_type_issue(sname string, f SigField, status_ok bool) string {
	if f.typ in xlane_types || (status_ok && f.typ == 'RxStatus') {
		return ''
	}
	return 'cross-core signal "${sname}" field "${f.name}" is ${f.typ} — a lane carries ' +
		'${xlane_types.join(' / ')}'
}

// lane_words: each lane of a signal as one u32 expression, from the expressions `lo` (a field's
// value as a u32, its bits past the field's width 0) and `hi` (a 64-bit field's upper word).
fn lane_words(fields []SigField, lo []string, hi []string) []string {
	pos, lanes := lane_layout(fields)
	mut words := [][]string{len: lanes}
	for i, f in fields {
		p := pos[i]
		words[p.lane] << if p.shift == 0 { lo[i] } else { '(${lo[i]} << ${p.shift})' }
		if field_bytes(f.typ) == 8 {
			words[p.lane + 1] << hi[i]
		}
	}
	return words.map(it.join(' | '))
}

// lane_pack_lines: `arr`[..] = the fields of `src` (an expression of the signal's struct), where
// lane_layout puts them — the one lane encode both directions use.
fn lane_pack_lines(si SigInfo, src string, arr string, ind string) []string {
	mut lo := []string{}
	mut hi := []string{}
	for f in si.fields {
		x := '${src}.${snake(f.name)}'
		lo << match f.typ {
			'u32' { x }
			'bool' { '(if ${x} { u32(1) } else { u32(0) })' }
			'f32' { 'xlane_f32_bits(${x})' }
			'u64', 'i64' { 'u32(u64(${x}))' }
			'f64' { 'u32(xlane_f64_bits(${x}))' }
			'i8', 'RxStatus' { 'u32(u8(${x}))' }
			'i16' { 'u32(u16(${x}))' }
			else { 'u32(${x})' }
		}
		hi << if f.typ == 'f64' {
			'u32(xlane_f64_bits(${x}) >> 32)'
		} else {
			'u32(u64(${x}) >> 32)'
		}
	}
	words := lane_words(si.fields, lo, hi)
	mut g := []string{}
	for k, w in words {
		g << '${ind}${arr}[${k}] = ${w}'
	}
	return g
}

// cells_to_lanes: a signal's lanes from its fields as the u32s an IOC cell, a parameter or the
// journal carries (`cells`, one a field: a signed one sign- or zero-extended, a bool 0 or 1), as one
// array literal. No field of 64 bits: a cell has none.
fn cells_to_lanes(fields []SigField, cells []string) string {
	mut lo := []string{}
	for i, f in fields {
		lo << match field_bytes(f.typ) {
			1 { 'u32(u8(${cells[i]}))' }
			2 { 'u32(u16(${cells[i]}))' }
			else { cells[i] }
		}
	}
	return '[${lane_words(fields, lo, []string{len: fields.len}).join(', ')}]!'
}

// lanes_to_cell: field `name` from the lanes at `arr`[base], as the u32 an IOC cell carries.
fn lanes_to_cell(si SigInfo, name string, arr string, base int) string {
	v := field_value(si, name, arr, base)
	if si.fields.any(it.name == name && it.typ == 'bool') {
		return 'if ${v} { u32(1) } else { u32(0) }'
	}
	return 'u32(${v})'
}

// lane_value: the value of a field of type `typ` at `p` of `arr` — the inverse of lane_pack_lines.
fn lane_value(typ string, arr string, p LanePos) string {
	l := '${arr}[${p.lane}]'
	hi := '${arr}[${p.lane + 1}]'
	at := if p.shift == 0 { l } else { '${l} >> ${p.shift}' }
	return match typ {
		'u32' { l }
		'bool' { 'u8(${at}) != 0' }
		'f32' { 'xlane_f32_from(${l})' }
		'u64' { '(u64(${hi}) << 32) | u64(${l})' }
		'i64' { 'i64((u64(${hi}) << 32) | u64(${l}))' }
		'f64' { 'xlane_f64_from((u64(${hi}) << 32) | u64(${l}))' }
		'RxStatus' { 'xlane_rx_status(u8(${at}))' }
		else { '${typ}(${at})' }
	}
}

// lane_unpack_lines: `dst`'s fields from `arr` starting at lane `base`.
fn lane_unpack_lines(si SigInfo, arr string, base int, dst string, ind string) []string {
	return si.fields.map('${ind}${dst}.${snake(it.name)} = ${field_value(si, it.name, arr, base)}')
}

// xlane_helpers: the bit casts f32/f64 lanes need, emitted once into an image that carries one.
fn xlane_helpers(sigs []SigInfo) []string {
	mut f32s := false
	mut f64s := false
	mut status := false
	for si in sigs {
		for f in si.fields {
			f32s = f32s || f.typ == 'f32'
			f64s = f64s || f.typ == 'f64'
			status = status || f.typ == 'RxStatus'
		}
	}
	mut g := []string{}
	if status {
		g << ''
		g << "// a received signal's RxStatus crosses cores as its enum value, one byte"
		g << 'fn xlane_rx_status(l u8) sig.RxStatus {'
		g << '\treturn match l {'
		for i, name in rx_status_names {
			if i > 0 {
				g << '\t\t${i} { .${name} }'
			}
		}
		g << '\t\telse { .${rx_status_names[0]} }'
		g << '\t}'
		g << '}'
	}
	if f32s {
		g << ''
		g << '// an f32 field crosses cores as its bits (one lane)'
		g << '@[inline]'
		g << 'fn xlane_f32_bits(x f32) u32 {'
		g << '\treturn unsafe { *(&u32(&x)) }'
		g << '}'
		g << ''
		g << '@[inline]'
		g << 'fn xlane_f32_from(l u32) f32 {'
		g << '\treturn unsafe { *(&f32(&l)) }'
		g << '}'
	}
	if f64s {
		g << ''
		g << '// an f64 field crosses cores as its bits (two lanes, low word first)'
		g << '@[inline]'
		g << 'fn xlane_f64_bits(x f64) u64 {'
		g << '\treturn unsafe { *(&u64(&x)) }'
		g << '}'
		g << ''
		g << '@[inline]'
		g << 'fn xlane_f64_from(l u64) f64 {'
		g << '\treturn unsafe { *(&f64(&l)) }'
		g << '}'
	}
	return g
}

// xcore_sigs: every signal that crosses cores (either direction), for xlane_helpers.
fn xcore_sigs(m Model) []SigInfo {
	mut out := []SigInfo{}
	for n in m.xcore_names {
		out << m.sig_of[n] or { continue }
	}
	for n in m.xdown_names {
		out << m.lane_sig(n)
	}
	return out
}

// FbRW is one FB as the derivation sees it: where it runs and what its handlers read and write.
struct FbRW {
	name   string
	part   string
	thread string
	reads  []string
	writes []string
}

// fb_rw_list: every [[fb]] with its partition, thread, reads and writes (ecumodel.fb_places, the
// one walk of the FBs placement reads)
fn fb_rw_list(doc toml.Doc) []FbRW {
	return ecumodel.fb_places(doc).map(FbRW{
		name:   it.name
		part:   it.part
		thread: it.thread
		reads:  it.reads
		writes: it.writes
	})
}

// ep_part: the partition a signal endpoint names — a partition itself, or the partition of the
// thread it names ('' for a bus, `io`, or anything else).
fn ep_part(p PartMap, ep string) string {
	if ep in p.core_of {
		return ep
	}
	return p.thread_part[ep] or { '' }
}

// fb_reads_owner: how many OWNER FBs (not in a satellite partition) read each signal — what the
// owner's IOC cells, and byte-IOC cells are allocated for.
fn fb_reads_owner(fbs []FbRW, p PartMap) map[string]int {
	mut n := map[string]int{}
	for fb in fbs {
		if p.external[fb.part] or { false } {
			continue
		}
		for r in fb.reads {
			n[r]++
		}
	}
	return n
}

// XDown is the derived owner -> satellite map: the down channels in declaration order, each one's
// offset in the owner window and its lane count.
struct XDown {
mut:
	names []string
	off   map[string]int
	lanes map[string]int
	param map[string]bool // a [[param]]'s channel: its fields as param_pub publishes them
	// a persisted signal a satellite FB writes: the journal's restore, read once by the writer's
	// thread before its first dispatch (REQ-PLACE-006) — never an FB input
	persist map[string]bool
	total   int
	cells   int // the one-word channels, laid first (xwin_layout)
}

// XDownAlso is what goes down beside the signals.
@[params]
struct XDownAlso {
	gate bool // what silences a bus the satellite drives (gen_satcomm.v)
}

// xdown_derive decides which signals need a down channel and lays them out, or says why a
// satellite reader cannot be served. `params` are the node's [[param]]s. `eth` the eth bus name ('' = none).
fn xdown_derive(sig_names []string, sig_of map[string]SigInfo, groups []RxGroup, params []ParamCfg, p PartMap, fbs []FbRW, eth string, also XDownAlso) !XDown {
	mut d := XDown{}
	for sname in sig_names {
		si := sig_of[sname] or { continue }
		if si.queue > 0 {
			continue // events have their own place (gen_xqueue.v)
		}
		sat := fbs.filter(sname in it.reads && (p.external[it.part] or { false }))
		if sat.len == 0 {
			continue
		}
		if si.rx && si.bus in p.bus_part {
			continue // received on the core that reads it (gen_satcomm.v)
		}
		fp := ep_part(p, si.from)
		if fp != '' && (p.external[fp] or { false }) {
			continue // produced on a satellite: the up direction (or local to that image)
		}
		for r in sat {
			if (p.image[r.part] or { '' }) == '' {
				return error('signal "${sname}" is read by fb "${r.name}" in partition "${r.part}", ' +
					'a hand-written satellite (external = true) — owner->satellite channels are ' +
					'generated for image = partitions only (docs/multi-image.md)')
			}
		}
		if groups.any(it.down && sname in it.sigs) {
			continue // it crosses with its frame, below
		}
		if si.rx && eth != '' && si.bus == eth {
			return error('signal "${sname}" is received on the eth bus, which the eth thread owns; a ' +
				'satellite fb ("${sat[0].name}") reading it is not generated (docs/multi-image.md) — ' +
				'read it on the owner image')
		}
		if si.external && !si.rx {
			return error('signal "${sname}" is sent on bus "${si.bus}" and read by satellite fb ' +
				'"${sat[0].name}" — a signal the comm thread transmits is not also an fb input, on ' +
				'one core or two; write a second signal for the reader')
		}
		for f in si.fields {
			issue := lane_type_issue(sname, f, si.rx)
			if issue != '' {
				return error(issue)
			}
		}
		lanes := sig_lanes(si)
		if lanes < 1 || lanes > xlane_max {
			return error('cross-core signal "${sname}" takes ${lanes} lanes — a channel carries ' +
				'1..${xlane_max} (one PDU, 64 B); a bigger payload is bulk, not a signal ' +
				'(docs/bulk-transport.md)')
		}
		if !si.rx {
			mut writers := []string{}
			for fb in fbs {
				if sname in fb.writes && fb.thread !in writers {
					writers << fb.thread
				}
			}
			if writers.len > 1 {
				writers.sort()
				return error('cross-core signal "${sname}" is written from ${writers.len} threads ' +
					'(${writers.join(', ')}) — a channel has exactly ONE producer context (SPSC); ' +
					'keep its writers on one thread or split the signal')
			}
		}
		d.names << sname
		d.lanes[sname] = lanes
	}
	// a received frame of which the satellite reads several signals: one channel (gen_frame.v)
	for g in groups.filter(it.down) {
		d.names << g.name
		d.lanes[g.name] = sig_lanes(g.si)
	}
	// a parameter a satellite FB reads: its fields as param_pub lays them (REQ-PLACE-007)
	for pc in params {
		sat := fbs.filter(pc.name in it.reads && (p.external[it.part] or { false }))
		if sat.len == 0 {
			continue
		}
		for r in sat {
			if (p.image[r.part] or { '' }) == '' {
				return error('parameter "${pc.name}" is read by fb "${r.name}" in partition "${r.part}", ' +
					'a hand-written satellite (external = true) — owner->satellite channels are ' +
					'generated for image = partitions only (docs/multi-image.md)')
			}
		}
		d.names << pc.name
		d.lanes[pc.name] = sig_lanes(pc.sig())
		d.param[pc.name] = true
	}
	// a persisted signal a satellite FB writes: the restored value, written by
	// the owner's boot before the satellite is released (REQ-PLACE-006)
	for sname in sig_names {
		si := sig_of[sname] or { continue }
		if si.persist == '' {
			continue
		}
		wp := ep_part(p, si.from)
		if wp == '' || (p.image[wp] or { '' }) == '' {
			continue // on the owner, or a hand-written satellite (derive_nvm refuses it)
		}
		d.names << sname
		d.lanes[sname] = sig_lanes(si)
		d.persist[sname] = true
	}
	if also.gate {
		d.names << sat_gate_name
		d.lanes[sat_gate_name] = 1
	}
	w := xwin_layout(d.names, d.lanes)
	d.off = w.off.clone()
	d.cells = w.cells
	d.total = w.total
	return d
}

// xdown_fb_input: whether an FB on a satellite reads `name` from a down channel each dispatch —
// every down channel but a persisted signal's restore, which seeds the writer's cell once.
fn xdown_fb_input(m Model, name string) bool {
	return name in m.xdown_off && !(m.xdown_persist[name] or { false })
}

// xdown_on: anything in the owner-written window.
fn xdown_on(m Model) bool {
	return m.xdown_names.len > 0 || m.fault_xdn_off.len > 0 || m.xqueues.len > 0
}

// xdown_gen_h: the down channels' part of gen/xcore_gen.h — offsets in the owner window, lane
// counts and the window budget.
fn xdown_gen_h(m Model) []string {
	if !xdown_on(m) {
		return []string{}
	}
	mut g := [
		'/* owner -> satellite channels (xioc.h): byte offsets inside the owner-written window',
		' * (xcore_map.h XCORE_OW_CH_ADDR); words = u32 lanes. The owner inits + writes, the satellite reads. */',
	]
	for sname in m.xdown_names {
		u := snake(sname).to_upper()
		g << '#define XCORE_OW_${u}_OFF ${m.xdown_off[sname] or { 0 }}u'
		g << '#define XCORE_OW_${u}_WORDS ${m.xdown_lanes[sname] or { 0 }}u'
	}
	g << fault_ow_gen_h(m)
	if m.xdown_cells > 0 {
		g << '#define XCORE_OW_CELLS ${m.xdown_cells}u /* the one-word channels, first in the window */'
	}
	g << '#define XCORE_OW_TOTAL ${m.xdown_total}u'
	g << '#if defined(XCORE_OW_MAX) && (XCORE_OW_TOTAL > XCORE_OW_MAX)'
	g << '#error "owner->satellite channels overflow the owner window — grow XCORE_OW_MAX (xcore_map.h) or shed signals"'
	g << '#endif'
	return g
}

// xdown_layout_desc: the down channels' part of the layout-id string. `o:` marks the direction.
fn xdown_layout_desc(m Model) string {
	mut desc := ''
	for sname in m.xdown_names {
		mut fs := ''
		if pc := param_of(m, sname) {
			fs = field_schema(pc.sig().fields)
			desc += 'o:${sname}:ow+${m.xdown_off[sname] or { 0 }}:${m.xdown_lanes[sname] or { 0 }}[p:${fs}]|'
			continue
		}
		si := m.lane_sig(sname)
		if m.xdown_persist[sname] or { false } {
			fs = 'n:' // the journal's restore, not an FB input
		}
		fs += field_schema(si.fields)
		desc += 'o:${sname}:ow+${m.xdown_off[sname] or { 0 }}:${m.xdown_lanes[sname] or { 0 }}[${fs}]|'
	}
	return desc
}

// xdown_owner_decls: the owner's seams (boards/common/xcore_owner.c).
// Every satellite owner declares begin/commit, channels or not: its boot retracts and re-acks the
// window, so a satellite built for down channels this owner no longer has reads never-fresh.
fn xdown_owner_decls(m Model) []string {
	if !has_satellite(m) {
		return []string{}
	}
	mut g := [
		'fn C.xcore_owner_begin() // owner->satellite window: retract the ack, new boot nonce',
		'fn C.xcore_owner_commit() // publish the ack: the satellite may read the down channels',
	]
	if xdown_on(m) {
		g << 'fn C.xcore_ow_init(u32, u32) // one down channel (window offset, lanes), seeded per boot'
		g << 'fn C.xcore_opub_n(u32, u32, &u32) // down channel writer (window offset, lanes, &lanes[0])'
	}
	return g
}

// xdown_boot_lines: the owner's window bring-up, emitted in boot() BEFORE the satellite is
// released, so the satellite never sees a channel of this boot before it is initialised — on every
// satellite owner, so the retained ack of an earlier build is always retracted.
fn xdown_boot_lines(m Model) []string {
	if !has_satellite(m) {
		return []string{}
	}
	mut g := ['\tC.xcore_owner_begin() // owner->satellite window: retract, then init, then publish']
	for sname in m.xdown_names {
		g << '\tC.xcore_ow_init(u32(${m.xdown_off[sname] or { 0 }}), u32(${m.xdown_lanes[sname] or { 0 }})) // ${sname}'
	}
	for fb in fault_fbs(m) {
		if off := m.fault_xdn_off[fb] {
			g << "\tC.xcore_ow_init(u32(${off}), u32(${fault_ctl_lanes(m, fb)})) // ${fb}'s fault control"
		}
	}
	g << xqueue_init_lines(m, '')
	g << '\tC.xcore_owner_commit()'
	return g
}

// xdown_pub_fns: one writer per down channel — the signal's struct packed into lanes and
// published. Called by the owner FB that writes it, or by the comm thread's receive.
fn xdown_pub_fns(m Model) []string {
	mut g := []string{}
	for sname in m.xdown_names {
		if (m.xdown_param[sname] or { false }) || (m.xdown_persist[sname] or { false }) {
			continue // param_pub, or the journal's restore, writes these
		}
		if sname == sat_gate_name {
			continue // the comm thread's pass writes it (sat_gate_publish)
		}
		si := m.lane_sig(sname)
		n := snake(sname)
		g << ''
		g << '// ${sname} -> the satellite (owner->satellite channel, xcore_gen.h XCORE_OW_${n.to_upper()}_OFF)'
		g << 'fn xdown_pub_${n}(v ${m.v_type(sname)}) {'
		g << '\tmut l := [${m.xdown_lanes[sname] or { 0 }}]u32{}'
		g << lane_pack_lines(si, 'v', 'l', '\t')
		g << '\tC.xcore_opub_n(u32(${m.xdown_off[sname] or { 0 }}), ${m.xdown_lanes[sname] or { 0 }}, &l[0])'
		g << '}'
	}
	return g
}

// xdown_reader_decls: the satellite's seam (boards/common/xcore_sat.c), when `part` reads one.
fn xdown_reader_decls(m Model, part string) []string {
	if !xdown_reads(m, part) {
		return []string{}
	}
	return ['fn C.xcore_down_read(u32, u32, &u32) int // owner->satellite reader: (window offset, lanes, &state[0]); 1 = state holds a value of this owner boot']
}

// xdown_reads: whether an FB of `part` reads a down channel.
fn xdown_reads(m Model, part string) bool {
	if fault_sat_fbs(m, part).len > 0 {
		return true // a fault-owning FB reads its control
	}
	if sat_gate_on(m) && sat_buses(m, part).len > 0 {
		return true // its comm thread reads the gate word
	}
	for c in m.part.by_part[part] or { []toml.Any{} } {
		name := (c.as_map()['name'] or { toml.Any('') }).string()
		if (m.fb_reads_by[name] or { []string{} }).any(it in m.xdown_off
			|| rx_group_of(m, it, '', true) != none) {
			return true
		}
	}
	return false
}

// xreader_state_fields: the cross-core reader state a thread holds, one array per signal it reads
// — the satellite's down channels ([nonce, seq, lanes...]) or, on the owner, wide up channels
// ([seq, lanes...]). In the thread's own state, so any number of reader threads is safe: the
// reader writes nothing shared. A one-word channel is read whole on every dispatch, so its reader
// keeps nothing (xreader_local).
fn xreader_state_fields(m Model, reads []string, image_part string) []string {
	mut g := []string{}
	mut names := []string{}
	for rn in reads {
		gr := rx_group_of(m, rn, '', true) or { RxGroup{} }
		n := if image_part != '' && gr.name != '' { gr.name } else { rn }
		if n !in names {
			names << n
		}
	}
	for rn in names {
		if image_part != '' && xdown_fb_input(m, rn) {
			if m.xdown_lanes[rn] or { 0 } == 1 {
				continue
			}
			g << '\txr_${snake(rn)} [${(m.xdown_lanes[rn] or { 0 }) + 2}]u32 // ${rn}: owner nonce, seq, lanes (xcore_down_read)'
		} else if image_part == '' && m.target.threadx && rn in m.xcore_xw_off {
			si := m.sig_of[rn] or { continue }
			if sig_lanes(si) == 1 {
				continue
			}
			g << '\txr_${snake(rn)} [${sig_lanes(si) + 1}]u32 // ${rn}: seq, lanes (xcore_poll_n)'
		}
	}
	return g
}

// xreader_local: where a reader's array of `n` words for signal `rn` is — the thread's state, or for
// a one-word channel (`lanes` 1) a local, whose declaration it appends to `g`.
fn xreader_local(rn string, lanes int, n int, mut g []string) string {
	name := 'xr_${snake(rn)}'
	if lanes != 1 {
		return 'st.${name}'
	}
	g << '\tmut ${name} := [${n}]u32{}'
	return name
}

// xdown_read_lines: a satellite FB wrapper's read of down channel `rn` into `inp`.
fn xdown_read_lines(m Model, rn string) []string {
	n := snake(rn)
	lanes := m.xdown_lanes[rn] or { 0 }
	mut g := ["\t// ${rn} from the owner image: the port default (a parameter's declared one) until the owner publishes in this boot"]
	xr := xreader_local(rn, lanes, lanes + 2, mut g)
	g << '\tif C.xcore_down_read(u32(${m.xdown_off[rn] or { 0 }}), u32(${lanes}), &${xr}[0]) != 0 {'
	if pc := param_of(m, rn) {
		// param_pub's lanes
		g << lane_unpack_lines(pc.sig(), xr, 2, 'inp.${n}', '\t\t')
		// no value of this owner boot (a build the gate refuses): what an uncoded vehicle runs
		g << '\t} else {'
		for f in pc.fields {
			g << if f.typ == 'bool' {
				'\t\tinp.${n}.${snake(f.name)} = ${f.def != 0}'
			} else {
				'\t\tinp.${n}.${snake(f.name)} = ${f.typ}(${f.def})'
			}
		}
	} else {
		si := m.sig_of[rn] or { SigInfo{} }
		g << lane_unpack_lines(si, xr, 2, 'inp.${n}', '\t\t')
	}
	g << '\t}'
	return g
}

// xup_wide_read_lines: an owner FB wrapper's read of WIDE up channel `rn` (satellite -> owner),
// gated on the layout handshake like the pair read; the port default until the first value.
fn xup_wide_read_lines(m Model, rn string) []string {
	si := m.sig_of[rn] or { SigInfo{} }
	n := snake(rn)
	mut g := []string{}
	xr := xreader_local(rn, sig_lanes(si), 2, mut g)
	g << '\tif C.xcore_layout_ok() != 0 { // trust cross-core channels only once the satellite acks a matched build'
	g << '\t\tC.xcore_poll_n(u32(${m.xcore_xw_off[rn] or { 0 }}), ${sig_lanes(si)}, &${xr}[0], &${xr}[1])'
	g << '\t\tif ${xr}[0] != 0 {'
	g << lane_unpack_lines(si, xr, 1, 'inp.${n}', '\t\t\t')
	g << '\t\t}'
	g << '\t}'
	return g
}

// xup_state_lines: the newest value of satellite signal `sname`'s up channel into the reader state `r`, behind the
// layout gate: [0] the reader's seq, 0 until a first value, then the lanes, which keep the last one
// while nothing newer came.
fn xup_state_lines(m Model, sname string, r string, ind string) []string {
	si := m.sig_of[sname] or { SigInfo{} }
	return ['${ind}if C.xcore_layout_ok() != 0 { // ${sname}: an FB on the satellite writes it',
		'${ind}\tC.xcore_poll_n(u32(${m.xcore_xw_off[sname] or { 0 }}), ${sig_lanes(si)}, &${r}[0], &${r}[1])',
		'${ind}}']
}

// comm_up_state: the comm thread's own reader of a comm_ups signal, among the module globals.
fn comm_up_state(m Model, sname string, what string) string {
	return '\t${comm_up_var(sname)} [${sig_lanes(m.sig_of[sname] or { SigInfo{} }) + 1}]u32 // ${sname}\'s up channel, ${what}\'s reader: seq, lanes (xcore_poll_n)'
}

fn comm_up_var(sname string) string {
	return 'g_commx_${snake(sname)}'
}

// up_pub_lines: a satellite FB wrapper's publish of up signal `wn` (satellite -> owner) — the wide
// channel's lanes, or the {a, b} pair slot. Field order = lane order = wire order.
fn up_pub_lines(m Model, si SigInfo, wn string) []string {
	n := snake(wn)
	if xoff := m.xcore_xw_off[wn] {
		mut g := ['\tmut xw_${n} := [${sig_lanes(si)}]u32{}']
		g << lane_pack_lines(si, 'outp.${n}', 'xw_${n}', '\t')
		g << '\tC.xcore_pub_n(u32(${xoff}), ${sig_lanes(si)}, &xw_${n}[0])'
		return g
	}
	b_expr := if si.fields.len > 1 {
		'u32(outp.${n}.${snake(si.fields[1].name)})'
	} else {
		'u32(0)'
	}
	return ['\tC.xcore_pub(${m.xcore_idx[wn] or { 0 }}, u32(outp.${n}.${snake(si.fields[0].name)}), ${b_expr})']
}
