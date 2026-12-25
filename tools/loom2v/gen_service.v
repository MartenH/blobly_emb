module main

import toml
import tools.cfgschema
import tools.ecumodel

// Services (docs/service-threads.md): the emission. What a [[service]] may be is ecumodel's
// (service.v there), refused before this runs. It arrives here as an application unit with the one
// handler `on_wake`, so its ports, its state and its signals are emitted as an FB's; this file is
// what differs: the wait in place of the tick, the wake a queued event gives, the signals that cross
// between the threads of a ThreadX image, and the load of a thread every other one preempts.

struct ServiceCfg {
	name    string
	thread  string
	wait_ms int
	stack   int
	queues  []string // the queued signals it takes: each wakes it
}

fn parse_services(doc toml.Doc, sig_of map[string]SigInfo) []ServiceCfg {
	mut out := []ServiceCfg{}
	for s in ecumodel.toml_arr(doc, 'service') {
		sm := s.as_map()
		reads := (sm['reads'] or { toml.Any([]toml.Any{}) }).array().map(it.string())
		out << ServiceCfg{
			name:    (sm['name'] or { toml.Any('') }).string()
			thread:  (sm['thread'] or { toml.Any('') }).string()
			wait_ms: int((sm['wait_ms'] or { toml.Any(0) }).int())
			stack:   int((sm['stack'] or { toml.Any(cfgschema.ecu.key('service', 'stack').def.int()) }).int())
			queues:  reads.filter((sig_of[it] or { SigInfo{} }).queue > 0)
		}
	}
	return out
}

// service_idx: which wake cell a service waits on, -1 when `unit` is an FB
fn service_idx(m Model, unit string) int {
	for i, s in m.services {
		if s.name == unit {
			return i
		}
	}
	return -1
}

fn is_service(m Model, unit string) bool {
	return service_idx(m, unit) >= 0
}

// service_on: the service a thread hosts, if it hosts one
fn service_on(m Model, thr string) ?ServiceCfg {
	for s in m.services {
		if s.thread == thr {
			return s
		}
	}
	return none
}

// service_wake_line: wakes the service that takes `signal`'s events, '' when an FB's handler does.
// After the push, so a service that is already running finds the event before it waits again.
fn service_wake_line(m Model, signal string) string {
	for i, s in m.services {
		if signal in s.queues {
			return if m.target.on { 'C.service_wake(${i})' } else { 'osal.service_wake(${i})' }
		}
	}
	return ''
}

// queue_publish: a received event into its queue, and its service woken
fn queue_publish(m Model, si SigInfo, ptr string) string {
	wake := service_wake_line(m, si.name)
	push := queue_push_line(si, ptr)
	return if wake == '' { push } else { '${push}\n${wake} // the service that takes it' }
}

// service_take_lines: a service's queued input. It runs on its timeout too, so an empty queue is
// said in the port and does not end the run.
fn service_take_lines(m Model, name string) []string {
	si := m.sig_of[name] or { return []string{} }
	f := snake(name)
	return [
		'\tinp.${f}_new = evq.pop(&${queue_global(name)}[0], ${si.queue}, u32(sizeof(sig.${name})), &inp.${f}, &st.evq_seen_${f}, &inp.${f}_lost)',
	]
}

// service_nap_ms: the longest a ThreadX service sleeps at a time, the shortest load window
// (loom.account): its thread publishes its own load, and one asleep for a minute would leave the
// last busy window standing.
const service_nap_ms = 100

// service_wait_lines: the end of a service's pass, in place of an FB thread's tick: until one of its
// queues holds an event, a pool of its has moved (comm/bulk ends.v `pending`), or `wait_ms` has passed. One run takes one event of each queue, so with more
// waiting it runs again at once. The loop is what decides, not the wake: a wake kept from an event
// that an earlier run has already taken costs one look here, never a run with nothing in it.
fn service_wait_lines(m Model, s ServiceCfg, slot int) []string {
	id := service_idx(m, s.name)
	now := if m.target.on { 'C.board_now_us()' } else { 'osal.now_us()' }
	mut news := s.queues.map('!evq.pending(&${queue_global(it)}[0])')
	news << service_pools(m, s.name).map('!st.pools_${snake(s.name)}.${snake(it.name)}.pending()')
	cond := news.join(' && ')
	mut g := ['\t\twait0 := ${now}', if cond == '' { '\t\tfor {' } else { '\t\tfor ${cond} {' },
		'\t\t\twaited := ${now} - wait0', '\t\t\tif waited >= ${u64(s.wait_ms) * 1000} {', '\t\t\t\tbreak',
		'\t\t\t}', '\t\t\tleft := ${u64(s.wait_ms) * 1000} - waited']
	if m.target.on {
		g << '\t\t\tC.service_wait(${id}, if left > ${service_nap_ms * 1000} { u32(${service_nap_ms}) } else { u32((left + 999) / 1000) })'
		g << '\t\t\tsched.account(0, C.board_now_us()) // idle: its load falls while it waits'
		g << load_pub_slot_lines(slot).map('\t${it}')
	} else {
		g << '\t\t\tosal.service_wait(${id}, left)'
	}
	g << '\t\t}'
	return g
}

