module main

import toml
import tools.ecumodel

// The crash record (docs/lifecycle.md "A crash"): the emission. boards/common/crash.c writes one
// when the processor faults and resets the chip; here every thread of a ThreadX image is given the
// name its record carries (crash_bind), and a node with a fault memory turns the record of the run
// before into a DTC ([[fault]] on = "crash") and a data identifier ([[did]] crash = true).

// ThreadName is one thread the platform can name: its control block, and its scheduler when it runs
// handlers.
struct ThreadName {
	tcb   string // the V expression of its TX_THREAD
	sched string // its loom.Scheduler, '' for a thread that has none
	thr   string // the [[partition.thread]] it is, '' for a platform thread or a partition that declares none
	note  string
}

// the platform's own threads
const comm_tcb = '&g_comm_tcb[0]'
const io_tcb = '&g_io_tcb[0]'
const eth_tcb = '&g_eth_tcb[0]'

// owner_thread_names: this image's threads in the order gen/trace-manifest.csv numbers them, from 1
// (emit_manifest): the comm thread, the application's, the io thread, the eth thread, DoIP's.
// The kernel's timer and the display's thread are not named here: they own no manifest id a node
// could count on.
fn owner_thread_names(m Model, part string, app_threads []string, comm_thread_on bool) []ThreadName {
	mut out := []ThreadName{}
	if comm_thread_on {
		out << ThreadName{
			tcb: comm_tcb
		}
	}
	for thr in app_threads {
		own := if app_threads.len > 1 { thr } else { part }
		out << ThreadName{
			tcb:   '&g_${own}_tcb[0]'
			sched: 'g_sched_${own}'
			thr:   thr
		}
	}
	if m.io_points.len > 0 {
		out << ThreadName{
			tcb: io_tcb
		}
	}
	if eth_thread_on(m) {
		out << ThreadName{
			tcb: eth_tcb
		}
	}
	if comm_thread_on {
		out << doip_thread_names(m)
	}
	return out
}

// sat_thread_names: a satellite image's threads, numbered from 1 on its own core: its comm thread
// first, where it drives a bus.
fn sat_thread_names(m Model, part string) []ThreadName {
	comm := sat_buses(m, part).len > 0
	mut out := []ThreadName{}
	for i, thr in sat_threads(m, part) {
		out << ThreadName{
			tcb:   '&g_${thr}_tcb[0]'
			sched: if comm && i == 0 { '' } else { 'g_sched_${thr}' }
			thr:   if comm && i == 0 { '' } else { thr }
		}
	}
	return out
}

// thread_name_lines: the threads named to the trace recorder, which numbers them in the order they
// come, and to the crash record, before the kernel runs any of them.
fn thread_name_lines(m Model, names []ThreadName) []string {
	mut g := []string{}
	if m.trace.on {
		for n in names {
			g << '\tC.trace_bind_thread(${n.tcb})' + if n.note == '' { '' } else { ' // ${n.note}' }
		}
	}
	for i, n in names {
		running := if n.sched == '' { 'unsafe { nil }' } else { '${n.sched}.running_ref()' }
		g << '\tC.crash_bind(&g_crash_names[${i}][0], ${n.tcb}, u32(${i + 1}), ${running})'
	}
	return g
}

// crash_decls: the seam boards/common/crash.c gives every ThreadX image.
fn crash_decls() []string {
	return ['fn C.crash_bind(voidptr, voidptr, u32, voidptr) // names a thread in a crash record (boards/common/crash.h)']
}

// crash_read_decls: ... and the node that reports the record.
fn crash_read_decls(m Model) []string {
	if !crash_told(m) {
		return []string{}
	}
	return ['fn C.crash_read(u32, &u32) u32', 'fn C.crash_clear(u32)']
}

fn crash_name_globals(n int) []string {
	return ['\tg_crash_names [${n}][4]u32 // struct crash_thread, one a thread']
}

