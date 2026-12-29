module main

import comm.fault
import comm.uds
import tools.ecumodel

// The signal cells of a HOST node, addressed: the board's byte cells (boards/common/iocb.c, compiled
// into the host by osal/osal_cells.c), numbered by ecumodel.host_cells and named by cfg2v. The glue
// makes the calls a board's glue makes (C.iocb_cfg / iocb_pub / iocb_get / iocb_get_ever), so a value
// crosses the PC's threads through the code that carries it between a board's.

// host_cell: the cell `reader` reads signal `sname` from. A reader ecumodel does not list would take
// another thread's buffer from it, so it stops the generator.
fn host_cell(m Model, sname string, reader string) string {
	for c in m.host_cells {
		if c.sig == sname && c.reader in ['', reader] {
			return c.name
		}
	}
	panic('loom2v: ${reader} reads signal "${sname}", which has no cell for it (tools/ecumodel cells.v)')
}

// host_pub_lines: value `v` published to each of `sname`'s cells.
fn host_pub_lines(m Model, sname string, v string, ind string) []string {
	return host_pub_cells(m, sname).map('${ind}C.iocb_pub(${it}, &${v})')
}

// host_pub_cells: the cells a publish of `sname` writes.
fn host_pub_cells(m Model, sname string) []string {
	cells := m.host_cells.filter(it.sig == sname)
	if cells.len == 0 && !m.rx_groups.any(sname in it.sigs) {
		panic('loom2v: signal "${sname}" is published on the host and has no cell (tools/ecumodel cells.v)')
	}
	return cells.map(it.name)
}

// host_cell_cfg: run()'s first lines, which give every cell its storage before a thread starts — the
// signals', the route crossings', the faults' and the routines'.
fn host_cell_cfg(m Model) []string {
	if m.target.on {
		return []string{}
	}
	mut typ_of := map[string]string{} // cell -> the struct it carries
	mut size_of := map[string]int{}
	for c in m.host_cells {
		si := m.sig_of[c.sig] or { SigInfo{} }
		typ_of[c.name] = 'sig.${c.sig}'
		size_of[c.name] = ecumodel.signal_struct_size(si.fields.map(it.typ))
	}
	for g in m.rx_groups {
		typ_of[rx_group_cell(m, g)] = g.name
		size_of[rx_group_cell(m, g)] = ecumodel.signal_struct_size(g.si.fields.map(it.typ))
	}
	for r in m.routes {
		if r.signal != '' && r.crossing(m.bus_core) {
			typ_of[r.xr_ch()] = 'Crossing'
			size_of[r.xr_ch()] = 16
		}
	}
	for fb in fault_fbs(m) {
		typ_of['fault_rep_${snake(fb)}_ch'] = 'fault.Reports'
		size_of['fault_rep_${snake(fb)}_ch'] = int(sizeof(fault.Reports))
		typ_of['fault_ctl_${snake(fb)}_ch'] = 'fault.Control'
		size_of['fault_ctl_${snake(fb)}_ch'] = int(sizeof(fault.Control))
	}
	for r in m.routines {
		typ_of['routine_req_${snake(r.name)}_ch'] = 'uds.RoutineRequest'
		size_of['routine_req_${snake(r.name)}_ch'] = int(sizeof(uds.RoutineRequest))
		typ_of['routine_res_${snake(r.name)}_ch'] = 'uds.RoutineResult'
		size_of['routine_res_${snake(r.name)}_ch'] = int(sizeof(uds.RoutineResult))
	}
	mut mem := 0
	for _, size in size_of {
		mem += iocb_mem_bytes(size)
	}
	cells := host_cell_numbers(m, typ_of.len)
	if cells > ecumodel.host_pool_cells || mem > ecumodel.host_pool_bytes {
		panic('loom2v: ${cells} signal cells of ${mem} bytes exceed the host pool ' +
			'(${ecumodel.host_pool_cells} cells, ${ecumodel.host_pool_bytes} bytes: osal/osal_cells.c) — split the config')
	}
	mut g := []string{}
	for name, typ in typ_of {
		g << '\tC.iocb_cfg(${name}, u16(sizeof(${typ})))'
	}
	return g
}

// crossing_decl: what a signal route between two cores carries: the value, and a count of the
// publications, by which the reader tells a new one from the last one read again.
fn crossing_decl(m Model) []string {
	if m.target.on || !m.routes.any(it.signal != '' && it.crossing(m.bus_core)) {
		return []string{}
	}
	return [
		'',
		'// Crossing — a routed signal value on its way to another core\'s bridge, and how many were sent',
		'struct Crossing {',
		'mut:',
		'\tv f64',
		'\tn u32',
		'}',
	]
}

// host_cell_numbers: the cell numbers taken where `used` cells are set up. cfg2v numbers every
// signal's cell from 0, those read only with their frame too, and the frames' cells come down from the
// pool's end (rx_group_types), so the numbers nobody uses count: past the pool the two would meet.
fn host_cell_numbers(m Model, used int) int {
	return used + m.host_numbered - m.host_cells.len
}
