module main

import toml

// [display]: a local screen on a ThreadX node — one more ThreadX thread that owns the LCD, the touch
// panel and LVGL (boards/<board>/display.c, display.h), created at a priority below every other
// thread of the image, so a heavy redraw is preempted by the comm, FB and network threads alike.
// The node provides the screen (ui_create / ui_update) in the C file `ui` names, relative to the
// node's directory. Which board can drive a display is the board's to say: gen/loom_build.mk
// includes boards/$(BOARD)/display.mk, and a board without one stops the build there by name —
// this generator does not know the part (nothing in ecu.toml names it).
//
// `reads` names the signals the screen shows. An IOC cell has one reader, so each gets a cell of
// its own beside whatever else carries the signal: the FB that writes it publishes there too, and
// the screen reads it with ioc_get(DISPLAY_SIG_<NAME>, ...), the cell's index from gen/display_gen.h.
//
// `nm = true` gives the screen each NM instance of the node ([nm], then each [[nm_bus]]) through two
// cells of its own the comm thread publishes every tick, after the instance's NM work: the nodes
// requesting the network (nm_can requesters: ids 0..31 in the first word, 32..63 in the second),
// and its state (comm/nm State) with, in the first word's bits 8..31, the frames the instance's
// channel has received since the pass the network fell asleep (0 while it is awake), and the last
// received frame's id in the second (bit 31 a 29-bit id, can.Channel rx_seen). Counted here, on the
// comm thread, so a frame the screen's slower reads fall between still counts: anything received
// while asleep is somebody still talking on a network that went to sleep.
//
// `writes` names the signals the screen writes, a u32 each, for the FBs of one thread that read
// them: a cell per signal that the screen publishes with ioc_pub(DISPLAY_OUT_<NAME>, value, 0), the
// FBs read as the comm thread's [uds] engaged (gen_commpub.v). A touch on a button is one.
const display_keys = ['ui', 'reads', 'writes', 'nm']

struct DisplayCfg {
	on     bool
	ui     string   // the node's screen, a C file relative to its directory
	reads  []string // the signals the screen reads, each through a cell of its own
	writes []string // the signals the screen writes for FBs, each through a cell of its own
	nm     bool     // each NM instance's requesters, state and frames heard asleep, through cells of its own
}

fn parse_display(doc toml.Doc) DisplayCfg {
	d := doc.value_opt('display') or { return DisplayCfg{} }
	dm := d.as_map()
	for k, _ in dm {
		if k !in display_keys {
			panic('loom2v: [display] unknown key "${k}" (allowed: ${display_keys})')
		}
	}
	ui := (dm['ui'] or { panic('loom2v: [display] needs `ui`: the C file with the screen (ui_create, ui_update)') }).string()
	if ui == '' || !ui.ends_with('.c') || ui.contains(' ') {
		panic('loom2v: [display] ui = "${ui}": a C file name relative to the node, without spaces')
	}
	reads := if r := dm['reads'] { r.array().map(it.string()) } else { []string{} }
	writes := if w := dm['writes'] { w.array().map(it.string()) } else { []string{} }
	nm := (dm['nm'] or { toml.Any(false) }).bool()
	return DisplayCfg{
		on:     true
		ui:     ui
		reads:  reads
		writes: writes
		nm:     nm
	}
}

// display_cell_key: the key of a display signal's cell among the image's IOC cells
fn display_cell_key(sig string) string {
	return 'display:${sig}'
}

// display_nm_key: the key of NM instance `i`'s cell `what` ('req' or 'state') among the image's IOC
// cells — instance 0 is [nm]'s, n the n-th [[nm_bus]]'s
fn display_nm_key(i int, what string) string {
	return 'display:nm:${i}:${what}'
}

// display_nm_buses: the bus of each NM instance the screen shows, [nm]'s first
fn display_nm_buses(m Model) []string {
	if !m.display.nm {
		return []string{}
	}
	mut b := [m.telem.bus]
	for nb in m.nm.buses {
		b << nb.bus
	}
	return b
}

// display_nm_decls: before the comm thread's loop, per NM instance, the receive count at the pass
// its network last fell asleep and whether it was asleep at the last pass
fn display_nm_decls(m Model) []string {
	mut g := []string{}
	for i, _ in display_nm_buses(m) {
		g << '\tmut dn${i}_base := u32(0) // [display] nm: frames received when the network last fell asleep'
		g << '\tmut dn${i}_slept := false'
	}
	return g
}

