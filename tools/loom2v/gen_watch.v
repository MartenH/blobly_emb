module main

import arrays
import toml
import tools.ecumodel

// The watchdog (docs/watchdog.md): the emission. boards/common/watch.c judges a ThreadX image's threads
// in the kernel tick; here each is given its number and its limit before the kernel runs any of them,
// and shows at the end of every pass that it made one. What the limits are is ecumodel's (watch.v).

// WatchCfg is what the image's threads are held to; the zero value = no watchdog.
struct WatchCfg {
	on       bool
	hw_ms    int           // the hardware watchdog's timeout
	start_ms int           // a judged thread's first pass
	first_ms int           // by when every judged thread of the node, on either core, has made it or was found late
	core_ms  int           // the owner image's: how long the second core may be silent; 0 = none is watched
	threads  []WatchThread // thread id - 1 is its place: the ids of gen/trace-manifest.csv, the display's behind them
}

struct WatchThread {
	name  string
	tcb   string // the V expression of its TX_THREAD, as owner_thread_names has it
	ms    int    // the longest it may go without finishing a pass; 0 = counted, never judged
	shown bool   // makes no passes of ours: counted by the kernel's switches to it
}

const display_tcb = 'C.board_display_tcb()'

// watch_reset_hold_ms: a reset a tester asked for waits for its answer to leave, on CAN and on DoIP
// (diag.wire_drain, doipnet.drain_tx: 0.52 s), and tries the journal again: no hang. Asked for anew at
// each try, of which there are 20 at the most (gen_diag.v diag_target_reset).
const watch_reset_hold_ms = 1000

// watch_cfg: the owner image's
fn watch_cfg(m Model, doc toml.Doc, comm_thread_on bool) WatchCfg {
	w := ecumodel.watchdog_of(doc)
	if !w.on {
		return WatchCfg{}
	}
	part := m.part.core_of.keys().filter(!m.part.external[it])[0] or { return WatchCfg{} }
	limits := ecumodel.watch_limits(doc)
	start_ms := int(life_transition_us(doc) / 1000)
	mut threads := []WatchThread{}
	for t in owner_thread_names(m, part, m.part.threads_of[part] or { [''] }, comm_thread_on) {
		if t.note != '' { // DoIP's and the network stack's
			threads << WatchThread{
				name:  t.note
				tcb:   t.tcb
				shown: true
			}
			continue
		}
		mut name := if t.tcb == eth_tcb { 'eth' } else { 'comm' }
		mut ms := w.comm_ms
		if t.sched != '' {
			name = if t.thr != '' { t.thr } else { part }
			ms = limits[t.thr] or { ecumodel.watch_floor_ms }
		} else if t.tcb == io_tcb {
			name = 'io'
			ms = ecumodel.watch_limit_ms(io_fastest_ms(m))
		}
		threads << WatchThread{
			name: name
			tcb:  t.tcb
			ms:   ms
		}
	}
	if m.display.on {
		threads << WatchThread{
			name:  'display'
			tcb:   display_tcb
			shown: true
		}
	}
	return WatchCfg{
		on:       true
		hw_ms:    w.timeout_ms
		start_ms: start_ms
		first_ms: arrays.max(arrays.append(limits.values(), [start_ms, w.comm_ms])) or { start_ms }
		core_ms:  if ecumodel.watched_core(doc) == '' { 0 } else { ecumodel.watch_core_ms }
		threads:  threads
	}
}

// sat_watch_cfg: a satellite image's, whose core judges its own threads. The main core watches that core
// as a whole (core_ms), and the hardware watchdog that one.
fn sat_watch_cfg(m Model, doc toml.Doc, part string) WatchCfg {
	if !m.watch.on {
		return WatchCfg{}
	}
	limits := ecumodel.watch_limits(doc)
	mut threads := []WatchThread{}
	for t in sat_thread_names(m, part) {
		threads << WatchThread{
			name: if t.sched == '' { 'comm' } else { t.thr }
			tcb:  t.tcb
			ms:   if t.sched == '' {
				ecumodel.watchdog_of(doc).comm_ms
			} else {
				limits[t.thr] or { ecumodel.watch_floor_ms }
			}
		}
	}
	return WatchCfg{
		on:       true
		start_ms: m.watch.start_ms
		threads:  threads
	}
}

