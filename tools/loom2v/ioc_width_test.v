module main

import os
import comm.fault

// which IOC cells carry two words (gen_ioc.v): every other one is a plain word

fn test_the_two_word_cells_are_the_ones_with_two_values() {
	mut m := Model{}
	m.sig_of['Speed'] = SigInfo{ name: 'Speed', val_type: 'u32', fields: [SigField{'kph', 'u32'}] }
	m.sig_of['Total'] = SigInfo{ name: 'Total', local: true, val_type: 'u64', fields: [SigField{'m', 'u64'}] }
	m.sig_of['Small'] = SigInfo{ name: 'Small', local: true, val_type: 'u16', fields: [SigField{'n', 'u16'}] }
	m.sig_of['Kept'] = SigInfo{
		name:   'Kept'
		local:  true
		fields: [
			SigField{'a', 'u16'},
			SigField{'b', 'bool'},
		]
	}
	m.sig_of['Mark'] = SigInfo{ name: 'Mark', local: true, fields: [SigField{'a', 'u32'}] }
	m.comm_reads['Total'] = true
	m.comm_reads['Small'] = true
	m.nvm_names = ['Kept', 'Mark']
	m.nm.requesters = 'Req'
	cells := {
		'Speed': 0
		'Total': 1
		'Small': 2
		'Kept':  3
		'Mark':  4
		'Req':   31
	}
	assert ioc_two_word_cells(m, cells) == {
		'Total': true
		'Kept':  true
		'Req':   true
	}
	// a signal of two words with no cell on this image marks none
	assert ioc_two_word_cells(m, {
		'Speed': 0
	}).len == 0
	// the pool holds the one-word cells first, each kind in the order it was allocated
	place, one_n := ioc_order(m, {
		'Speed': 0
		'Total': 1
		'Small': 2
		'Kept':  3
		'Mark':  4
		'Req':   5
	})
	assert one_n == 3 && place == [0, 3, 1, 4, 2, 5]
}

// what the generator sizes the byte pool by is what iocb_cfg takes from it; tools/xioc/ioc_test.v
// runs a pool of exactly these sizes
fn test_the_storage_of_a_byte_cell() {
	c := os.read_file(os.join_path(@VMODROOT, 'boards', 'common', 'iocb.c')) or { panic(err) }
	assert c.contains('#define IOCB_MEM(size) ((size) <= IOC_WORD ? 4u : 4u + 3u * IOC_STRIDE(size))\n')
	assert iocb_mem_bytes(1) == 4 && iocb_mem_bytes(4) == 4 && iocb_mem_bytes(5) == 28
	assert iocb_mem_bytes(64) == 196 && iocb_mem_bytes(1400) == 4204
}

fn test_the_generated_header_sizes_the_pools_to_the_node() {
	mut m := Model{}
	m.sig_of['Duty'] = SigInfo{ name: 'Duty', fields: [SigField{'pct', 'u16'}] }
	m.sig_of['Pose'] = SigInfo{
		name:   'Pose'
		fields: [SigField{'x', 'i32'}, SigField{'y', 'i32'}, SigField{'ok', 'bool'}]
	}
	h := ioc_cells_h(m, ['fn C.iocb_cfg(int, u16)', '\tC.iocb_cfg(0, u16(sizeof(sig.Duty))) // Duty',
		'\tC.iocb_cfg(1, u16(sizeof(sig.Pose)))', '\tC.iocb_cfg(2, u16(sizeof(fault.Control)))'], 1000,
		1003).join('\n')
	assert h.contains('#define IOC_ONE_N 1000 ') && h.contains('#define IOC_TWO_N 3 '), h
	assert h.contains('#define IOCB_N 3 ')
	assert h.contains('#define IOCB_MEM_BYTES ${4 + 40 + iocb_mem_bytes(int(sizeof(fault.Control)))} '), h
}

fn test_nm_demand_is_two_words_only_with_keep() {
	mut m := Model{}
	m.nm.demand = 'Want'
	one := SigInfo{ name: 'Want', local: true, val_type: 'bool', fields: [SigField{'on', 'bool'}] }
	m.sig_of['Want'] = one
	cells := {
		'Want': 2
	}
	assert ioc_two_word_cells(m, cells).len == 0
	m.sig_of['Want'] = SigInfo{ ...one, fields: [SigField{'on', 'bool'}, SigField{'keep', 'bool'}] }
	assert ioc_two_word_cells(m, cells) == {
		'Want': true
	}
}

fn test_a_publish_a_one_word_cell_would_cut_is_refused() {
	assert ioc_pub_args('fn C.ioc_pub(int, u32, u32)') == []string{}
	assert ioc_pub_args('\tx := 1') == []string{}
	nested := '\t\t0 { C.ioc_pub(12, f(a, b[1]), if g(c, d) { u32(1) } else { u32(0) }) } // X, y'
	assert ioc_pub_args(nested) == ['12', 'f(a, b[1])', 'if g(c, d) { u32(1) } else { u32(0) }']
	glue := ['fn C.ioc_pub(int, u32, u32)', '\tC.ioc_pub(3, a, u32(0)) // one', nested]
	assert ioc_width_refusal(glue, 12) == none
	assert ioc_width_refusal(glue, 13) or { '' }.contains('IOC cell 12 is one word')
}