// load_pub_slot_lines: a thread's load, to the slot the comm thread sums
fn load_pub_slot_lines(slot int) []string {
	return [
		'\t\tC.load_pub_slot(${slot}, u32(sched.load_permille()), u32(sched.load_permille_100ms()),',
		'\t\t\tu32(sched.load_permille_1s()), u32(sched.load_permille_10s()), sched.overruns())',
	]
}

// validate_service_prio: the threads the platform places below the FBs, the network's and the
// display's (doip_net_prio, display_prio), run above a service as the FBs do: it computes for as long
// as it likes, and a tester's connection must not wait for it.
fn validate_service_prio(m Model) {
	mut low := -1
	mut what := ''
	if m.eth_frames.len > 0 {
		low, what = eth_svc_prio, 'the ethernet service thread'
	}
	if m.doip.on && doip_net_prio(m) + 1 > low {
		low, what = doip_net_prio(m) + 1, 'the [doip] threads'
	}
	if m.display.on && display_prio(m) > low {
		low, what = display_prio(m), 'the [display] thread'
	}
	for s in m.services {
		p := m.part.thread_prio[s.thread] or { 10 }
		if p <= low {
			panic('loom2v: service "${s.name}" runs on thread "${s.thread}" (priority ${p}), but ${what} (${low}) must preempt it — a service takes as long as it takes: give its thread a priority of at least ${low + 1}')
		}
	}
}

// eth_svc_prio: driver/eth/eth_netx.c's receive service thread
const eth_svc_prio = 5

// validate_cell_readers: a cell the platform writes (a received signal, an io point, a parameter) has
// one reader slot (boards/common/ioc.h), so two threads of this image cannot both read it: one
// preempting the other inside its copy would hand the writer the buffer being copied.
fn validate_cell_readers(m Model, doc toml.Doc, ioc_idx map[string]int) {
	mut fb_written := map[string]bool{}
	for u in ecumodel.app_units(doc) {
		for h in (u.as_map()['handler'] or { toml.Any([]toml.Any{}) }).array() {
			for w in (h.as_map()['writes'] or { toml.Any([]toml.Any{}) }).array() {
				fb_written[w.string()] = true
			}
		}
	}
	for name, _ in ioc_idx {
		if name in fb_written {
			continue // an FB's own signal: its other readers have cells of their own (thread_cells)
		}
		mut threads := []string{}
		for unit, thr in m.part.fb_thread {
			if m.part.external[m.part.thread_part[thr] or { '' }] or { false } {
				continue
			}
			if name in (m.fb_reads_by[unit] or { []string{} }) && thr !in threads {
				threads << thr
			}
		}
		if threads.len > 1 {
			threads.sort()
			panic('loom2v: [target] kind="threadx": signal "${name}" comes from the platform and is read on ${threads.len} threads (${threads.join(', ')}) — its cell has one reader slot; read it on one thread and pass it on in a signal of its own')
		}
	}
}

// --- ThreadX ---------------------------------------------------------------------------------

// service_target_decls: boards/common/service.c
fn service_target_decls(m Model) []string {
	if m.services.len == 0 {
		return []string{}
	}
	return ['fn C.service_init(int)', 'fn C.service_wake(int)', 'fn C.service_wait(int, u32)',
		"fn C.thread_exec_add(int, u32) // a thread's own execution µs, slot by slot",
		'fn C.thread_exec_us(u32) u32 // the sum over a mask of slots: what preempted a service']
}

// service_target_init: the wake cells, before any thread runs
fn service_target_init(m Model) []string {
	if m.services.len == 0 {
		return []string{}
	}
	return ['\tC.service_init(${m.services.len})']
}

fn service_excl_name(thr string) string {
	return 'preempt_clock_${thr}'
}

// preempt_mask: the load slots of the application threads that preempt `thr`
fn preempt_mask(m Model, app_threads []string, thr string) u32 {
	pr := m.part.thread_prio[thr] or { 10 }
	mut mask := u32(0)
	for i, t in app_threads {
		if (m.part.thread_prio[t] or { 10 }) < pr {
			mask |= u32(1) << i
		}
	}
	return mask
}

// service_excl_fns: per service, the execution time of everything on its image that preempts it and
// counts its own: the threads above it and the io thread. A pass of any length may have been
// interrupted many times, and without this its load would hold theirs again.
fn service_excl_fns(m Model, app_threads []string) []string {
	mut g := []string{}
	for s in m.services {
		mask := preempt_mask(m, app_threads, s.thread)
		io := if m.io_points.len > 0 { ' + C.io_exec_us()' } else { '' }
		g << 'fn ${service_excl_name(s.thread)}() u32 {'
		g << '\treturn C.thread_exec_us(0x${mask.hex()})${io}'
		g << '}'
		g << ''
	}
	return g
}