// watch_id: a thread's number, from 1; 0 = the watchdog is off, or it is not this image's
fn watch_id(m Model, tcb string) int {
	for i, t in m.watch.threads {
		if t.tcb == tcb {
			return i + 1
		}
	}
	return 0
}

// watch_c_decls: the seam boards/common/watch.c gives an image that has the watchdog
fn watch_c_decls(m Model) []string {
	if !m.watch.on {
		return []string{}
	}
	mut g := [
		"fn C.watch_start(voidptr, u32, u32, u32) // the threads' storage, how many, a first pass within (ms), the hardware's timeout (ms)",
		'fn C.watch_limit(u32, u32) // thread, the longest it may be silent (ms)',
		'fn C.watch_pass(u32) // the calling thread made a pass',
	]
	if m.watch.core_ms > 0 {
		g << 'fn C.watch_core(voidptr, u32) // the second core: the word it moves, the longest it may stand (ms)'
		g << 'fn C.xcore_alive_word() voidptr // that word (xcore_map.h)'
	}
	if m.watch.threads.any(it.shown) {
		g << 'fn C.watch_shown(u32, voidptr) // thread, its TX_THREAD: counted by its runs, never judged'
	}
	if m.view == '' && m.isotp_conns.len > 0 {
		g << 'fn C.watch_hold(u32) // nobody is counted for so long (ms)'
	}
	if watch_id(m, eth_tcb) > 0 {
		g << 'fn C.watch_park(u32) // the calling thread is not counted until its next pass'
	}
	return g
}

// watch_globals: what the tick keeps of each thread, read by name over SWD
fn watch_globals(m Model) []string {
	if !m.watch.on {
		return []string{}
	}
	return exported_global('g_watch', '[${m.watch.threads.len}][4]u32')
}

// watch_define_lines: each thread's limit, before the kernel runs any of them
fn watch_define_lines(m Model) []string {
	mut g := []string{}
	for i, t in m.watch.threads {
		if t.shown {
			g << '\tC.watch_shown(u32(${i + 1}), ${t.tcb}) // ${t.name}'
		} else {
			g << '\tC.watch_limit(u32(${i + 1}), u32(${t.ms})) // ${t.name}' +
				if t.ms == 0 { ': not judged' } else { '' }
		}
	}
	return g
}

// watch_boot_lines: the last thing before the kernel, whose tick feeds the hardware watchdog from then
// on — but for the io points and the satellite's release where an FB there uses an io point
fn watch_boot_lines(m Model) []string {
	if !m.watch.on {
		return []string{}
	}
	mut g := [
		'\tC.watch_start(&g_watch[0][0], u32(${m.watch.threads.len}), u32(${m.watch.start_ms}), u32(${m.watch.hw_ms}))',
	]
	if m.watch.core_ms > 0 {
		g << '\tC.watch_core(C.xcore_alive_word(), u32(${m.watch.core_ms}))'
	}
	return g
}

// watch_pass_lines: the thread of `tcb` made a pass
fn watch_pass_lines(m Model, tcb string, ind string) []string {
	id := watch_id(m, tcb)
	return if id == 0 {
		[]string{}
	} else {
		['${ind}C.watch_pass(u32(${id})) // for the watchdog: a pass is made']
	}
}

// watch_hold_lines: the comm thread is about to wait before a reset a tester asked for
fn watch_hold_lines(m Model, ind string) []string {
	if !m.watch.on {
		return []string{}
	}
	return ['${ind}C.watch_hold(u32(${watch_reset_hold_ms})) // the waits before the reset are no hang']
}

// watch_park_lines: the thread of `tcb` waits for something outside the ECU
fn watch_park_lines(m Model, tcb string, ind string) []string {
	id := watch_id(m, tcb)
	return if id == 0 {
		[]string{}
	} else {
		['${ind}C.watch_park(u32(${id})) // for the watchdog: not counted until its first pass']
	}
}