// display_nm_pub: NM instance `i` (`v`, on channel `ch`) into the screen's two cells, `req` the
// variable already holding its requesters, '' when none does
fn display_nm_pub(m Model, i int, v string, ch string, req string, cells map[string]int) []string {
	if !m.display.nm {
		return []string{}
	}
	mut g := []string{}
	r := if req != '' { req } else { 'dn${i}_req' }
	if req == '' {
		g << '\t\t${r} := ${v}.requesters(t1)'
	}
	n := 'dn${i}_n'
	id := 'dn${i}_id'
	asleep := 'dn${i}_asleep'
	g << '\t\tC.ioc_pub(${cells[display_nm_key(i, 'req')]}, u32(${r}), u32(${r} >> 32)) // [display] nm: requesters'
	g << '\t\t${n}, ${id} := ${ch}.rx_seen()'
	g << '\t\t${asleep} := ${v}.state() == .bus_sleep'
	g << '\t\tif ${asleep} && !dn${i}_slept {'
	g << '\t\t\tdn${i}_base = ${n}'
	g << '\t\t}'
	g << '\t\tdn${i}_slept = ${asleep}'
	g << '\t\tC.ioc_pub(${cells[display_nm_key(i, 'state')]}, u32(${v}.state()) | (if ${asleep} { (${n} - dn${i}_base) << 8 } else { u32(0) }), ${id}) // [display] nm: state, frames heard asleep, the last id'
	return g
}

// display_reads_check: a signal the screen reads is one value an FB thread of this image writes —
// its cell's one producer.
fn display_reads_check(d DisplayCfg, sig_of map[string]SigInfo, fbs []FbRW, p PartMap) {
	for i, s in d.reads {
		si := sig_of[s] or { panic('loom2v: [display] reads "${s}": no such signal') }
		if s in d.reads[..i] {
			panic('loom2v: [display] reads "${s}" twice')
		}
		if si.fields.len != 1 || si.fields[0].typ !in ['bool', 'u8', 'u16', 'u32'] {
			panic('loom2v: [display] reads "${s}": the screen reads a signal of one field, a bool, u8, u16 or u32')
		}
		if !one_owner_thread_writes(fbs, p, s) {
			panic('loom2v: [display] reads "${s}": the screen reads a signal that FBs on one thread of this image write')
		}
	}
}

// display_pub_line: the write of signal `wn` published to the screen's cell too
fn display_pub_line(si SigInfo, wn string, idx int) string {
	v := 'outp.${snake(wn)}.${snake(si.fields[0].name)}'
	expr := if si.fields[0].typ == 'bool' { 'if ${v} { u32(1) } else { u32(0) }' } else { 'u32(${v})' }
	return '\tC.ioc_pub(${idx}, ${expr}, u32(0)) // [display] reads'
}

// display_check: the shapes [display] does not support yet, refused by name rather than built
// into an image that misbehaves.
fn display_check(m Model) {
	if !m.display.on {
		return
	}
	if !m.target.threadx {
		panic('loom2v: [display] needs [target] kind = "threadx": the display is a thread of its own')
	}
	if m.trace.on {
		panic('loom2v: [display] with [trace]: the display thread is not in the trace manifest yet ' +
			'(its ids and the thread cap) — enable one or the other')
	}
	if has_satellite(m) {
		panic('loom2v: [display] on a node with a satellite image: not supported yet')
	}
	if m.display.nm && !m.nm.on {
		panic('loom2v: [display] nm = true needs [nm]: the screen shows the node\'s NM instances')
	}
}

// lowest_app_prio: the numerically largest (lowest) priority of this image's FB threads — the
// floor every platform thread that must yield to them is placed below. A service's thread does not
// count: it goes below those platform threads too (validate_service_prio).
fn lowest_app_prio(m Model) int {
	mut lowest := 0
	for pname, thrs in m.part.threads_of {
		if m.part.external[pname] {
			continue
		}
		for t in thrs {
			if service_on(m, t) != none {
				continue
			}
			p := m.part.thread_prio[t] or { 10 }
			if p > lowest {
				lowest = p
			}
		}
	}
	return if lowest == 0 { 10 } else { lowest }
}

