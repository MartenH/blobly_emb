module main

// The width of each target IOC cell (boards/common/comm_glue.c's pool). A cell of one word is a
// plain aligned store and load (boards/common/ioc.h IOC_WORD); one of two needs the triple buffer,
// so that its words are never of two publishes. ioc_pool_init takes the second kind as a bit mask.

// ioc_two_word_cells: the cells that carry two words, bit i for cell i.
fn ioc_two_word_cells(m Model, ioc_idx map[string]int) u32 {
	mut two := []string{}
	// a persisted signal's fields, a parameter's
	for n in m.nvm_names {
		if (m.sig_of[n] or { SigInfo{} }).fields.len > 1 {
			two << n
		}
	}
	for p in m.params {
		if p.fields.len > 1 {
			two << p.name
		}
	}
	// a 64-bit value the comm thread reads (a live DID's), low word and high
	for n, _ in m.comm_reads {
		if (did_value_width((m.sig_of[n] or { SigInfo{} }).val_type) or { 0 }) > 4 {
			two << n
		}
	}
	// [nm] demand with a `keep` field
	if nm_keep_field(m.sig_of[m.nm.demand] or { SigInfo{} }) != '' {
		two << m.nm.demand
	}
	// requesters, wakes, engaged
	for pb in comm_pubs(m) {
		if pb.fields > 1 {
			two << pb.name
		}
	}
	for i, _ in display_nm_buses(m) {
		two << display_nm_key(i, 'req')
		two << display_nm_key(i, 'state')
	}
	mut mask := u32(0)
	for n in two {
		if i := ioc_idx[n] {
			mask |= u32(1) << u32(i)
		}
	}
	return mask
}

// ioc_pub_args: the arguments of the C.ioc_pub call in a generated line, none for a line without
// one (its declaration included).
fn ioc_pub_args(line string) []string {
	call := 'C.ioc_pub('
	at := line.index(call) or { return []string{} }
	if line.trim_space().starts_with('fn ') {
		return []string{}
	}
	mut args := []string{}
	mut depth := 0
	mut from := at + call.len
	for i := from; i < line.len; i++ {
		match line[i] {
			`(`, `[`, `{` {
				depth++
			}
			`)`, `]`, `}` {
				if depth == 0 {
					args << line[from..i].trim_space()
					return args
				}
				depth--
			}
			`,` {
				if depth == 0 {
					args << line[from..i].trim_space()
					from = i + 1
				}
			}
			else {}
		}
	}
	return args
}

// ioc_width_refusal: the first generated publish that hands a one-word cell a second word, which
// the cell would drop — ioc_two_word_cells missing a kind of cell, never a configuration's fault.
fn ioc_width_refusal(glue []string, two_words u32) ?string {
	for l in glue {
		a := ioc_pub_args(l)
		if a.len == 3 && a[2] != 'u32(0)' && two_words >> u32(a[0].int()) & 1 == 0 {
			return 'loom2v: IOC cell ${a[0]} is one word, but the generated code publishes two into it: ${l.trim_space()}'
		}
	}
	return none
}
