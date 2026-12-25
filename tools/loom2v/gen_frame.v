module main

import tools.ecumodel
import toml

// The signals of one received CAN frame, handed on as ONE value: they arrive together, one thread
// decodes them and one check covers them all, so they cross in one cell with one status and one lost
// count, and a reader never sees half of one frame beside half of the next. Each reading thread gets
// the signals ITS FBs read, in a cell of its own (a cell has one reader); the satellite's threads
// share one owner->satellite channel (gen_xdown.v), whose readers write nothing shared. A thread that
// reads one signal of a frame reads that signal's own cell, as before.
// Generated for the PC and the boards alike; the FBs' ports are unchanged.

struct RxGroup {
	name   string // the generated struct
	msg    string
	bus    string
	reader string // the thread that reads it (a board), its partition (the PC, one thread each)
	down   bool   // read on the satellite, through an owner->satellite channel
	sigs   []string
	si     SigInfo // the struct's fields as a signal's, so the lane code and the cell sizes take it
}

// rx_group_field: the group's field that carries signal `sname`'s value.
fn rx_group_field(sname string) string {
	return 'v_${snake(sname)}'
}

const rx_group_status = 'rx_status'
const rx_group_lost = 'rx_lost'

// rx_group_sig: the fields of a group, widest first, so the struct has no holes.
fn rx_group_sig(name string, members []SigInfo) SigInfo {
	mut all := members.map(SigField{
		name: rx_group_field(it.name)
		typ:  it.val_type
	})
	lost := members.map(it.lost_type)
	if 'u32' in lost {
		all << SigField{rx_group_lost, 'u32'}
	} else if 'u16' in lost {
		all << SigField{rx_group_lost, 'u16'}
	}
	if members.any(it.has_status) {
		all << SigField{rx_group_status, 'RxStatus'}
	}
	mut fields := []SigField{}
	for size in [8, 4, 2, 1] {
		fields << all.filter(field_bytes(it.typ) == size)
	}
	return SigInfo{
		name:   name
		rx:     true
		fields: fields
	}
}

// rx_groupable: a received CAN signal that may share its frame's cell. Not a queued one (each event
// is kept), and not one with a lost count and no status: a failed check publishes nothing to it, so
// its count may not move with the frame's.
fn rx_groupable(si SigInfo, eth string) bool {
	return si.external && si.rx && !(eth != '' && si.bus == eth) && si.queue == 0 && si.dbc_msg != ''
		&& (si.has_status || si.lost_type == '') && si.val_field != ''
		&& si.fields.all(it.name == si.val_field || it.typ == 'RxStatus' || it.name == 'lost')
		&& si.fields.all(lane_type_issue(si.name, it, true) == '')
}

// rx_groups_of: the groups of a node — for each frame, the readers of two or more of its signals. A
// group is at most 64 bytes, what a cell and a channel carry; a frame with more is read in several.
fn rx_groups_of(sig_names []string, sig_of map[string]SigInfo, p PartMap, fbs []FbRW, eth string, target TargetCfg) []RxGroup {
	mut out := []RxGroup{}
	if target.on && !target.threadx {
		return out
	}
	mut frames := []string{} // 'bus msg', in the order their signals are declared
	mut list_of := map[string][]string{}
	for sname in sig_names {
		si := sig_of[sname] or { continue }
		if rx_groupable(si, eth) {
			key := '${si.bus} ${si.dbc_msg}'
			if key !in frames {
				frames << key
			}
			list_of[key] << sname
		}
	}
	mut readers := []string{}
	mut reads_of := map[string][]string{} // reader -> what its FBs read
	mut sat := []string{}
	mut by_hand := []string{} // read on a hand-written satellite: xdown_derive refuses each by name
	for fb in fbs {
		if p.external[fb.part] or { false } {
			if (p.image[fb.part] or { '' }) == '' {
				by_hand << fb.reads
			} else {
				sat << fb.reads
			}
			continue
		}
		r := if target.threadx { fb.thread } else { fb.part }
		if r !in readers {
			readers << r
		}
		reads_of[r] << fb.reads
	}
	for key in frames {
		all := list_of[key]
		for r in readers {
			out << rx_split(all.filter(it in reads_of[r]), sig_of, r, false)
		}
		// a frame of a bus the satellite drives is decoded there: nothing of it goes down
		if target.threadx && (sig_of[all[0]] or { SigInfo{} }).bus !in p.bus_part {
			out << rx_split(all.filter(it in sat && it !in by_hand), sig_of, 'satellite', true)
		}
	}
	return out
}