// thread_handler_ids: the manifest's handler ids of each thread's handlers, in the order its
// scheduler holds them. An FB on no declared thread is on `first`.
fn thread_handler_ids(m Model, doc toml.Doc, first string) map[string][]int {
	mut hids := map[string][]int{}
	mut hid := 0
	for p in ecumodel.toml_arr(doc, 'partition') {
		pname := (p.as_map()['name'] or { toml.Any('') }).string()
		for c in m.part.by_part[pname] {
			cm := c.as_map()
			fbname := (cm['name'] or { toml.Any('') }).string()
			thr := m.part.fb_thread[fbname] or { first }
			for _ in (cm['handler'] or { toml.Any([]toml.Any{}) }).array() {
				hids[thr] << hid
				hid++
			}
		}
	}
	return hids
}

// fault_on_crash: `[[fault]] on = "crash"`, the fault that is failed when the run before ended in one
const fault_on_crash = 'crash'

// check_crash_fault: a crash fault is tested once a start, by the platform. It takes none of the keys
// that say who else tests it, or how often.
fn check_crash_fault(m map[string]toml.Any, name string) {
	for k in ['from', 'signal', 'enable', 'debounce'] {
		if k in m {
			panic('loom2v: [[fault]] "${name}": on = "crash" is tested once a start, by the platform — it takes no `${k}`')
		}
	}
}

// parse_crash_did: whether a [[did]] is the crash record.
fn parse_crash_did(m map[string]toml.Any, id int) bool {
	if !(m['crash'] or { toml.Any(false) }).bool() {
		return false
	}
	for k in ['ascii', 'bytes', 'signal', 'writable', 'param', 'param_status', 'tx_saturations',
		'write'] {
		if k in m {
			panic('loom2v: [[did]] 0x${id.hex()} is the crash record, which the node writes at its start and a tester only reads — `${k}` has no place there')
		}
	}
	return true
}

// crash_fault: the slot of the fault a crash sets, -1 = the node has none.
fn crash_fault(m Model) int {
	for i, f in m.faults {
		if f.on == fault_on_crash {
			return i
		}
	}
	return -1
}

// crash_did: the index of the data identifier that holds the crash record, -1 = the node has none.
fn crash_did(m Model) int {
	for i, d in m.dids {
		if d.crash {
			return i
		}
	}
	return -1
}

// crash_told: this node reports a crash to a tester. One that does not leaves the record where it
// is, for a debugger.
fn crash_told(m Model) bool {
	return crash_fault(m) >= 0 || crash_did(m) >= 0
}

// validate_crash: the record is written by a ThreadX image and read by its comm thread, which serves
// the DID and owns the fault memory.
fn validate_crash(m Model) {
	if !crash_told(m) {
		return
	}
	what := if crash_did(m) >= 0 { '[[did]] crash' } else { '[[fault]] on = "crash"' }
	if !m.target.threadx {
		panic('loom2v: ${what}: a crash is recorded on a ThreadX [target] — on a PC the operating system ends the program')
	}
	if m.isotp_conns.len == 0 {
		panic("loom2v: ${what} needs the node's diagnostic server — an [isotp] connection")
	}
	if m.faults.filter(it.on == fault_on_crash).len > 1 {
		panic('loom2v: two [[fault]]s with on = "crash" — a node\'s crash is one fault')
	}
}

// crash_report_globals: what the comm thread knows of the crash before this start.
fn crash_report_globals(m Model) []string {
	if !crash_told(m) {
		return []string{}
	}
	return ['\tg_crash ecu.Crash // the crash the run before ended in, if it did']
}