// thread_stack: an application thread's stack, bytes
fn thread_stack(m Model, thr string) int {
	s := service_on(m, thr) or { return 4096 }
	return s.stack
}

// ThreadCell: a node-internal signal written on one thread of a ThreadX image and read on another.
// Its cell in the writer's state is that thread's alone, so each reading thread gets a byte-IOC
// cell of its own (one writer, one reader: boards/common/ioc.h).
struct ThreadCell {
	signal string
	writer string
	reader string
	idx    int
}

// thread_cells: every one, numbered after the image's other byte-IOC cells
fn thread_cells(m Model) []ThreadCell {
	mut out := []ThreadCell{}
	if !m.target.threadx {
		return out
	}
	base := iocb_base(m)
	for part, units in m.part.by_part {
		if m.part.external[part] {
			continue
		}
		mut writer := map[string]string{}
		mut readers := map[string][]string{}
		for u in units {
			um := u.as_map()
			thr := m.part.fb_thread[(um['name'] or { toml.Any('') }).string()] or { continue }
			for h in (um['handler'] or { toml.Any([]toml.Any{}) }).array() {
				hm := h.as_map()
				for w in (hm['writes'] or { toml.Any([]toml.Any{}) }).array() {
					writer[w.string()] = thr
				}
				for r in (hm['reads'] or { toml.Any([]toml.Any{}) }).array() {
					if thr !in readers[r.string()] {
						readers[r.string()] << thr
					}
				}
			}
		}
		for name in m.sig_names {
			si := m.sig_of[name] or { continue }
			w := writer[name] or { continue }
			if !si.local || si.queue > 0 || si.remote || comm_pubs(m).any(it.name == name) {
				continue // a queue crosses threads itself; the others have their own way over
			}
			for r in readers[name] or { []string{} } {
				if r != w {
					out << ThreadCell{name, w, r, base + out.len}
				}
			}
		}
	}
	return out
}

fn thread_cell_of(m Model, signal string, reader string) ?ThreadCell {
	for c in thread_cells(m) {
		if c.signal == signal && c.reader == reader {
			return c
		}
	}
	return none
}

// thread_cell_pubs: a written signal's new value, to the other threads that read it
fn thread_cell_pubs(m Model, signal string) []string {
	return thread_cells(m).filter(it.signal == signal).map('\tC.iocb_pub(${it.idx}, &outp.${snake(signal)}) // to thread ${it.reader}')
}

// thread_cell_restore_lines: a value restored into its writer's cell at thread entry, to the
// services that read it. validate_thread_cells keeps those below the writer, so none runs before this.
fn thread_cell_restore_lines(m Model, thr string) []string {
	return thread_cells(m).filter(it.writer == thr && restored(m, it.signal)).map('\tC.iocb_pub(${it.idx}, &st.cell_${snake(it.signal)}) // restored: to thread ${it.reader}')
}

fn restored(m Model, signal string) bool {
	si := m.sig_of[signal] or { return false }
	return si.persist != '' || si.retain
}

fn thread_cell_boot(m Model) []string {
	return thread_cells(m).map('\tC.iocb_cfg(${it.idx}, u16(sizeof(sig.${it.signal}))) // ${it.signal}: thread ${it.writer} -> ${it.reader}')
}

// validate_thread_cells: what a signal between two threads of a ThreadX image needs
fn validate_thread_cells(m Model) {
	cells := thread_cells(m)
	for c in cells {
		if restored(m, c.signal) && service_on(m, c.reader) == none {
			panic('loom2v: persistent signal "${c.signal}" is written on thread "${c.writer}" and read by an fb on ' +
				'thread "${c.reader}" — the value is restored on the writer\'s thread, and the reader could run ' +
				'before it; keep the writer and its fb readers on one thread')
		}
		wp, rp := m.part.thread_prio[c.writer] or { 10 }, m.part.thread_prio[c.reader] or { 10 }
		if restored(m, c.signal) && rp <= wp {
			panic('loom2v: retained signal "${c.signal}" is written on thread "${c.writer}" (priority ${wp}) and read by a service on ' +
				'thread "${c.reader}" (priority ${rp}), which could run before it is restored — the value is restored ' +
				"on the writer's thread; give the reading service's thread a higher number than ${wp}")
		}
		size := sig_struct_size(m.sig_of[c.signal] or { SigInfo{} })
		if size > ioc_max {
			panic('loom2v: signal "${c.signal}" is ${size} bytes as a struct, but a cell between threads carries at most ${ioc_max} (boards/common/ioc.h IOC_MAX) — split it')
		}
	}
	if cells.len > 0 {
		if why := iocb_overflow(m) {
			panic('loom2v: [target] kind="threadx": ${why}')
		}
	}
}