// rx_split: the groups of `list`, one frame's signals that one reader reads, none over 64 bytes.
fn rx_split(list []string, sig_of map[string]SigInfo, reader string, down bool) []RxGroup {
	mut parts := [][]string{}
	mut cur := []string{}
	for s in list {
		mut next := cur.clone()
		next << s
		if cur.len > 0 && sig_lanes(rx_group_sig('', next.map(sig_of[it]))) > xlane_max {
			parts << cur
			next = [s]
		}
		cur = next.clone()
	}
	if cur.len > 0 {
		parts << cur
	}
	mut out := []RxGroup{}
	for i, sigs in parts {
		if sigs.len < 2 {
			continue // a signal alone has a cell of its own
		}
		members := sigs.map(sig_of[it])
		mut name := 'Rx_${members[0].bus}_${members[0].dbc_msg}_to_${reader}'
		if down {
			name = 'Rx_${members[0].bus}_${members[0].dbc_msg}_down'
		}
		if i > 0 {
			name += '_part${i + 1}'
		}
		out << RxGroup{
			name:   name
			msg:    members[0].dbc_msg
			bus:    members[0].bus
			reader: reader
			down:   down
			sigs:   sigs
			si:     rx_group_sig(name, members)
		}
	}
	return out
}

// rx_reader: the reader FB `fb` is, as RxGroup names it.
fn rx_reader(m Model, fb string) string {
	thr := m.part.fb_thread[fb] or { '' }
	return if m.target.threadx { thr } else { m.part.thread_part[thr] or { '' } }
}

// rx_group_of: the group `reader` reads signal `sname` in, if it does not read it alone.
fn rx_group_of(m Model, sname string, reader string, down bool) ?RxGroup {
	for g in m.rx_groups {
		if g.down == down && (down || g.reader == reader) && sname in g.sigs {
			return g
		}
	}
	return none
}

// rx_group_read: the group FB `fb` takes signal `sname` from. In a satellite's image (`image`) that is
// one the owner handed down, or one of a bus its own comm thread receives.
fn rx_group_read(m Model, sname string, fb string, image string) ?RxGroup {
	if image != '' {
		if g := rx_group_of(m, sname, '', true) {
			return g
		}
		if m.view == '' {
			return none
		}
	}
	return rx_group_of(m, sname, rx_reader(m, fb), false)
}

// lane_sig: the signal, or the group of received signals, called `name`.
fn (m Model) lane_sig(name string) SigInfo {
	for g in m.rx_groups {
		if g.name == name {
			return g.si
		}
	}
	if name == sat_gate_name {
		return sat_gate_sig()
	}
	return m.sig_of[name] or { SigInfo{} }
}

// v_type: the generated struct a cell or a channel called `name` carries.
fn (m Model) v_type(name string) string {
	return if m.rx_groups.any(it.name == name) { name } else { 'sig.${name}' }
}

// rx_read_alone: an FB of this image reads received signal `sname` outside a group, so it has a cell
// of its own.
fn rx_read_alone(m Model, sname string) bool {
	if !m.rx_groups.any(!it.down && sname in it.sigs) {
		return (m.fb_reads_owner[sname] or { 0 }) > 0
	}
	return m.fbs.any(sname in it.reads && m.part_here(it.part)
		&& rx_group_of(m, sname, rx_reader(m, it.name), false) == none)
}

// host_cells_used: the PC's cells without those whose every reader takes the signal from a group.
fn host_cells_used(doc toml.Doc, cells []ecumodel.HostCell, groups []RxGroup) []ecumodel.HostCell {
	return cells.filter(fn [doc, groups] (c ecumodel.HostCell) bool {
		readers := if c.reader != '' { [c.reader] } else { ecumodel.host_cell_readers(doc, c.sig) }
		return readers.len == 0 || readers.any(fn [c, groups] (r string) bool {
			return !groups.any(c.sig in it.sigs && ecumodel.part_reader(it.reader) == r)
		})
	})
}

// rx_group_cell: the byte cell of an owner-side group: its number on a board, its constant on the PC.
fn rx_group_cell(m Model, g RxGroup) string {
	return if m.target.threadx { '${rx_iocb_idx(m)[g.name]}' } else { '${snake(g.name)}_ch' }
}

// rx_group_types: the groups' structs and, on the PC, the constants of their cells. cfg2v numbers the
// other cells from 0 without the DBC, which it does not read, so these count down from the pool's end.
fn rx_group_types(m Model) []string {
	mut g := []string{}
	if !m.target.on {
		for i, gr in m.rx_groups {
			g << 'const ${snake(gr.name)}_ch = ${ecumodel.host_pool_cells - 1 - i}'
		}
	}
	for gr in m.rx_groups {
		g << ''
		who := if gr.down { 'the satellite' } else { gr.reader }
		g << '// ${gr.name}: what ${who} reads of frame ${gr.msg}, as one value'
		g << 'struct ${gr.name} {'
		g << 'mut:'
		for f in gr.si.fields {
			g << '\t${f.name} ' + if f.typ == 'RxStatus' { 'sig.RxStatus' } else { f.typ }
		}
		g << '}'
	}
	return g
}

