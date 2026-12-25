module ecumodel

import toml

// The signal cells of a HOST node. A signal between two of its threads crosses in the byte cells the
// boards use (boards/common/iocb.c, compiled into the host by osal/osal_cells.c), so an example run
// on the PC runs the board's code: a struct of one word is a plain aligned store any thread reads,
// and a wider one is a triple buffer, which has ONE reader, so each reader thread has a cell of its
// own. This is the ONE numbering of those cells: cfg2v names them and loom2v's glue addresses them.

// cell_word: the struct size a cell carries as one aligned word (boards/common/ioc.h IOC_WORD).
pub const cell_word = 4

// host_pool_cells / host_pool_bytes: the host's pool, which is one size for every node
// (osal/osal_cells.c IOCB_N, IOCB_MEM_BYTES). loom2v refuses a node that needs more.
pub const host_pool_cells = 4096
pub const host_pool_bytes = 245760

// part_reader / bus_reader / io_reader: a reading thread's name. The kind is in it, since a partition
// and a bus may share a name and are two threads.
pub fn part_reader(part string) string {
	return 'partition:' + part
}

pub fn bus_reader(bus string) string {
	return 'bus:' + bus
}

pub const io_reader = 'io'

// HostCell is one cell of a signal that crosses threads on a host node.
pub struct HostCell {
pub:
	sig    string
	reader string // the one thread that reads it (host_readers), '' for a cell any thread may read
	name   string // its generated constant, the reader's kind in it (`speed_to_bus_can0_ch`)
}

// host_cells: every signal's cells, in declaration order: none for a [target] node, whose cells the
// board glue numbers, or for a signal that stays on one thread.
pub fn host_cells(doc toml.Doc) []HostCell {
	if _ := doc.value_opt('target') {
		return []HostCell{}
	}
	ends, _ := signal_endpoints(doc)
	mut out := []HostCell{}
	for sg in toml_arr(doc, 'signal') {
		sm := sg.as_map()
		name := str_of(sm, 'name')
		e := ends[name] or { SigEnds{} }
		if e.from == e.to {
			continue
		}
		if queue_depth(sm) > 0 {
			continue // an event signal crosses in its queue (loom2v gen_queue.v)
		}
		mut types := []string{}
		if f := sm['fields'] {
			for _, t in f.as_map() {
				types << t.string()
			}
		}
		readers := host_readers(doc, name, e)
		if readers.len < 2 || signal_struct_size(types) <= cell_word {
			out << HostCell{name, '', '${snake_name(name)}_ch'}
			continue
		}
		for r in readers {
			out << HostCell{name, r, '${snake_name(name)}_to_${snake_name(r.replace(':', '_'))}_ch'}
		}
	}
	return out
}

// host_cell_readers: the threads that read signal `name` on a host node.
pub fn host_cell_readers(doc toml.Doc, name string) []string {
	ends, _ := signal_endpoints(doc)
	return host_readers(doc, name, ends[name] or { SigEnds{} })
}

// host_readers: the threads of a host node that read signal `name` out of a cell: a partition, whose
// FBs share one thread, the bridge of the bus the signal goes to, the bridge that serves [isotp],
// where a [[did]] reads the signal, and the io thread.
fn host_readers(doc toml.Doc, name string, e SigEnds) []string {
	buses := if bv := doc.value_opt('bus') { bv.as_map() } else { map[string]toml.Any{} }
	mut out := []string{}
	for fb in fb_places(doc) {
		if name in fb.reads && part_reader(fb.part) !in out {
			out << part_reader(fb.part)
		}
	}
	if e.to in buses {
		out << bus_reader(e.to)
	} else if e.to == 'io' {
		out << io_reader
	}
	diag_bus := if iv := doc.value_opt('isotp') { str_of(iv.as_map(), 'bus') } else { '' }
	if diag_bus != '' && bus_reader(diag_bus) !in out
		&& toml_arr(doc, 'did').any(str_of(it.as_map(), 'signal') == name) {
		out << bus_reader(diag_bus)
	}
	return out
}

// transport_errors: a signal that states the removed `transport` key. It chose the PC's own signal
// buffer; the PC runs the boards' cells now, and their form follows from the signal.
pub fn transport_errors(doc toml.Doc) []string {
	mut names := []string{}
	for sg in toml_arr(doc, 'signal') {
		sm := sg.as_map()
		if 'transport' in sm {
			names << '"${str_of(sm, 'name')}"'
		}
	}
	if names.len == 0 {
		return []
	}
	return [
		'[[signal]] `transport` is gone: a signal crosses threads in the same cells on the PC and on a board, chosen from its size and its readers — drop it from ${names.join(', ')} (docs/multicore-perf.md)',
	]
}
