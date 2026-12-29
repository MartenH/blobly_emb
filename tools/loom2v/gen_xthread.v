module main

import toml
import tools.ecumodel

// A node-internal signal between FBs on two threads of one core, on a ThreadX image (the owner's or a
// satellite's): the writer's glue publishes the whole struct into a byte-IOC cell
// (boards/common/iocb.c) and the reader's glue takes it from there. The writer's own cell in its
// thread state serves the readers on the writer's thread, as before.
//
// A struct of one word is a plain aligned load, so one cell serves every reader thread. A wider one
// is a triple buffer, which has ONE reader, so each reader thread has a cell of its own.

// ThreadCell is one byte-IOC cell of a signal that crosses threads.
struct ThreadCell {
	sig    string
	writer string // the thread its one writer FB is on
	reader string // the one thread that reads it, '' for a one-word cell any thread reads
	idx    int    // its place in the image's byte-IOC pool
}

// thread_cell_first: where these cells start in the byte-IOC pool of `part`'s image — after the
// received signals', the faults' and the routines' on the owner; a satellite has no others.
fn thread_cell_first(m Model, part string) int {
	if m.part.external[part] or { false } {
		// after what its comm thread hands on (gen_satcomm.v)
		return if m.view == part { rx_iocb_idx(m).len } else { 0 }
	}
	routines := if routine_target_on(m) { m.routines.len } else { 0 }
	return rx_iocb_idx(m).len + 2 * fault_local_fbs(m).len + 2 * routines
}

// thread_cells: the cells of `part`'s signals read on another of its threads than their writer's, in
// signal order. The one numbering its FB glue and its boot share. A signal two threads write is
// refused: a cell has one writer.
fn thread_cells(m Model, part string) []ThreadCell {
	if !m.target.threadx || (m.part.threads_of[part] or { [] }).len < 2 {
		return []ThreadCell{}
	}
	mut out := []ThreadCell{}
	mut at := thread_cell_first(m, part)
	for sname in m.sig_names {
		si := m.sig_of[sname] or { continue }
		if !si.local || si.queue > 0 || ep_part(m.part, si.from) != part {
			continue // a queue crosses threads itself (gen_queue.v)
		}
		if _ := comm_pub_of(m, sname) {
			continue // written by the comm or display thread, with a cell of its own (gen_commpub.v)
		}
		here := m.fbs.filter(it.part == part)
		mut writers := []string{}
		for fb in here.filter(sname in it.writes) {
			if fb.thread !in writers {
				writers << fb.thread
			}
		}
		mut readers := []string{}
		for fb in here.filter(sname in it.reads) {
			if fb.thread !in readers && writers != [fb.thread] {
				readers << fb.thread
			}
		}
		if writers.len > 1 {
			writers.sort()
			panic('loom2v: signal "${sname}" is written on threads ${writers.join(', ')} of partition ' +
				'"${part}" — a signal has one writer thread: write it on one, or give each writer a ' +
				'signal of its own')
		}
		if readers.len == 0 {
			continue
		}
		if writers.len == 0 {
			panic('loom2v: signal "${sname}" is read in partition "${part}" but no FB there writes it')
		}
		if ecumodel.signal_struct_size(si.fields.map(it.typ)) <= 4 {
			readers = ['']
		}
		for r in readers {
			out << ThreadCell{sname, writers[0], r, at}
			at++
		}
	}
	return out
}

// thread_cell_read: the cell `thr` reads `sname` from, none where it is written on that thread.
fn thread_cell_read(cells []ThreadCell, sname string, thr string) ?ThreadCell {
	for c in cells {
		if c.sig == sname && c.writer != thr && c.reader in ['', thr] {
			return c
		}
	}
	return none
}

// thread_own_cell: whether a signal keeps its cell in its writer's thread state: an FB on that thread
// reads it, a reset restores it there (persist, retain), or it crosses no thread.
fn thread_own_cell(m Model, cells []ThreadCell, sname string) bool {
	c := cells.filter(it.sig == sname)
	if c.len == 0 {
		return true
	}
	si := m.sig_of[sname] or { return true }
	return si.persist != '' || si.retain || m.fbs.any(it.thread == c[0].writer && sname in it.reads)
}

// thread_cell_boot: each cell's storage, before any thread runs — and a persisted or retained
// signal's restored value in it, so a reader that runs before the writer's thread reads it too. The
// restore is the writer's own (its thread repeats it at its entry), into its state in bss.
fn thread_cell_boot(m Model, doc toml.Doc, part string) []string {
	cells := thread_cells(m, part)
	mut g := []string{}
	mut restored := map[string][]ThreadCell{}
	for c in cells {
		to := if c.reader == '' { 'any thread' } else { c.reader }
		g << '\tC.iocb_cfg(${c.idx}, u16(sizeof(sig.${c.sig}))) // ${c.sig}: ${c.writer} -> ${to}'
		si := m.sig_of[c.sig] or { continue }
		if si.persist != '' || si.retain {
			restored[c.writer] << c
		}
	}
	for thr, list in restored {
		g << '\t{ // restored on ${thr}, for the threads that read it'
		g << '\t\tmut st := &g_st_${thr}'
		mut lines := []string{}
		if m.part.external[part] or { false } {
			lines << nvm_sat_restore_lines(m, doc, thr)
		} else {
			lines << nvm_restore_lines(m, cell_writer_thr(m, doc), thr, true)
			lines << keep_restore_lines(m, cell_writer_thr(m, doc), thr, true)
		}
		g << lines.map('\t${it}')
		for c in list {
			g << '\t\tC.iocb_pub(${c.idx}, &st.cell_${snake(c.sig)})'
		}
		g << '\t}'
	}
	return g
}

// iocb_decls: the byte cells' calls, for an image that uses them and for a host node. i32 is C's int
// on both: V's own is 64 bits on the host.
fn iocb_decls() []string {
	return ['fn C.iocb_cfg(i32, u16)', 'fn C.iocb_pub(i32, voidptr)', 'fn C.iocb_get(i32, voidptr)',
		'fn C.iocb_get_ever(i32, voidptr) i32']
}