// crash_target_init: the records read, core 1's first so that core 0's is the one told when both
// left one; the data identifier filled, before any snapshot can take it; and the fault's result.
fn crash_target_init(m Model) []string {
	if !crash_told(m) {
		return []string{}
	}
	mut g := [
		'\tif C.crash_read(1, &g_crash.w[0]) != 0 {',
		'\t\tg_crash.left(1)',
		'\t}',
		'\tif C.crash_read(0, &g_crash.w[0]) != 0 {',
		'\t\tg_crash.left(0)',
		'\t}',
	]
	if crash_did(m) >= 0 {
		g << [
			'\tg_crash.handler = crash_handler_id(u32(g_crash.core), g_crash.w[ecu.crash_w_thread], g_crash.w[ecu.crash_w_handler])',
			'\tfor i in 0 .. ecu.crash_did_len {',
			'\t\tg_diag.server.dids[${crash_did(m)}].data[i] = g_crash.did(i)',
			'\t}',
			'\tg_diag.server.dids[${crash_did(m)}].len = ecu.crash_did_len',
		]
	}
	if crash_fault(m) >= 0 {
		g << '\tg_crash_test.failed = g_crash.happened()'
	} else {
		g << crash_clear_lines('\t') // the DID has it, and no fault memory waits for it
	}
	return g
}

// crash_step_lines: the crash fault's share of a pass, before the FBs' faults.
fn crash_step_lines(m Model, ind string) []string {
	i := crash_fault(m)
	if i < 0 {
		return []string{}
	}
	return ['${ind}g_crash_test.step(mut g_fmem, ${i}) // ${m.faults[i].name}: tested once a start']
}

// crash_taken_lines: once the fault memory has the crash, and its journal refused nothing of it, the
// record goes.
fn crash_taken_lines(m Model) []string {
	if crash_fault(m) < 0 {
		return []string{}
	}
	mut g := ['\t\tif g_crash_test.take_done(&g_fmem) { // reported: the next crash is another one']
	g << crash_clear_lines('\t\t\t')
	g << '\t\t}'
	return g
}

fn crash_clear_lines(ind string) []string {
	return ['${ind}C.crash_clear(0)', '${ind}C.crash_clear(1)']
}

// crash_handler_fn: the manifest's id of a crash record's handler. The record holds the handler's
// place among its thread's (crash.h CRASH_W_HANDLER), the one thing the crashing core can read.
fn crash_handler_fn(m Model, doc toml.Doc, owner []ThreadName) []string {
	if crash_did(m) < 0 {
		return []string{}
	}
	apps := owner.filter(it.sched != '')
	hids := thread_handler_ids(m, doc, if apps.len > 0 { apps[0].thr } else { '' })
	mut g := [
		'',
		'// crash_handler_id: the id gen/trace-manifest.csv gives handler `place` of a thread',
		'fn crash_handler_id(core u32, thr u32, place u32) u32 {',
		'\tmatch core << 8 | thr {',
	]
	for i, n in owner {
		if n.sched != '' {
			g << crash_handler_arm(0, i + 1, hids[n.thr] or { []int{} })
		}
	}
	for part, _ in m.part.threads_of {
		if !(m.part.external[part] or { false }) {
			continue
		}
		for i, n in sat_thread_names(m, part) {
			if n.sched != '' {
				g << crash_handler_arm(1, i + 1, hids[n.thr] or { []int{} })
			}
		}
	}
	g << ['\t\telse {}', '\t}', '\treturn ecu.crash_no_handler', '}']
	return g
}

// crash_handler_arm: one thread's ids. They ascend, so a run of consecutive ones is one line.
fn crash_handler_arm(core int, thr int, ids []int) []string {
	if ids.len == 0 {
		return []string{}
	}
	mut g := ['\t\t0x${core << 8 | thr:x} {']
	for i, id in ids {
		if i + 1 < ids.len && ids[i + 1] == id + 1 {
			continue
		}
		g << '\t\t\tif place < ${i + 1} {'
		g << if id == i { '\t\t\t\treturn place' } else { '\t\t\t\treturn place + ${id - i}' }
		g << '\t\t\t}'
	}
	g << '\t\t}'
	return g
}
