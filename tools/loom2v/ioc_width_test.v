module main

// which IOC cells carry two words (gen_ioc.v): every other one is a plain word

fn test_the_two_word_cells_are_the_ones_with_two_values() {
	mut m := Model{}
	m.sig_of['Speed'] = SigInfo{ name: 'Speed', val_type: 'u32', fields: [SigField{'kph', 'u32'}] }
	m.sig_of['Total'] = SigInfo{ name: 'Total', local: true, val_type: 'u64', fields: [SigField{'m', 'u64'}] }
	m.sig_of['Small'] = SigInfo{ name: 'Small', local: true, val_type: 'u16', fields: [SigField{'n', 'u16'}] }
	m.sig_of['Kept'] = SigInfo{ name: 'Kept', local: true, fields: [
		SigField{'a', 'u16'},
		SigField{'b', 'bool'},
	] }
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
	assert ioc_two_word_cells(m, cells) == u32(1) << 1 | u32(1) << 3 | u32(1) << 31
	// a signal of two words with no cell on this image marks none
	assert ioc_two_word_cells(m, {
		'Speed': 0
	}) == 0
}

fn test_nm_demand_is_two_words_only_with_keep() {
	mut m := Model{}
	m.nm.demand = 'Want'
	one := SigInfo{ name: 'Want', local: true, val_type: 'bool', fields: [SigField{'on', 'bool'}] }
	m.sig_of['Want'] = one
	cells := {
		'Want': 2
	}
	assert ioc_two_word_cells(m, cells) == 0
	m.sig_of['Want'] = SigInfo{ ...one, fields: [SigField{'on', 'bool'}, SigField{'keep', 'bool'}] }
	assert ioc_two_word_cells(m, cells) == 4
}

fn test_a_publish_a_one_word_cell_would_cut_is_refused() {
	assert ioc_pub_args('fn C.ioc_pub(int, u32, u32)') == []string{}
	assert ioc_pub_args('\tx := 1') == []string{}
	nested := '\t\t0 { C.ioc_pub(12, f(a, b[1]), if g(c, d) { u32(1) } else { u32(0) }) } // X, y'
	assert ioc_pub_args(nested) == ['12', 'f(a, b[1])', 'if g(c, d) { u32(1) } else { u32(0) }']
	glue := ['fn C.ioc_pub(int, u32, u32)', '\tC.ioc_pub(3, a, u32(0)) // one', nested]
	assert ioc_width_refusal(glue, u32(1) << 12) == none
	assert ioc_width_refusal(glue, u32(1) << 3) or { '' }.contains('IOC cell 12 is one word')
}
