module main

import toml

// Retained signals ([[signal]] retain = true): a node-internal signal kept across a reset and lost
// at power-on, in the board's keep cell (boards/common/keep.c, the board's bootmap.h KEEP_ADDR):
// restored into its writer's cell before the first dispatch, saved after each activation of its
// writer. On a host target nothing is kept: a process start is a power-on.

// keep_cell_words: the board's keep cell, bootmap.h KEEP_WORDS (pinned equal by keep_test.v)
const keep_cell_words = 16

// keep_glue_syms: the keep cell's board side, boards/common/keep.c
const keep_glue_syms = ['keep_load', 'keep_save']

// derive_keep checks each retained signal and gives it a slot: [magic, id, its words, check] at a
// word offset, in declaration order. The id names the signal and its fields, so a slot an image
// with another layout left is not read.
fn derive_keep(mut m Model, doc toml.Doc) {
	wthr := cell_writer_thr(m, doc)
	if m.target.on && !m.target.threadx && m.sig_names.any((m.sig_of[it] or { SigInfo{} }).retain) {
		panic('loom2v: a retained signal needs [target] kind = "threadx" — the keep cell is restored ' +
			'and saved by the ThreadX glue')
	}
	mut off := 0
	for sname in m.sig_names {
		si := m.sig_of[sname] or { continue }
		if !si.retain {
			continue
		}
		if si.persist != '' {
			panic('loom2v: signal "${sname}" is both persist and retain — persist keeps it across a ' +
				'power-on too; give one')
		}
		if !si.local {
			panic('loom2v: retained signal "${sname}" is not node-internal (from "${si.from}" to ' +
				'"${si.to}") — retain keeps what an FB of this node writes and reads')
		}
		if sname !in wthr {
			panic('loom2v: retained signal "${sname}" is written by no FB — it is saved after its ' +
				'writer FB\'s activation')
		}
		wp := ep_part(m.part, si.from)
		if (m.part.external[wp] or { false }) || (m.part.image[wp] or { '' }) != '' {
			panic('loom2v: retained signal "${sname}" is local to satellite partition "${wp}" — ' +
				'the keep cell is the owner image\'s')
		}
		for f in si.fields {
			if f.typ != 'u32' {
				panic('loom2v: retained signal "${sname}" field "${f.name}" is ${f.typ} — the keep ' +
					'cell holds u32 words')
			}
		}
		m.keep_names << sname
		m.keep_off[sname] = off
		m.keep_id[sname] = keep_id(si)
		off += si.fields.len + 3
	}
	if off > keep_cell_words {
		panic('loom2v: the retained signals ${m.keep_names} take ${off} words of the keep cell, ' +
			'which holds ${keep_cell_words} — each takes its fields and 3')
	}
}

// keep_id: FNV-1a over the signal's name and fields
fn keep_id(si SigInfo) u32 {
	mut ident := si.name
	for f in si.fields {
		ident += ',${f.name}:${f.typ}'
	}
	mut h := u32(0x811C_9DC5)
	for b in ident.bytes() {
		h ^= u32(b)
		h *= 16777619
	}
	return h
}

fn keep_on(m Model) bool {
	return m.target.threadx && m.keep_names.len > 0
}

fn keep_c_decls(m Model) []string {
	if !keep_on(m) {
		return []string{}
	}
	return ['fn C.keep_load(u32, u32, &u32, u32) // the keep cell (boards/common/keep.c)',
		'fn C.keep_save(u32, u32, &u32, u32)']
}

// keep_call: a keep cell call on the signal's cell in the thread state `st`
fn keep_call(m Model, fname string, sname string) string {
	si := m.sig_of[sname] or { SigInfo{} }
	return 'C.${fname}(${m.keep_off[sname] or { 0 }}, 0x${(m.keep_id[sname] or { 0 }).hex()}, unsafe { &u32(&st.cell_${snake(sname)}) }, ${si.fields.len})'
}

// keep_restore_lines: each retained signal of thread `thr` from the keep cell, before the first
// dispatch; a slot that does not hold leaves the cell at its default
fn keep_restore_lines(m Model, wthr map[string]string, thr string, multi bool) []string {
	if !keep_on(m) {
		return []string{}
	}
	mut g := []string{}
	for sname in m.keep_names {
		if multi && (wthr[sname] or { '' }) != thr {
			continue
		}
		g << '\t${keep_call(m, 'keep_load', sname)} // kept across a reset ([[signal]] retain)'
	}
	return g
}

// keep_save_line: the retained signal's new value into the keep cell, after its writer's activation
fn keep_save_line(m Model, sname string) string {
	return '\t${keep_call(m, 'keep_save', sname)} // kept across a reset ([[signal]] retain)'
}