// display_prio: below every other thread of the image — the application threads and, when the
// node runs DoIP, the network's two threads under them (doip_net_prio).
fn display_prio(m Model) int {
	p := if m.doip.on { doip_net_prio(m) + 2 } else { lowest_app_prio(m) + 1 }
	if p > 31 {
		panic('loom2v: [display]: its thread runs below every other thread, at ${p} — past ThreadX\'s 0..31; ' +
			'give the application threads lower numbers')
	}
	return p
}

fn display_c_decls(m Model) []string {
	if !m.display.on {
		return []string{}
	}
	mut g := ['fn C.display_thread_create(u32)']
	if m.watch.on {
		g << 'fn ${display_tcb.all_before('()')}() voidptr // its thread, for the watchdog to count'
	}
	return g
}

// display_target_create: in tx_application_define, after every other thread is created.
fn display_target_create(m Model) []string {
	if !m.display.on {
		return []string{}
	}
	return ['\tC.display_thread_create(u32(${display_prio(m)})) // [display]: below every other thread']
}

// display_build_lines: what the image links for its display, for gen/loom_build.mk — only with
// [display]; an image without one is generated exactly as before. The Makefiles of a board that
// can drive a display (one with a boards/<board>/display.mk) list both variables, pinned by
// threadx_makefiles_test.v; any other board's build stops at that missing file by name.
fn display_build_lines(m Model) string {
	if !m.target.threadx || !m.display.on {
		return ''
	}
	return '# [display]: the board\'s display thread, LVGL, and this node\'s screen\n' +
		r'$(if $(wildcard $(REPO)/boards/$(BOARD)/display.mk),,$(error [display]: board $(BOARD) has no display (boards/$(BOARD)/display.mk)))' +
		'\ninclude ' + r'$(REPO)/boards/$(BOARD)/display.mk' + '\n' +
		'LOOM_DISPLAY_SRCS = ' + r'$(DISPLAY_SRCS) ' + m.display.ui + r' $(LVGL_A)' + '\n' +
		'LOOM_DISPLAY_DEFS = ' + r'$(DISPLAY_CFLAGS)' + '\n'
}

// display_gen_h: gen/display_gen.h, the cell of each signal the screen reads — a header the screen
// includes, so a cell that moves recompiles the screen and nothing else.
fn display_gen_h(m Model, ioc_idx map[string]int) []string {
	mut h := ['/* generated by loom2v from ecu.toml [display] — do not edit */', '#ifndef DISPLAY_GEN_H',
		'#define DISPLAY_GEN_H']
	for s in m.display.reads {
		h << '#define DISPLAY_SIG_${snake(s).to_upper()} ${ioc_idx[display_cell_key(s)]}'
	}
	for s in m.display.writes {
		h << '#define DISPLAY_OUT_${snake(s).to_upper()} ${ioc_idx[s]} /* [display] writes: ioc_pub(cell, value, 0) */'
	}
	buses := display_nm_buses(m)
	if buses.len > 0 {
		req := []string{len: buses.len, init: ioc_idx[display_nm_key(index, 'req')].str()}
		st := []string{len: buses.len, init: ioc_idx[display_nm_key(index, 'state')].str()}
		h << '/* [display] nm: each NM instance, [nm]\'s first — its bus, its requesters\' cell (ids 0..31, 32..63),'
		h << ' * its state\'s cell (state | frames received since it fell asleep << 8, the last id with bit 31 for a'
		h << ' * 29-bit one) */'
		h << '#define DISPLAY_NM_N ${buses.len}'
		h << '#define DISPLAY_NM_BUSES { ${buses.map('"${it}"').join(', ')} }'
		h << '#define DISPLAY_NM_REQ_CELLS { ${req.join(', ')} }'
		h << '#define DISPLAY_NM_STATE_CELLS { ${st.join(', ')} }'
		for i, name in display_nm_states {
			h << '#define DISPLAY_NM_${name.to_upper()} ${i}'
		}
	}
	h << '#endif'
	return h
}

// display_nm_states: comm/nm State in its order — the values of a [display] nm state cell's
// bits 0..7, pinned against comm/nm by display_target_test.v
const display_nm_states = ['bus_sleep', 'repeat_message', 'normal_operation', 'ready_sleep',
	'prepare_bus_sleep']