// rx_group_held: the group mixes signals with and without a status in a frame whose check can fail.
// A failed check moves the status and leaves the others at their last value, so that value is kept.
fn rx_group_held(m Model, g RxGroup) bool {
	plain := g.sigs.any(!(m.sig_of[it] or { SigInfo{} }).has_status)
	return plain && g.si.fields.any(it.typ == 'RxStatus')
		&& (m.frames.e2e_here(g.msg, g.bus) || m.frames.secoc_here(g.msg, g.bus))
}

// rx_group_lines: the groups of `msg` published, from the locals rx_publish_block decoded its signals
// into. `p`, `fixed` and `integ` are that function's.
fn rx_group_lines(m Model, msg string, bname string, p string, fixed string, integ bool, ind string) []string {
	mut out := []string{}
	for g in m.rx_groups {
		if g.msg != msg || g.bus != bname {
			continue
		}
		held := rx_group_held(m, g)
		status := g.si.fields.any(it.typ == 'RxStatus')
		mut v := 'f_${snake(g.name)}'
		mut i := ind
		if integ && !status {
			out << '${ind}if ${p} != .integrity {'
			i += '\t'
		}
		if held {
			v = 'st.rxf_${snake(g.name)}'
		} else {
			out << '${i}mut ${v} := ${g.name}{}'
		}
		mut kept := []string{}
		for s in g.sigs {
			si := m.sig_of[s] or { continue }
			line := '${v}.${rx_group_field(s)} = ${rx_local(s)}.${si.val_field}'
			if held && !si.has_status {
				kept << line
			} else {
				out << '${i}${line}'
			}
		}
		if !integ {
			out << kept.map('${i}${it}')
		} else if kept.len > 0 {
			out << '${i}if ${p} != .integrity {'
			out << kept.map('${i}\t${it}')
			out << '${i}}'
		}
		if status {
			out << '${i}${v}.${rx_group_status} = ' + if p != '' {
				'rx_status_of(${p})'
			} else {
				'.${fixed}'
			}
		}
		if m.frames.e2e_here(msg, bname) {
			for f in g.si.fields.filter(it.name == rx_group_lost) {
				out << '${i}${v}.${rx_group_lost} = ${f.typ}(st.rxm_${msg}.lost())'
			}
		}
		if g.down {
			out << '${i}xdown_pub_${snake(g.name)}(${v}) // to the satellite readers'
		} else {
			out << '${i}C.iocb_pub(${rx_group_cell(m, g)}, &${v}) // to ${g.reader}'
		}
		if integ && !status {
			out << '${ind}}'
		}
	}
	return out
}

// rx_group_read_lines: the signals of `g` among `reads`, an FB handler's, filled into its inputs from
// one read of the group — the port defaults until its frame first came.
fn rx_group_read_lines(m Model, g RxGroup, reads []string) []string {
	mut out := ['\t// ${g.sigs.filter(it in reads).join(', ')}: one read of frame ${g.msg}']
	v := 'f_${snake(g.name)}'
	mut arr := ''
	if g.down {
		lanes := m.xdown_lanes[g.name] or { 0 }
		arr = xreader_local(g.name, lanes, lanes + 2, mut out)
		out << '\tif C.xcore_down_read(u32(${m.xdown_off[g.name] or { 0 }}), u32(${lanes}), &${arr}[0]) != 0 {'
	} else {
		out << '\tmut ${v} := ${g.name}{}'
		out << '\tif C.iocb_get_ever(${rx_group_cell(m, g)}, &${v}) != 0 {'
	}
	get := fn [g, arr, v] (f string) string {
		return if g.down { field_value(g.si, f, arr, 2) } else { '${v}.${f}' }
	}
	for s in g.sigs {
		if s !in reads {
			continue
		}
		si := m.sig_of[s] or { continue }
		inp := 'inp.${snake(s)}'
		out << '\t\t${inp}.${snake(si.val_field)} = ${get(rx_group_field(s))}'
		if si.has_status {
			out << '\t\t${inp}.status = ${get(rx_group_status)}'
		}
		if si.lost_type != '' {
			lost := g.si.fields.filter(it.name == rx_group_lost)[0].typ
			out << '\t\t${inp}.lost = ' + if lost == si.lost_type {
				get(rx_group_lost)
			} else {
				'${si.lost_type}(${get(rx_group_lost)})'
			}
		}
	}
	out << '\t}'
	return out
}
