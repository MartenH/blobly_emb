module main

import toml
import tools.cfgschema
import tools.ecumodel

// Services (docs/service-threads.md): the emission. What a [[service]] may be is ecumodel's
// (service.v there), refused before this runs. It arrives here as an application unit with the one
// handler `on_wake`, so its ports, its state and its signals are emitted as an FB's (one that
// crosses threads by gen_xthread.v); this file is what differs: the wait in place of the tick, the
// wake a queued event gives, and the load of a thread every other one preempts.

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

// fb_threads: a partition's threads that run FBs. What is generated for one FB thread only (faults,
// routines) counts these: a service's thread owns neither.
fn fb_threads(m Model, part string) []string {
	return (m.part.threads_of[part] or { [''] }).filter(service_on(m, it) == none)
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
	push := queue_push_line(m, si, ptr)
	return if wake == '' { push } else { '${push}\n${wake} // the service that takes it' }
}

// service_take_lines: a service's queued input. It runs on its timeout too, so an empty queue is
// said in the port and does not end the run.
fn service_take_lines(m Model, name string) []string {
	si := m.sig_of[name] or { return []string{} }
	f := snake(name)
	return [
		'\tinp.${f}_new = evq.pop(${queue_off_name(name)}, ${si.queue}, u32(sizeof(sig.${name})), &inp.${f}, &st.evq_seen_${f}, &inp.${f}_lost)',
	]
}

// service_nap_ms: the longest a ThreadX service sleeps at a time, the shortest load window
// (loom.account): its thread publishes its own load, and one asleep for a minute would leave the
// last busy window standing.
const service_nap_ms = 100

// service_wait_lines: the end of a service's pass, in place of an FB thread's tick: until one of its
// queues holds an event, a pool of its has moved (comm/bulk ends.v `pending`), or `wait_ms` has
// passed. One run takes one event of each queue, so with more waiting it runs again at once. The
// loop is what decides, not the wake: a wake kept from an event that an earlier run has already
// taken costs one look here, never a run with nothing in it.
fn service_wait_lines(m Model, s ServiceCfg, slot int) []string {
	id := service_idx(m, s.name)
	now := if m.target.on { 'C.board_now_us()' } else { 'osal.now_us()' }
	mut news := s.queues.map('!evq.pending(${queue_off_name(it)}, ${m.sig_of[it].queue})')
	news << service_pools(m, s.name).map('!st.${pool_end(it)}.pending()')
	cond := news.join(' && ')
	mut g := ['\t\twait0 := ${now}', if cond == '' { '\t\tfor {' } else { '\t\tfor ${cond} {' },
		'\t\t\twaited := ${now} - wait0', '\t\t\tif waited >= ${u64(s.wait_ms) * 1000} {', '\t\t\t\tbreak',
		'\t\t\t}', '\t\t\tleft := ${u64(s.wait_ms) * 1000} - waited']
	if m.target.on {
		g << '\t\t\tC.service_wait(${id}, if left > ${service_nap_ms * 1000} { u32(${service_nap_ms}) } else { u32((left + 999) / 1000) })'
		g << '\t\t\tsched.account(0, C.board_now_us()) // idle: its load falls while it waits'
		g << load_pub_slot_lines(slot).map('\t${it}')
		g << watch_pass_lines(m, '&g_${s.thread}_tcb[0]', '\t\t\t')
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

// thread_stack: an application thread's stack, bytes: what the platform's side of its handlers needs
// (gen_stack.v). Where a service's on_wake runs on it too, that is what the service asked for and the room
// its ports take past the usual; without privileges it runs on a stack of its own (app_stack_bytes).
fn thread_stack(m Model, part string, thr string) int {
	need := fb_stack_bytes(m, part, thr)
	s := service_on(m, thr) or { return need }
	return if app_protected(m, part) { need } else { s.stack + need - fb_stack_bytes_least }
}
