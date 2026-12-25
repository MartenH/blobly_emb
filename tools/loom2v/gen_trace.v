// loom2v's TRACE codegen — thin, cohesive, in one file (docs/com-modules.md).
//
// Trace generation used to be ~1000 lines smeared through gen.v. The redesign: the platform owns the
// protocol (comm/trace: TraceBuffer, handle_cmd, TraceModule) and the enter/exit hooks own recording
// (ISR = Cortex-M exec-change, thread = RTOS/Loom, FB = the Loom's set_trace_hook); loom2v only WIRES
// — parse [trace], validate what the target can honour, and emit the few config-shaped fragments.
//
// This file currently generates the ThreadX exec-hook RAW STREAM (HW-verified on the H735 and the H755):
// the comm thread freezes + snapshots the C ring (trace_hooks.c) on a host stop and serves it on
// record_id, tx_ready-gated. The host command-driven protocol (arm/stop/dump via routed TraceCmd)
// is served by comm/trace's TraceModule and lands via frame->module routing — not generated here.
module main

import os
import toml
import tools.candb
import tools.ecumodel
import comm.trace

// The [trace] config keys that are NOT endpoint bindings. Everything else in the block must be
// an endpoint name from comm.trace's schema — anything unknown fails generation.
const trace_config_keys = ['enabled', 'bus', 'level', 'mode', 'buffer_records', 'pre_pct',
	'push_ms', 'trigger']

// TraceCfg is the parsed [trace] block. Endpoint ids default to the docs/telemetry.md convention;
// sw_keys records which software-packer-only keys were set EXPLICITLY (so the ThreadX exec-hook
// path can reject them without rejecting a bare config).
struct TraceCfg {
mut:
	on             bool
	bus            string
	cmd_id         u32 = 0x7E2
	rsp_id         u32 = 0x7E3
	record_id      u32 = 0x7E5
	dump_fc_id     u32 = 0x7E6
	dump_fc_bound  bool // dump_fc bound -> the ISO-TP block dump (else the raw record stream)
	level          string = 'thread+fb'
	mode           string = 'ring'
	buffer_records int = 64
	pre_pct        int = 50
	push_us        u64 = 1_000_000
	budget_us      u64 // overrun trigger budget (0 = no software trigger)
	sw_keys        []string
	// the manifest this image is generated with, which op_ident reports (set by main once the
	// manifest is built, before any runner is emitted): manifest_ident and its handler-row count
	ident          u32
	ident_handlers int
}

// parse_trace parses the [trace] block: config keys plus one BINDING per module endpoint —
// `cmd = "TraceCmd"` / `record = 0x7E5` (a bus.dbc message name or a literal id), validated
// against comm.trace's endpoint schema (docs/com-modules.md): an unknown key fails generation
// listing the valid names, and a name binding's DLC must match the endpoint's declared dlc.
// A block is active unless enabled = false; bindings resolve against the DBC only when active.
fn parse_trace(doc toml.Doc, dbc string) TraceCfg {
	mut t := TraceCfg{}
	if trcfg := doc.value_opt('trace') {
		trm := trcfg.as_map()
		t.on = (trm['enabled'] or { toml.Any(true) }).bool()
		t.bus = (trm['bus'] or { toml.Any('') }).string()
		// Every key must be a config key or a schema endpoint — catch typos and stale keys at
		// generation, not as silently-ignored config.
		mut endpoint_names := []string{}
		for e in trace.endpoints {
			endpoint_names << e.name
		}
		for k, _ in trm {
			if k !in trace_config_keys && k !in endpoint_names {
				panic('loom2v: [trace] unknown key "${k}" — endpoints: ${endpoint_names}, ' +
					'config: ${trace_config_keys}')
			}
		}
		if t.on {
			for e in trace.endpoints {
				match e.name {
					'cmd' { t.cmd_id = trace_binding(trm, e.name, e.dlc, t.cmd_id, dbc) }
					'rsp' { t.rsp_id = trace_binding(trm, e.name, e.dlc, t.rsp_id, dbc) }
					'record' { t.record_id = trace_binding(trm, e.name, e.dlc, t.record_id, dbc) }
					'dump_fc' {
						t.dump_fc_id = trace_binding(trm, e.name, e.dlc, t.dump_fc_id, dbc)
						t.dump_fc_bound = e.name in trm
					}
					else { panic('loom2v: comm.trace endpoint "${e.name}" has no TraceCfg field — teach parse_trace about it') }
				}
			}
			// Every trace runner speaks STANDARD frames: the routers match `!rx.ext`, the module
			// fills rsp/record frames with ext = false, and TraceCfg keeps no width to say
			// otherwise. A 29-bit binding would be silently ignored (cmd, dump_fc) or truncated by
			// the classic FDCAN backend (rsp, record) — refuse it here, once, for every runner;
			// syscheck applies the same 11-bit rule to module frames.
			ext := trace_extended_binding(t)
			if ext != '' {
				panic('loom2v: [trace] ${ext} is an extended (29-bit) id — the trace endpoints are ' +
					'standard frames, use an id <= 0x7FF')
			}
		}
		t.level = (trm['level'] or { toml.Any(t.level) }).string()
		t.mode = (trm['mode'] or { toml.Any(t.mode) }).string()
		t.buffer_records = int((trm['buffer_records'] or { toml.Any(t.buffer_records) }).int())
		t.pre_pct = int((trm['pre_pct'] or { toml.Any(t.pre_pct) }).int())
		if pms := trm['push_ms'] {
			t.push_us = u64(pms.int()) * 1000
		}
		for k in ['push_ms', 'pre_pct'] {
			if k in trm {
				t.sw_keys << k
			}
		}
		// trigger = { source = "overrun", budget_us = N }: freeze the ring when a handler runs
		// longer than N µs. Only "overrun" is generated today; other sources are reserved.
		if tg := trm['trigger'] {
			tgm := tg.as_map()
			if (tgm['source'] or { toml.Any('') }).string() == 'overrun' {
				t.budget_us = u64((tgm['budget_us'] or { toml.Any(0) }).int())
			}
		}
	}
	return t
}

// trace_extended_binding names the first endpoint bound to a 29-bit id ("cmd 0x18DA00F1"), or ''.
fn trace_extended_binding(t TraceCfg) string {
	for name, id in {
		'cmd':     t.cmd_id
		'rsp':     t.rsp_id
		'record':  t.record_id
		'dump_fc': t.dump_fc_id
	} {
		if id > 0x7ff {
			return '${name} 0x${id.hex()}'
		}
	}
	return ''
}

// trace_binding resolves one endpoint binding: a literal number is the CAN id (used as-is —
// a colliding id is the author's problem); a string is a bus.dbc message name that must exist,
// its id is used, and its DLC must match the endpoint's declared dlc (validate at generation,
// per docs/com-modules.md "sizes must match").
fn trace_binding(trm map[string]toml.Any, key string, want_dlc u8, def u32, dbc string) u32 {
	v := trm[key] or { return def }
	if v is string {
		db := candb.load_dbc_file(dbc) or {
			panic('loom2v: [trace] ${key} = "${v}" is a bus.dbc message name but ${os.file_name(dbc)} did not load: ${err}')
		}
		id := dbc_id_of(db, snake(v)) or {
			panic('loom2v: [trace] ${key} = "${v}" is not a message in ${os.file_name(dbc)}')
		}
		// The width lives beside the id in the DBC (candb keeps `ext` separately), so an EFF
		// message with a small id would pass the numeric 0x7FF rule in parse_trace and then be
		// matched/sent as a STANDARD frame. Refuse it by its flag, not its value.
		if dbc_ext_of(db, snake(v)) or { false } {
			panic('loom2v: [trace] ${key} = "${v}" is an extended (29-bit) message in ' +
				'${os.file_name(dbc)} — the trace endpoints are standard frames')
		}
		if want_dlc > 0 {
			dlc := dbc_dlc_of(db, snake(v)) or { 0 }
			if dlc != int(want_dlc) {
				panic('loom2v: [trace] ${key} = "${v}" has dlc ${dlc} in ${os.file_name(dbc)}, but ' +
					'the trace.${key} endpoint sends/expects ${want_dlc} bytes')
			}
		}
		return u32(id)
	}
	// A literal id must be a legal CAN identifier — read as i64 (so a >32-bit value doesn't
	// wrap) and reject out-of-range before it becomes a bogus manifest frame.
	n := v.i64()
	if n < 0 || n > 0x1fff_ffff {
		panic('loom2v: [trace] ${key} ${n} is not a valid CAN id (0..0x1FFFFFFF)')
	}
	return u32(n)
}

// validate_trace_threadx rejects [trace] configs the ThreadX exec-hook stream cannot honour —
// fail generation rather than emit code that silently ignores config.
fn validate_trace_threadx(m Model) {
	// ThreadX target trace is the RAW exec-hook stream: THREAD/ISR records only, one classic
	// 11-bit frame per record, streamed by the single bus owner on the telemetry channel. No
	// TraceCmd/Rsp/HandlerStat/ISO-TP. Reject configs it can't honour rather than emit code
	// that silently ignores them.
	if m.target.threadx && m.trace.on {
		// The exec-change hooks fire on BOTH context switches and ISR enter/exit unconditionally,
		// so the stream is always exactly "thread+isr" — a "thread"-only or FB-inclusive level
		// can't be honoured. Reject anything but the one level the hooks actually produce.
		if m.trace.level !in ['thread+isr', 'all'] {
			panic('loom2v: [target] kind="threadx" [trace].level "${m.trace.level}" is not producible — ' +
				'the exec-change hooks always capture context switches AND ISRs, and "all" adds the ' +
				'FB records via the Loom hook — use level = "thread+isr" or "all"')
		}
		// Only the overwrite ring is implemented: trace_hooks.c records into a flight-recorder
		// ring until a host stop freezes it (no oneshot / stop-when-full mode). A "oneshot"
		// request would silently get overwrite-until-stopped behaviour.
		if m.trace.mode != 'ring' {
			panic('loom2v: [target] kind="threadx" [trace].mode "${m.trace.mode}" is not implemented — ' +
				'the exec-hook recorder is an overwrite ring frozen by a host stop — use mode = "ring"')
		}
		// The exec-hook recorder freezes only on a host stop; it has no overrun-triggered
		// freeze (m.trace.budget_us is only wired into the software packer's inline hook). A
		// [trace].trigger config would build, and then keep overwriting straight past every
		// overrun it was asked to catch.
		if m.trace.budget_us > 0 {
			panic('loom2v: [target] kind="threadx" [trace].trigger (budget_us) is not implemented — ' +
				'the exec-hook recorder records until a host stop, with no overrun freeze — ' +
				'drop the trigger for threadx builds')
		}
		// The exec-hook recorder has no HandlerStat heartbeat and no pre-trigger split. These
		// keys have working defaults but are inert here, so an explicitly-set one (copied from a
		// host trace block) would build while silently doing nothing. Reject rather than ignore.
		if m.trace.sw_keys.len > 0 {
			panic('loom2v: [target] kind="threadx" [trace] key(s) ${m.trace.sw_keys} are not implemented — ' +
				'the exec-hook recorder has no HandlerStat heartbeat (push_ms) or pre-trigger ' +
				'split (pre_pct) — remove these keys for threadx builds')
		}
		if m.trace.bus != '' && m.trace.bus != m.telem.bus {
			panic('loom2v: [target] kind="threadx" [trace].bus "${m.trace.bus}" must equal ' +
				'[telemetry].bus "${m.telem.bus}" — the single bus owner streams both on one channel')
		}
	}
}

// trace_c_decls: the extern for trace_hooks.c's snapshot (the C ring copier).
fn trace_c_decls(m Model) []string {
	if !m.trace.on {
		return []string{}
	}
	mut g := [
		'fn C.trace_snapshot(voidptr, u32) u32',
		'fn C.trace_arm()',
		'fn C.trace_freeze()',
		'fn C.trace_bind_thread(voidptr)',
	]
	if m.trace.level == 'all' {
		g << 'fn C.trace_fb(u32, u64, u32)'
	}
	return g
}

// trace_scratch_fields: the owner's stable snapshot buffer (a struct field of the comm state).
fn trace_scratch_fields(m Model, part string) []string {
	if !m.trace.on {
		return []string{}
	}
	return [
		'\tg_${part}_trace [${m.trace.buffer_records}][8]u8 // scratch snapshot of the trace ring (owner streams it)',
	]
}

// trace_module_globals: the module lives in __global (its dump scratch, the 520-byte block the
// ISO-TP link sends from, and the rest of its state — keep it off the 4 KB comm stack). Initialised at comm-thread start (trace_module_init). Its ring is
// trace_ring_global, outside the block, since it keeps its C name.
fn trace_module_globals(m Model) []string {
	if !m.trace.on {
		return []string{}
	}
	return ['\tg_tm trace.TraceModule']
}

// trace_ring_global: the trace ring, read out of RAM by name over SWD (h735_app's bench_test.sh)
fn trace_ring_global(m Model) []string {
	if !m.trace.on {
		return []string{}
	}
	return exported_global('g_trace_ring', '[${m.trace.buffer_records}]trace.Record')
}

// thread_globals: what a host thread keeps for its whole life and something else holds the address
// of — its scheduler, its state, a trace ring, the frame it receives into. V3 moves such a local to
// the heap, and the examples run with -gc none, so it is a __global; the thread takes a pointer
// (or, for an array, names the global) in place of the local.
fn thread_globals(decls []string) []string {
	if decls.len == 0 {
		return []string{}
	}
	mut out := ['__global (']
	for d in decls {
		out << '\t${d}'
	}
	out << ')'
	return out
}

// swd_names: the generated globals a debugger or bench reads by name (the SWD-observable rule)
const swd_names = ['g_trace_ring', 'io_startup_faults', 'g_rx_count', 'g_rx_last', 'g_fwd_count',
	'g_eth_rx_ok', 'g_eth_rx_drops', 'g_life', 'g_nvm']

// swd_name: is `name` one of them — a listed name, one of the journal's per-signal globals, or an
// event queue (gen_queue.v), whose loss count and peak a bench reads
fn swd_name(name string) bool {
	return name in swd_names || name.starts_with('g_nvm_') || name.starts_with('g_nvmres_')
		|| name.starts_with('g_evq_')
}

// exported_global: a __global that keeps its own name in C, so it can be read by that name. V3
// names a module's global `<module>__<name>`, and only one declared on its own line can carry the
// attribute.
fn exported_global(name string, typ string) []string {
	if !swd_name(name) {
		panic('loom2v: ${name} is exported by name but not in swd_names')
	}
	return ["@[export: '${name}']", '__global ${name} ${typ}']
}

// trace_module_init: construct the TraceModule from the bindings — the platform serves the
// protocol (docs/com-modules.md); dump_fc bound selects the ISO-TP block dump.
fn trace_module_init(m Model) []string {
	if !m.trace.on {
		return []string{}
	}
	return [
		'\tg_tm.init(u32(0x${m.trace.rsp_id.hex()}), u32(0x${m.trace.record_id.hex()}), 0, ${m.trace.dump_fc_bound}, // in place: no module-sized stack copy',
		'\t\ttrace.new_buffer(&g_trace_ring[0], ${m.trace.buffer_records}, .ring, 0))',
		trace_set_ident(m, 'g_tm', '\t'),
		'\tmut trace_txf := can.Frame{}',
	]
}

// trace_rx_arms: the router match arms inside the comm thread's rx drain — cmd routes to the
// module (with the exec-hook C recorder orchestrated around it: arm clears the C ring, stop
// imports the frozen window via load_snapshot so status/dump serve the real capture), dump_fc
// feeds the ISO-TP flow control.
fn trace_rx_arms(m Model, part string) []string {
	if !m.trace.on {
		return []string{}
	}
	mut g := []string{}
	g << '\t\t\tif rx.id == u32(0x${m.trace.cmd_id.hex()}) && rx.len == 8 && !rx.ext { // trace.cmd -> the module'
	g << '\t\t\t\top := rx.data[0]'
	g << '\t\t\t\tif op == trace.op_arm || op == trace.op_start || op == trace.op_reset {'
	g << "\t\t\t\t\tC.trace_arm() // fresh window in the exec-hook recorder"
	g << '\t\t\t\t} else if op == trace.op_stop {'
	g << '\t\t\t\t\tC.trace_freeze() // stop RECORDING until the next arm — repeated dumps are identical'
	g << '\t\t\t\t\ttr_n := C.trace_snapshot(&g_${part}_trace[0], ${m.trace.buffer_records})'
	g << '\t\t\t\t\tg_tm.load_snapshot(&g_${part}_trace[0][0], tr_n)'
	g << '\t\t\t\t}'
	g << '\t\t\t\tg_tm.on_cmd(*rx)'
	g << '\t\t\t}'
	if m.trace.dump_fc_bound {
		g << '\t\t\tif rx.id == u32(0x${m.trace.dump_fc_id.hex()}) && !rx.ext { // trace.dump_fc -> ISO-TP FC'
		g << '\t\t\t\tg_tm.on_dump_fc(C.board_now_us(), *rx)'
		g << '\t\t\t}'
	}
	return g
}

// trace_produce_drain: stream whatever the module has ready (response, then the dump), gated on
// tx_ready so a stuck bus never wedges the owner.
fn trace_produce_drain(m Model) []string {
	if !m.trace.on {
		return []string{}
	}
	mut g := []string{}
	if m.nm.on {
		g << '\t\tif !nm_up {'
		g << '\t\t\tg_tm.withhold() // asleep: one current answer after wake, no queue of stale ones'
		g << '\t\t}'
	}
	// REQ-COM-007: silent in sleep — the response stays queued in the module
	// and goes out after wake (the link does not tick while gated).
	g << '\t\tfor ${nm_gate(m)}ch.tx_ready() && g_tm.produce(t1, mut trace_txf) {'
	g << '\t\t\tch.send(trace_txf)'
	g << '\t\t}'
	return g
}

// trace_max_threads: boards/common/trace_hooks.c's MAX_THREADS — the ids the recorder can bind
const trace_max_threads = 8

// trace_manifest_timer_row: the hidden ThreadX System Timer Thread takes the id right after the
// AUTO_START app threads (trace_hooks.c assigns ids by first sight) — without this row blobly_net
// sees an unlabelled THREAD lane.
fn trace_manifest_timer_row(m Model, tid int) []string {
	if !(m.target.threadx && m.trace.on) {
		return []string{}
	}
	return ['thread,${tid},tx_system_timer,0,0'] // TX_TIMER_THREAD_PRIORITY = 0: the HIGHEST — it just runs only when a tick expires a timer
}

// manifest_ident is the identity op_ident reports for a manifest: FNV-1a (32-bit) over its ROWS —
// every line that is neither blank nor a `#` comment, each followed by a newline — and never over
// its own `ident` row (is_ident_row: the trace section's, since another section's row may be named
// `ident` — an xcore signal). Comments are left out, so a reworded section header does not make
// every manifest on a bench a stranger; the rows are what a dump's lanes are named by.
fn manifest_ident(man []string) u32 {
	mut h := u32(0x811c9dc5)
	mut in_trace := false
	for line in man {
		t := line.trim_space()
		if t.starts_with('#') {
			in_trace = is_trace_section(t)
			continue
		}
		if t == '' || (in_trace && t.starts_with('ident,')) {
			continue
		}
		for c in t.bytes() {
			h ^= u32(c)
			h *= u32(0x01000193)
		}
		h ^= u32(`\n`)
		h *= u32(0x01000193)
	}
	return h
}

// is_trace_section reports whether a `#` line opens the trace frames section, the one the
// identity row lives in.
fn is_trace_section(t string) bool {
	return t.starts_with('# trace frames')
}

// trace_ident_rows is the manifest's identity rows: the `ident` rows of its trace frames section.
fn trace_ident_rows(man []string) []string {
	mut out := []string{}
	mut in_trace := false
	for line in man {
		t := line.trim_space()
		if t.starts_with('#') {
			in_trace = is_trace_section(t)
		} else if in_trace && t.starts_with('ident,') {
			out << t
		}
	}
	return out
}

// manifest_handler_rows counts the manifest's fb.handler rows (the FB handlers, then the io
// points): how many handler ids the image can record, which op_ident reports beside the identity.
fn manifest_handler_rows(man []string) int {
	mut n := 0
	mut in_handlers := false
	for line in man {
		t := line.trim_space()
		if t.starts_with('#') {
			in_handlers = t.starts_with('# fb.handlers')
			continue
		}
		if in_handlers && t != '' {
			n++
		}
	}
	return n
}

// with_ident_row puts the manifest's identity row first in its `# trace frames` section, where a
// host that does not know the row reads it as a frame it does not use and goes on. A manifest
// with no trace section is returned unchanged: its image has no module to answer op_ident.
fn with_ident_row(man []string, ident u32) []string {
	mut out := []string{cap: man.len + 1}
	for line in man {
		out << line
		if is_trace_section(line) {
			out << 'ident,0x${ident:08x},-'
		}
	}
	return out
}

// trace_set_ident: the generated runner's call that tells its module the manifest identity.
fn trace_set_ident(m Model, recv string, indent string) string {
	return '${indent}${recv}.set_ident(u32(0x${m.trace.ident:08x}), ${m.trace.ident_handlers}) // op_ident: the manifest this image was generated with'
}

// trace_manifest_frames: the observability frame ids blobly_net decodes natively — the module
// serves cmd/rsp + the dump on record (ISO-TP when dump_fc is bound, raw records otherwise).
fn trace_manifest_frames(m Model) []string {
	if !m.trace.on {
		return []string{}
	}
	tbus := if m.trace.bus != '' { m.trace.bus } else { m.telem.bus }
	mut rows := ['# trace frames: frame,id,bus  (ident,<identity>,- = what the image answers op_ident with)']
	rows << 'cmd,0x${m.trace.cmd_id.hex()},${tbus}'
	rows << 'rsp,0x${m.trace.rsp_id.hex()},${tbus}'
	rows << 'record,0x${m.trace.record_id.hex()},${tbus}'
	if m.trace.dump_fc_bound {
		rows << 'dump_fc,0x${m.trace.dump_fc_id.hex()},${tbus}'
	}
	return rows
}

// emit_run_trace_host emits the single-core host run(ch) for a traced app: ONE loop owns the bus
// and the schedule, so the FB hook, the module's ring, and the bus side share a thread (no locks,
// single owner). The trace protocol itself is comm/trace's TraceModule — this only WIRES it: build
// the ring from config, install the platform fb_hook, route the cmd binding to on_cmd (the
// generated router match, docs/com-modules.md), drain produce, and send CpuLoad inline.
fn emit_run_trace_host(m Model, all_regs map[string][]string, telem_iface string, part string) []string {
	if m.trace.level != 'fb' {
		panic('loom2v: [trace] level "${m.trace.level}" is not generated for the host module runner — ' +
			'it captures FB records via the Loom hook (level = "fb"); thread spans are the follow-up')
	}
	mode := if m.trace.mode == 'oneshot' { '.oneshot' } else { '.ring' }
	telem_on := m.telem.on && telem_iface != ''
	mut g := []string{}
	g << ''
	g << thread_globals(['g_st_${part} Partition_${part}_state', 'g_sched_${part} loom.Scheduler',
		'g_run_ring [${m.trace.buffer_records}]trace.Record'])
	g << 'pub fn run(chp can.Channel) {'
	// ONE loop runs the handlers AND serves the bus, so it runs where the handlers are declared —
	// the same core the module reports (single_trace_core). Pinning to the trace bus's core
	// instead let the label, the manifest and the actual execution core disagree (codex #282 r2).
	g << '\tosal.pin_to_core(${single_trace_core(m)})'
	g << '\tmut ch := chp'
	g << '\tg_st_${part} = Partition_${part}_state{} // the FB field defaults'
	g << '\tmut st := &g_st_${part}'
	g << '\tmut sched := &g_sched_${part}'
	for r in all_regs[part] or { []string{} } {
		g << r
	}
	g << '\t// trace: the ring + module (comm/trace) — the platform serves the protocol, this loop'
	g << '\t// only feeds it: fb_hook records each dispatched handler, on_cmd applies routed commands,'
	g << '\t// produce yields the response + dump stream.'
	g << '\tmut tm := trace.new_module(u32(0x${m.trace.rsp_id.hex()}), u32(0x${m.trace.record_id.hex()}), ${single_trace_core(m)}, ${m.trace.dump_fc_bound},'
	g << '\t\ttrace.new_buffer(&g_run_ring[0], ${m.trace.buffer_records}, ${mode}, ${m.trace.pre_pct}))'
	g << trace_set_ident(m, 'tm', '\t')
	g << '\tmut cap := tm.capture(0, ${m.trace.budget_us}, osal.now_us())'
	g << '\tsched.set_trace_hook(trace.fb_hook, &cap)'
	g << '\ttm.arm() // record from startup, like every other runner: a flight recorder that waits'
	g << '\t// to be armed misses the boot it was installed to catch'
	if telem_on {
		g << '\tmut last_telem := u64(0)'
	}
	g << '\tmut rx := can.Frame{}'
	g << '\tmut txf := can.Frame{}'
	g << '\tfor {'
	g << '\t\tsched.run_profiled(osal.now_us)'
	g << '\t\tloom_t1 := osal.now_us()'
	g << '		// NO sched.account() here: run_profiled() accounts the pass itself (via'
	g << '		// run_profiled_excl -> account(busy, clock())). Calling it again charged the same'
	g << '		// pass twice, so every traced core reported roughly double its real load and a'
	g << '		// busy one clamped at 100% (codex #270 r2).'
	g << trace_single_serve(m, 'tm', 'loom_t1')
	if telem_on {
		g << '\t\tnow := osal.now_us()'
		// tx_ready-gated like every other send on this loop: the trace drain above can leave the
		// Tx FIFO full for a whole burst, and an ungated send() there returns false and loses the
		// frame silently. Not updating last_telem keeps it due, so the next pass retries (emb#252).
		g << '\t\tif now - last_telem >= ${m.telem.period_us} && ch.tx_ready() {'
		g << '\t\t\tlast_telem = now'
		g << '\t\t\tmut load := [8]u16{}'
		// the partition's own core slot — the one the module and the pin report
		core := single_trace_core(m)
		g << '\t\t\tload[${core}] = u16(sched.load_permille())'
		g << '\t\t\tframe := telem.encode_cpuload(load, ${core + 1})'
		g << '\t\t\tmut cf := can.Frame{'
		g << '\t\t\t\tid:  u32(0x${m.telem.id.hex()})'
		g << '\t\t\t\tlen: 8'
		g << '\t\t\t}'
		g << '\t\t\tfor j in 0 .. 8 {'
		g << '\t\t\t\tcf.data[j] = frame[j]'
		g << '\t\t\t}'
		g << '\t\t\tch.send(cf)'
		g << '\t\t}'
	}
	g << '\t\tosal.sleep_us(1000)'
	g << '\t}'
	g << '}'
	return g
}

// baremetal_trace_on: P3c-0 — the bare-metal superloop is the single-core module runner. The shape
// itself was already cleared by trace_shape_blocker; this only picks the emitter.
fn baremetal_trace_on(m Model) bool {
	return m.trace.on && m.target.on && !m.target.threadx
}

// baremetal_trace_globals: the module and its ring in __global, never run()'s frame — the module
// carries an ISO-TP link and a full-payload scratch (stack-copy-boot-hang). Zero-filled bss; the
// module is built IN PLACE by init() (baremetal_trace_init), so nothing depends on _vinit.
fn baremetal_trace_globals(m Model) []string {
	if !baremetal_trace_on(m) {
		return []string{}
	}
	mut out := ['']
	out << trace_ring_global(m)
	return [
		...out,
		'__global (',
		'\tg_tm trace.TraceModule',
		')',
		'',
		'fn trace_clock() u64 {',
		'\treturn C.board_now_us()',
		'}',
	]
}

// baremetal_trace_init: build the module in place, wire the FB capture, install the Loom hook.
// The capture is small and run() never returns, so it lives in the frame.
fn baremetal_trace_init(m Model) []string {
	if !baremetal_trace_on(m) {
		return []string{}
	}
	mode := if m.trace.mode == 'oneshot' { '.oneshot' } else { '.ring' }
	core := single_trace_core(m)
	return [
		'\t// trace (comm/trace): this loop is the module runner — fb_hook records each dispatched',
		'\t// handler, the rx router feeds on_cmd / on_dump_fc, produce() drains the response + dump.',
		'\tg_tm.init(u32(0x${m.trace.rsp_id.hex()}), u32(0x${m.trace.record_id.hex()}), ${core}, ${m.trace.dump_fc_bound},',
		'\t\ttrace.new_buffer(&g_trace_ring[0], ${m.trace.buffer_records}, ${mode}, ${m.trace.pre_pct}))',
		trace_set_ident(m, 'g_tm', '\t'),
		'\tmut cap := g_tm.capture(0, ${m.trace.budget_us}, C.board_now_us())',
		'\tsched.set_trace_hook(trace.fb_hook, &cap)',
		'\tg_tm.arm() // record from boot: the overrun a flight recorder exists for may be the first',
		'\tmut rx := can.Frame{}',
		'\tmut txf := can.Frame{}',
	]
}

// single_trace_core: the core id a single-core runner's module reports — the traced partition's
// configured core, which the manifest assigns every handler to and a TraceCmd mask selects
// (handle_cmd ignores a mask that does not name its core). Not a literal 0: that answered for the
// wrong core, or not at all, on any partition declared elsewhere.
//
// It also OWNS the range rule, so every consumer (the module, the pin, the CpuLoad slot) gets a
// core that fits all of them — the same limits the multi-core runner enforces: a TraceCmd mask is
// 16 bits (a core past 15 ignores every command), and CpuLoad packs one byte per core for cores
// 0..7 (telem.cpuload_max_cores), so with telemetry on a core past 7 has no slot.
fn single_trace_core(m Model) int {
	parts := m.part.by_part.keys()
	core := if parts.len > 0 { m.part.core_of[parts[0]] or { 0 } } else { 0 }
	if core < 0 || core > 15 {
		panic('loom2v: [trace] partition core ${core} is not addressable — a TraceCmd core mask ' +
			'is 16 bits, so every arm/stop/status/dump would be ignored. Use cores 0..15.')
	}
	if m.telem.on && core > 7 {
		panic('loom2v: [trace] partition core ${core} does not fit the CpuLoad frame — ' +
			'telem.cpuload_max_cores packs one byte per core for cores 0..7. Use cores 0..7, ' +
			'or disable [telemetry].')
	}
	return core
}

// trace_single_serve: the single-core runners' per-pass bus side (host emit_run_trace_host and
// the bare-metal superloop, which differ only in where the module lives) — the generated router
// match, then the tx_ready-gated drain so a stuck bus never wedges the loop. The match is
// id-width-exact: an extended frame that shares a numeric id is not a trace command.
fn trace_single_serve(m Model, tm string, now string) []string {
	mut g := []string{}
	// ONE command per response: a command read while the previous response is still queued would
	// overwrite it (on_cmd) or lose its own (queue_rsp refuses) — the rest wait in the socket and
	// are served next pass, after produce() has sent the pending one (codex #285 r1)
	g << '\t\tfor !${tm}.rsp_pending() && ch.recv(mut rx) {'
	g << '\t\t\tif rx.ext {'
	g << '\t\t\t\tcontinue'
	g << '\t\t\t}'
	g << '\t\t\tmatch rx.id {'
	g << '\t\t\t\tu32(0x${m.trace.cmd_id.hex()}) { ${tm}.on_cmd(rx) } // trace.cmd'
	if m.trace.dump_fc_bound {
		g << '\t\t\t\tu32(0x${m.trace.dump_fc_id.hex()}) { ${tm}.on_dump_fc(${now}, rx) } // trace.dump_fc'
	}
	g << '\t\t\t\telse {}'
	g << '\t\t\t}'
	g << '\t\t}'
	g << '\t\tfor ch.tx_ready() && ${tm}.produce(${now}, mut txf) {'
	g << '\t\t\tch.send(txf)'
	g << '\t\t}'
	return g
}

// baremetal_trace_bus: the superloop's serve step, after the dispatch.
fn baremetal_trace_bus(m Model) []string {
	if !baremetal_trace_on(m) {
		return []string{}
	}
	return trace_single_serve(m, 'g_tm', 't1')
}

// trace_fb_hooks: the FB enter/exit family on the ThreadX target — a Loom trace hook per FB
// thread that hands each dispatched handler to the exec-hook recorder (trace_fb, IRQ-safe) so FB
// bars appear inside the thread lanes. Emitted only for level = "all". Handler ids are GLOBAL
// (manifest order: partition -> fb -> handler), but each thread's scheduler indexes its OWN
// handlers 0..n — so multi-thread emits one id table per thread mapping the local idx back to
// the global id (a thread's handlers need not be contiguous in the global numbering).
// io_here: this IMAGE hosts the io thread (a satellite image never does), so only it gets the
// preemption clock run_profiled_excl subtracts — the owner declares C.io_exec_us, a satellite not.
fn trace_fb_hooks(m Model, doc toml.Doc, app_threads []string, multi bool, io_here bool) []string {
	if !(m.trace.on && m.trace.level == 'all') {
		return []string{}
	}
	mut g := ['', 'fn trace_clock() u64 {', '\treturn C.board_now_us()', '}']
	if io_here {
		// the io thread's exec counter as a clock: run_profiled_excl subtracts its delta per handler
		g << ['', 'fn io_exec_clock() u32 {', '\treturn C.io_exec_us()', '}']
	}
	if !multi {
		g << ''
		g << 'fn trace_fb_hook(ctx voidptr, idx int, start_us u64, dt_us u64) {'
		g << '\tC.trace_fb(u32(idx), start_us, u32(dt_us))'
		g << '}'
		return g
	}
	// global handler ids per thread, in manifest order
	mut hids := map[string][]int{}
	mut hid := 0
	for p in ecumodel.toml_arr(doc, 'partition') {
		pname := (p.as_map()['name'] or { toml.Any('') }).string()
		for c in m.part.by_part[pname] {
			cm := c.as_map()
			fbname := (cm['name'] or { toml.Any('') }).string()
			thr := m.part.fb_thread[fbname] or { app_threads[0] }
			for _ in (cm['handler'] or { toml.Any([]toml.Any{}) }).array() {
				hids[thr] << hid
				hid++
			}
		}
	}
	for thr in app_threads {
		// the local-idx -> global-id map as a match, NOT a const array: V const arrays need the
		// runtime's _vinit, which a freestanding image never runs — the array would read junk.
		g << ''
		g << 'fn trace_fb_hook_${thr}(ctx voidptr, idx int, start_us u64, dt_us u64) {'
		local := hids[thr] or { []int{} }
		if local.len == 0 {
			// a thread with no handler (its FBs moved to another core): nothing to map
			g << '\thid := u32(0x3fff) // no handler on this thread — the 14-bit id space top'
		} else {
			g << '\thid := match idx {'
			for li, h in local {
				g << '\t\t${li} { u32(${h}) }'
			}
			g << '\t\telse { u32(0x3fff) } // unknown local idx — the 14-bit id space top'
			g << '\t}'
		}
		g << '\tC.trace_fb(hid, start_us, u32(dt_us))'
		g << '}'
	}
	return g
}

// trace_fb_install: install the hook on the FB thread's scheduler (before its loop).
fn trace_fb_install(m Model) []string {
	if !(m.trace.on && m.trace.level == 'all') {
		return []string{}
	}
	return ['\tsched.set_trace_hook(trace_fb_hook, unsafe { nil })']
}

// trace_shape_of projects the model onto ecumodel's TraceShape — the ONE definition of which ECUs
// loom2v can generate [trace] for, shared with sysmodel's trace_generated so syscheck and loom2v
// cannot disagree. `trace_host` in gen.v is derived from this too: a condition added here reaches
// the predicate and the error message together.
fn trace_shape_of(m Model, trace_bus string) ecumodel.TraceShape {
	bridged := bridge_can_buses(m)
	tb_core := m.bus_core[trace_bus] or { 0 }
	mut clash := false // a bridge on a traced app partition's core
	for pn in m.part.by_part.keys() {
		for b in bridged {
			if (m.part.core_of[pn] or { 0 }) == (m.bus_core[b] or { 0 }) {
				clash = true
			}
		}
	}
	mut off_core := false // a bridge that is not on the trace bus's core
	for b in bridged {
		if (m.bus_core[b] or { 0 }) != tb_core {
			off_core = true
		}
	}
	return ecumodel.TraceShape{
		threadx:             m.target.threadx
		baremetal:           m.target.on && !m.target.threadx
		partition_count:     m.part.by_part.keys().len
		trace_bus_eth:       (m.bus_kind[trace_bus] or { 'can' }) == 'eth'
		has_bridge:          m.has_can_ext || m.isotp_conns.len > 0 || m.routes.len > 0
		bridge_on_trace_bus: trace_bus in com_can_buses(m)
		bridge_core_clash:   clash
		bridge_off_trace_core: off_core
		bridge_count:        bridged.len
		multi_lane:          m.part.by_part.keys().len == 2 || (bridged.len == 1
			&& m.part.by_part.keys().len == 1)
		dump_fc_bound:       m.trace.dump_fc_bound
		level:               m.trace.level
		off_telem_bus:       !m.telem.on || m.telem.bus == '' || trace_bus != m.telem.bus
		push_ms_set:         'push_ms' in m.trace.sw_keys
	}
}

// com_can_buses: every CAN bus that carries COM traffic at ALL, loop-owning or not — a same-core
// route's destination is composed and sent by the source's loop, so it never becomes a bridge of
// its own, but COM frames still go out on it. That is the set the trace bus must stay clear of:
// sharing a channel between COM and the trace handshake is the same-bus piggyback (§4.3).
fn com_can_buses(m Model) []string {
	mut set := map[string]bool{}
	for b in bridge_can_buses(m) {
		set[b] = true
	}
	for r in m.routes {
		set[r.to_bus] = true
	}
	mut names := set.keys()
	names.sort()
	return names
}

// bridge_can_buses: the CAN buses that get a bridge LOOP of their own — external signals, an
// ISO-TP endpoint, a route source, or a route destination on another core. Sorted, for stable
// use in numbering.
fn bridge_can_buses(m Model) []string {
	mut set := map[string]bool{}
	for _, si in m.sig_of {
		if si.external && (m.bus_kind[si.bus] or { 'can' }) != 'eth' {
			set[si.bus] = true
		}
	}
	for c in m.isotp_conns {
		set[c.bus] = true
	}
	for r in m.routes {
		// The SOURCE bus always gets a loop. The destination gets one of its own only when the
		// route CROSSES cores; a same-core route is composed and sent by the source loop, which
		// simply takes the destination channel as a parameter (gen_com.v). Counting it as a
		// second bridge refused a valid single-owner shape (codex #274 r2).
		set[r.from_bus] = true
		if r.crossing(m.bus_core) {
			set[r.to_bus] = true
		}
	}
	mut names := set.keys()
	names.sort()
	return names
}

fn trace_shape_blocker(m Model, trace_bus string) string {
	return ecumodel.trace_shape_blocker(trace_shape_of(m, trace_bus))
}

// io_handler_id_base is the global handler id the IO POINTS start at: one past every FB handler,
// so an io point's trace records can never be read as some handler's. No partition is named '',
// so handler_id_base walks them all and returns the total — the same count, from the one loop
// that owns this numbering (#263).
fn io_handler_id_base(m Model, doc toml.Doc) u32 {
	return handler_id_base(m, doc, '')
}

// handler_id_base returns the GLOBAL fb id of a partition's first handler — the same numbering
// emit_manifest assigns (partition -> fb -> handler, in [[partition]] declaration order), so a
// Capture's id_base makes its records resolve to the manifest rows the host already has.
fn handler_id_base(m Model, doc toml.Doc, part string) u32 {
	mut hid := u32(0)
	for p in ecumodel.toml_arr(doc, 'partition') {
		pname := (p.as_map()['name'] or { toml.Any('') }).string()
		if pname == part {
			return hid
		}
		for c in m.part.by_part[pname] {
			cm := c.as_map()
			hid += u32((cm['handler'] or { toml.Any([]toml.Any{}) }).array().len)
		}
	}
	return hid
}

// emit_run_trace_multicore emits the P3a host multi-core runner (docs/trace-multicore.md §3):
// TWO partitions on two cores, each capturing into its OWN ring, one dump owner.
//
// The owner is the app partition on the trace bus's core — NOT a separate bus thread. That is the
// whole reason this shape works with the platform as it stands: the owner's ring is then genuinely
// local (m.buf), so handle_cmd's arm/stop/dump and the status counts apply to a real producing
// ring rather than to a staging copy, and only the SATELLITE needs importing. A separate owner
// thread would make both cores remote and force the protocol's state reporting to be re-derived
// here, in generated code — exactly what docs/com-modules.md keeps in the platform.
//
// run() OWNS the satellite's ring, its buffer and capture, the import staging and the freeze cell,
// and passes them in; it then waits on both threads, so they outlive every use. They are __globals
// (trace_run_globals; the file is @[has_globals], so a host example needs no -enable-globals):
// their addresses reach `spawn`, so V3 would move a local to the heap, and the examples run with
// -gc none. run() assigns them, never a declaration, to stay clear of the _vinit trap
// (scripts/lint_vinit.sh, emb#134). Two threads touch the ring —
// the satellite writes, the owner reads under the freeze on_cmd_multicore applies — so it is one
// writer and one reader, never a shared write path.
fn emit_run_trace_multicore(m Model, doc toml.Doc, all_regs map[string][]string, telem_iface string, owner string, sat string) []string {
	if m.trace.level != 'fb' {
		panic('loom2v: [trace] level "${m.trace.level}" is not generated for the host multi-core ' +
			'runner — a polled host superloop has no preemptive thread or ISR events to capture, ' +
			'so it records FB dispatches (level = "fb")')
	}
	// Without dump_fc the dump is the RAW record stream, which streams m.buf only: it has no block
	// framing, so it cannot say which core a record came from. The satellite's window would be
	// imported and then never sent, leaving remote_due latched true forever. Multi-core needs the
	// self-describing ISO-TP block dump.
	if !m.trace.dump_fc_bound {
		panic('loom2v: [trace] on two partitions needs `dump_fc` bound — the multi-core dump ' +
			'streams one SELF-DESCRIBING block per core (ISO-TP), and the raw record stream that ' +
			'an unbound dump_fc selects carries no core identity, so the second core could never ' +
			'be read back (docs/trace-multicore.md §3)')
	}
	// CpuLoad is sent from this runner on the TRACE channel — it owns the only bus here. A
	// [telemetry] bus pointing somewhere else would be silently misrouted onto the trace bus.
	// Compare the RESOLVED trace bus: an omitted [trace].bus deliberately inherits the telemetry
	// bus, and comparing the raw empty field rejected exactly that documented arrangement.
	resolved_trace_bus := if m.trace.bus != '' { m.trace.bus } else { m.telem.bus }
	if m.telem.on && telem_iface != '' && m.telem.bus != '' && m.telem.bus != resolved_trace_bus {
		panic('loom2v: [telemetry].bus "${m.telem.bus}" differs from the trace bus ' +
			'"${resolved_trace_bus}", but the multi-core trace runner owns only the trace channel ' +
			'and would send CpuLoad there — put both on one bus, or drop [telemetry]')
	}
	// The multicore coherence contract is the flight recorder's: a TRIGGER on either core
	// freezes both. A oneshot COMPLETING is not a trigger — it stops its own core silently,
	// and no rule says whose completion should freeze whom — so a "coherent" two-core oneshot
	// has no defined owner and the windows drift apart at different handler rates (codex #271
	// r9). Reject it rather than generate a shape whose central promise cannot hold.
	if m.trace.mode == 'oneshot' {
		panic('loom2v: [trace] mode = "oneshot" is not generated for the multicore host runner — ' +
			'the system-wide freeze contract is trigger-based (a oneshot completing freezes only ' +
			'itself, so the two windows cannot be kept coherent) — use mode = "ring"')
	}
	mode := '.ring'
	cap := m.trace.buffer_records
	sat_core := m.part.core_of[sat] or { 0 }
	owner_core := m.part.core_of[owner] or { 0 }
	// produce() streams the LOCAL window before the imported one, so the owner's core must be the
	// lower id for the dump to arrive in ascending core order as the protocol specifies. The
	// owner is fixed by the trace bus's core, so this is a real (if narrow) config restriction —
	// state it rather than emit a stream whose block order contradicts the documented contract.
	if owner_core > sat_core {
		panic('loom2v: the trace bus is on core ${owner_core}, which makes it the dump owner, but ' +
			'the satellite sits on the lower core ${sat_core} — the owner streams its own window ' +
			'first, so the blocks would arrive in descending core order. Put the trace bus on the ' +
			'lower-numbered core (docs/trace-multicore.md §3)')
	}
	telem_on := m.telem.on && telem_iface != ''
	// Each core publishes its load to osal.scratch_set(core, ...) — 16 slots is the platform's.
	// A core id past them would not collide with anything, it would just be silently dropped by
	// scratch_set's bounds check and report a permanent zero load in the telemetry frame, with
	// nothing saying why. And with telemetry ON the ceiling is LOWER: the CpuLoad frame packs
	// one byte per core (telem.cpuload_max_cores = 8), so a core past 7 indexes the generated
	// [8]u16 load array out of bounds. Refuse both at generation instead.
	if owner_core >= 16 || sat_core >= 16 {
		panic('loom2v: [[partition]] core ${owner_core}/${sat_core} is outside the osal scratch ' +
			'area (16 slots, one per core for load telemetry) — scratch_set would silently drop ' +
			'that core\'s load and the telemetry frame would read 0 forever. Use cores 0..15.')
	}
	if telem_on && (owner_core >= 8 || sat_core >= 8) {
		panic('loom2v: [[partition]] core ${owner_core}/${sat_core} does not fit the CpuLoad ' +
			'frame — telem.cpuload_max_cores packs one byte per core for cores 0..7, and the ' +
			'generated load array is indexed by core id. Use cores 0..7, or disable [telemetry].')
	}
	mut g := []string{}

	// --- the satellite partition: its own ring, no bus ---
	g << ''
	g << '// The satellite core: it pushes FB records into the ring run() handed it, and never'
	g << '// touches the bus. The owner reads that ring only while it is frozen.'
	g << thread_globals(['g_st_${sat} Partition_${sat}_state', 'g_sched_${sat} loom.Scheduler'])
	g << 'pub fn partition_${sat}(cap_ptr &trace.Capture) {'
	g << '	osal.pin_to_core(${sat_core})'
	g << '	g_st_${sat} = Partition_${sat}_state{} // the FB field defaults'
	g << '	mut st := &g_st_${sat}'
	g << '	mut sched := &g_sched_${sat}'
	for r in all_regs[sat] or { []string{} } {
		g << r
	}
	g << '	sched.set_trace_hook(trace.fb_hook, voidptr(cap_ptr))'
	g << '	for {'
	g << '		sched.run_profiled(osal.now_us)'
	g << '		// NO sched.account() here: run_profiled() accounts the pass itself (via'
	g << '		// run_profiled_excl -> account(busy, clock())). Calling it again charged the same'
	g << '		// pass twice, so every traced core reported roughly double its real load and a'
	g << '		// busy one clamped at 100% (codex #270 r2).'
	g << '		osal.scratch_set(${sat_core}, u64(sched.load_permille()))'
	g << '		osal.sleep_us(1000)'
	g << '	}'
	g << '}'

	// --- the owner partition: its own handlers, its own ring, and the bus ---
	g << ''
	g << '// The dump owner: an ordinary app partition that also owns the trace bus. Its ring is'
	g << '// the module\'s OWN buffer, so commands and status apply to a real producing ring.'
	g << thread_globals(['g_st_${owner} Partition_${owner}_state', 'g_sched_${owner} loom.Scheduler',
		'g_owner_ring [${cap}]trace.Record'])
	g << 'pub fn partition_${owner}(chp can.Channel, sat_buf &trace.TraceBuffer, import_buf &trace.Record, origin_us u64, freeze &trace.FreezeSync) {'
	g << '	osal.pin_to_core(${owner_core})'
	g << '	mut ch := chp'
	g << '	mut sat := unsafe { sat_buf }'
	g << '	g_st_${owner} = Partition_${owner}_state{} // the FB field defaults'
	g << '	mut st := &g_st_${owner}'
	g << '	mut sched := &g_sched_${owner}'
	for r in all_regs[owner] or { []string{} } {
		g << r
	}
	g << '	mut tm := trace.new_module(u32(0x${m.trace.rsp_id.hex()}), u32(0x${m.trace.record_id.hex()}), ${owner_core}, ${m.trace.dump_fc_bound},'
	g << '		trace.new_buffer(&g_owner_ring[0], ${cap}, ${mode}, ${m.trace.pre_pct}))'
	g << trace_set_ident(m, 'tm', '\t')
	// ONE origin for both cores, taken in run() before either thread starts. Sampling it inside
	// each thread instead made every record relative to a different zero, so the two lanes were
	// skewed by the nondeterministic thread-start delay — and nothing reported it, because
	// load_remote_buffer emits no core-offset record when the clock is shared, which it is.
	g << '	mut cap := tm.capture(${handler_id_base(m, doc, owner)}, ${m.trace.budget_us}, origin_us)'
	g << '	unsafe {'
	g << '		cap.freeze = freeze // share the cross-core freeze cell with the satellite'
	g << '	}'
	g << '	tm.set_freeze(freeze) // ...and with the module, which starts a new generation on arm/start/reset'
	g << '	sched.set_trace_hook(trace.fb_hook, &cap)'
	g << '	// both rings record from startup, like the satellite\'s below — a flight recorder that'
	g << '	// waits for a host to arm it has nothing to say about the boot it was installed to watch.'
	g << '	tm.arm()'
	if telem_on {
		g << '	mut last_telem := u64(0)'
	}
	g << '	mut rx := can.Frame{}'
	g << '	mut txf := can.Frame{}'
	g << '	for {'
	g << '		sched.run_profiled(osal.now_us)'
	g << '		loom_t1 := osal.now_us()'
	g << '		// NO sched.account() here: run_profiled() accounts the pass itself (via'
	g << '		// run_profiled_excl -> account(busy, clock())). Calling it again charged the same'
	g << '		// pass twice, so every traced core reported roughly double its real load and a'
	g << '		// busy one clamped at 100% (codex #270 r2).'
	g << '		osal.scratch_set(${owner_core}, u64(sched.load_permille()))'
	// one command per response: a second command read while the first one's response is still
	// queued would find nowhere to put its own (queue_rsp refuses) — the rest wait in the socket
	g << '		for !tm.rsp_pending() && ch.recv(mut rx) {'
	g << '			match rx.id {'
	g << '				u32(0x${m.trace.cmd_id.hex()}) { // trace.cmd — applied to BOTH cores;'
	g << '				// an arm/start/reset starts a new freeze generation (set_freeze above) and'
	g << '				// POSTS the satellite\'s restart — its own hook performs it (#273).'
	g << '					tm.on_cmd_multicore(rx, mut sat, ${sat_core}, import_buf, ${cap + 1}, osal.now_us)'
	g << '				}'
	if m.trace.dump_fc_bound {
		g << '				u32(0x${m.trace.dump_fc_id.hex()}) { tm.on_dump_fc(loom_t1, rx) } // trace.dump_fc'
	}
	g << '				else {}'
	g << '			}'
	g << '		}'
	g << '		for ch.tx_ready() && tm.produce(loom_t1, mut txf) {'
	g << '			ch.send(txf)'
	g << '		}'
	if telem_on {
		g << '		now := osal.now_us()'
		g << '		if now - last_telem >= ${m.telem.period_us} && ch.tx_ready() {'
		g << '			last_telem = now'
		// encode_cpuload indexes by the REAL core id, so a config with the owner on core 1 and
		// the satellite on core 0 would report the two loads swapped if these were hardcoded 0/1.
		ncores := if owner_core > sat_core { owner_core + 1 } else { sat_core + 1 }
		g << '			mut load := [8]u16{}'
		g << '			load[${owner_core}] = u16(osal.scratch_get(${owner_core}))'
		g << '			load[${sat_core}] = u16(osal.scratch_get(${sat_core}))'
		g << '			frame := telem.encode_cpuload(load, ${ncores})'
		g << '			mut cf := can.Frame{'
		g << '				id:  u32(0x${m.telem.id.hex()})'
		g << '				len: 8'
		g << '			}'
		g << '			for j in 0 .. 8 {'
		g << '				cf.data[j] = frame[j]'
		g << '			}'
		g << '			ch.send(cf)'
		g << '		}'
	}
	g << '		osal.sleep_us(1000)'
	g << '	}'
	g << '}'

	// --- run(): own the shared ring, then spawn both cores ---
	g << ''
	g << trace_run_globals(m)
	g << 'pub fn run(chp can.Channel) {'
	g << '	g_sat_buf = trace.new_buffer(&g_sat_ring[0], ${cap}, ${mode}, ${m.trace.pre_pct})'
	g << '	g_sat_buf.start()'
	g << '	// one capture origin for BOTH cores: a per-thread origin would skew the two lanes by'
	g << '	// the thread-start delay, invisibly (a shared clock emits no core-offset record).'
	g << '	trace_origin := osal.now_us()'
	g << '	// the system-wide freeze (docs/trace-multicore.md §3). Both captures point at it, so'
	g << '	// whichever ring trips its budget raises it and the peer observes it inside its capture'
	g << '	// hook — within one handler of the event. Generation-aware (#273): a raise counts only'
	g << '	// for the window it was made in, and the satellite restarts its own ring on a re-arm.'
	g << '	// the satellite restarts its own ring when the owner posts a re-arm (#273)'
	g << '	g_sat_cap = trace.satellite_capture(unsafe { &g_sat_buf }, trace_origin, ${handler_id_base(m, doc, sat)}, ${m.trace.budget_us},'
	g << '		unsafe { &g_trace_freeze })'
	g << '	t_${sat} := spawn partition_${sat}(unsafe { &g_sat_cap })'
	g << '	t_${owner} := spawn partition_${owner}(chp, unsafe { &g_sat_buf }, unsafe { &g_import_ring[0] }, trace_origin,'
	g << '		unsafe { &g_trace_freeze })'
	g << '	t_${sat}.wait()'
	g << '	t_${owner}.wait()'
	g << '}'
	return g
}

// TraceHostCtx carries the bridge-owner wiring through the emitters that must agree about it: the
// bridge partition (which gains the trace bus and the module), the trace bus itself (a run()
// parameter with NO partition of its own — the owner drains it) and the satellite app partition.
// An empty owner_bus means this ECU is not the P3b shape and every use below is inert.
struct TraceHostCtx {
	owner_bus string
	trace_bus string
	sat       string
	sat_core  int
	// Telemetry rides the OWNER'S OWN LOOP in this shape (trace_bridge_telem), not the separate
	// partition_telem thread: that thread is pinned to the owner's core, and an encode+send
	// preempting a drain is charged to the bridge's THREAD span by wall time — enough to trip
	// budget_us and freeze both rings for work the COM drain never did (codex #274 r2). Same
	// choice the P3a owner makes. `telem_chan` is the owner's variable for the telemetry bus.
	telem_slots []int   // slot -> core, exactly emit_partition_telem's mapping
	telem_chan  string  // 'trace_ch' or 'ch'; '' when telemetry is off
}

fn (c TraceHostCtx) on() bool {
	return c.owner_bus != ''
}

// --- P3b: the host bridge-owner runner ---------------------------------------------------------
//
// The COM bridge partition owns the trace bus AND the TraceModule; the single app partition is the
// satellite whose ring is imported on dump. It is the multicore owner with different work in its
// loop: the owner dispatches a COM drain rather than FB handlers, so its lane comes from
// trace.thread_hook (note_thread) instead of fb_hook — the whole point of P3b, since fb_hook never
// fires for a bridge and its lane would be empty (docs/trace-multicore.md §4.1).
//
// Which shapes reach here is ecumodel.trace_shape_blocker's answer, not a second opinion.

// trace_owner_bus names the bridge bus that owns the module in this shape, or '' when the ECU is
// not the bridge-owner shape at all.
fn trace_owner_bus(m Model, trace_bus string) string {
	if !m.trace.on || trace_shape_blocker(m, trace_bus) != '' {
		return ''
	}
	buses := bridge_can_buses(m)
	if buses.len != 1 {
		return '' // no bridge (the app-partition runners) — or refused above
	}
	return buses[0]
}

// host_comm_tid is the manifest thread id of a host bridge's comm_<bb> lane — the id_base the
// owner's capture stamps into its thread records, so the dump resolves to the row emit_manifest
// wrote. MIRRORS that numbering for the shapes that reach the bridge-owner runner (never ThreadX,
// so no comm / io / eth / kernel-timer rows precede the bridges; exactly one bridge bus): app
// threads from 1, then the bridges. The HOST io row is written AFTER the bridge rows, so it does
// not shift this one — trace_bridge_ids_test pins that against emit_manifest.
fn host_comm_tid(m Model) int {
	mut nthr := 0
	for pn, thrs in m.part.threads_of {
		if !m.part.external[pn] {
			nthr += thrs.len
		}
	}
	return nthr + 1
}

// validate_trace_bridge_owner: the two config keys this runner cannot honour. Both other host
// runners reject exactly this rather than degrade in silence, which is the whole point of #191:
// a config either gets the trace it asked for, or an error naming what tripped.
fn validate_trace_bridge_owner(m Model, tctx TraceHostCtx) {
	owner_core := m.bus_core[tctx.trace_bus] or { 0 }
	// A TraceCmd's core_mask is 16 bits and Cmd.targets() answers false past core 15, so a lane
	// on a higher core could never be stopped, statused or dumped — it would record forever and
	// answer nothing. (Telemetry narrows this further, to the CpuLoad frame's 8; that guard
	// lives with the frame it is about.)
	if owner_core >= 16 || tctx.sat_core >= 16 {
		panic('loom2v: [[partition]]/[bus] core ${owner_core}/${tctx.sat_core} cannot be addressed ' +
			'by a TraceCmd — its core_mask is 16 bits, so a lane above core 15 never answers a ' +
			'stop, status or dump. Use cores 0..15.')
	}
	// produce() streams the owner's own block before the imported one, and the protocol says
	// ascending core order (docs/telemetry.md §"one command, all selected cores"). The P3a
	// emitter refuses the same inversion; here the owner is the BRIDGE, so its bus is what has
	// to sit on the lower core.
	if owner_core > tctx.sat_core {
		panic('loom2v: [trace] bus "${tctx.trace_bus}" is on core ${owner_core}, above the traced ' +
			'partition\'s core ${tctx.sat_core} — the owner streams its own block first, so the ' +
			'dump would arrive in descending core order. Put the trace bus on the lower core.')
	}
	if m.telem.on && (m.bus_kind[m.telem.bus] or { 'can' }) != 'eth' {
		// The CpuLoad frame packs one byte per core (telem.cpuload_max_cores = 8) and the
		// generated load array is indexed by core id.
		if owner_core >= 8 || tctx.sat_core >= 8 {
			panic('loom2v: [[partition]]/[bus] core ${owner_core}/${tctx.sat_core} does not fit the ' +
				'CpuLoad frame — it packs one byte per core for cores 0..7 — use cores 0..7 or ' +
				'disable [telemetry]')
		}
		// The owner sends telemetry from its OWN loop, so it must hold that bus's channel: its
		// COM bus or the trace bus. A third bus would need the separate partition_telem thread
		// back, pinned to this core, whose preemption is charged to the traced drain span.
		if m.telem.bus !in [tctx.trace_bus, tctx.owner_bus] {
			panic('loom2v: [telemetry] bus "${m.telem.bus}" is neither the trace bus nor the COM ' +
				'bridge\'s bus — the bridge-owner runner sends CpuLoad from its own loop (a ' +
				'separate telemetry thread on its core would be charged to the traced drain ' +
				'span), so put telemetry on one of the two buses it owns')
		}
	}
	if m.trace.mode != 'ring' {
		panic('loom2v: [trace] mode = "${m.trace.mode}" is not generated for the bridge-owner ' +
			'runner — the owner and satellite rings are flight recorders frozen by a trigger or ' +
			'a host stop (a completing oneshot freezes only itself, so the two lanes could not ' +
			'be kept coherent) — use mode = "ring"')
	}
	// The levels are CAPTURE FILTERS (docs/telemetry.md), and this runner's two lanes are of
	// two kinds by construction: the satellite's FB spans and the bridge's THREAD spans. "fb"
	// would exclude the very lane the shape exists to produce, while the generator installs
	// thread_hook regardless — the record kind would be spent on a ring that asked not to have
	// it. Only the level that describes both lanes is honoured.
	if m.trace.level != 'thread+fb' {
		panic('loom2v: [trace] level = "${m.trace.level}" is not generated for the bridge-owner ' +
			'runner — its two lanes are the app partition\'s FB spans and the bridge\'s own ' +
			'THREAD drain spans, so "fb" would exclude the lane this shape exists to record ' +
			'(and a polled host loop has no ISRs) — use level = "thread+fb"')
	}
}

// trace_bridge_params: the owner partition's extra parameters — the trace bus channel it serves,
// the satellite's ring + import staging, the shared capture origin and the freeze cell. Appended
// to the bridge's own COM signature, so run() hands it both buses.
fn trace_bridge_params() string {
	return ', trace_chp can.Channel, sat_buf &trace.TraceBuffer, import_buf &trace.Record, origin_us u64, freeze &trace.FreezeSync'
}

// trace_bridge_preamble: the owner's ring, module and capture, built once before its loop.
fn trace_bridge_preamble(m Model, tctx TraceHostCtx) []string {
	cap := m.trace.buffer_records
	// The owner's core is the RESOLVED trace bus's core (tctx), not m.trace.bus — an omitted
	// [trace].bus inherits the telemetry bus, and the raw key would miss the map and read 0,
	// pinning the loop to one core while every core mask, TraceRsp and block header claimed
	// another.
	owner_core := m.bus_core[tctx.trace_bus] or { 0 }
	mut g := []string{}
	g << '\tmut sat := unsafe { sat_buf }'
	g << '\tmut tm := trace.new_module(u32(0x${m.trace.rsp_id.hex()}), u32(0x${m.trace.record_id.hex()}), ${owner_core}, ${m.trace.dump_fc_bound},'
	g << '\t\ttrace.new_buffer(&g_bridge_trace_ring[0], ${cap}, .ring, ${m.trace.pre_pct}))'
	g << trace_set_ident(m, 'tm', '\t')
	// The bridge's lane id is its manifest comm_<bb> row (host_comm_tid) — note_thread stamps
	// id_base directly, where an FB capture adds the handler index to it.
	g << '\tmut cap := tm.capture(${host_comm_tid(m)}, ${m.trace.budget_us}, origin_us)'
	g << '\tunsafe {'
	g << '\t\tcap.freeze = freeze // the system-wide freeze: this lane trips it, and honours it'
	g << '\t}'
	g << '\ttm.set_freeze(freeze) // ...and the module starts a new generation on arm/start/reset'
	// thread_hook, not fb_hook: every dispatch of this loop is the same entity (the bridge), so
	// the record is a THREAD span carrying id_base, not an FB record indexed by handler.
	g << '\tsched.set_trace_hook(trace.thread_hook, &cap)'
	g << '\ttm.arm() // both rings record from startup — a recorder that waits to be armed has'
	g << '\t// nothing to say about the boot it was installed to watch'
	g << '\tmut trace_rx := can.Frame{}'
	g << '\tmut trace_txf := can.Frame{}'
	if tctx.telem_chan != '' {
		g << '\tmut last_telem := u64(0)'
	}
	return g
}

// trace_bridge_telem: the CpuLoad tick, emitted INSIDE the owner's loop. Per-core sums come from
// the same slot->core mapping partition_telem would have used, so the frame is identical; what
// changes is that no separate thread on this core can preempt a traced drain span.
fn trace_bridge_telem(m Model, tctx TraceHostCtx) []string {
	if tctx.telem_chan == '' {
		return []string{}
	}
	mut ncores := 0
	for sc in tctx.telem_slots {
		if sc + 1 > ncores {
			ncores = sc + 1
		}
	}
	ch := tctx.telem_chan
	mut g := []string{}
	g << '\t\tif loom_t1 - last_telem >= ${m.telem.period_us} && ${ch}.tx_ready() {'
	g << '\t\t\tlast_telem = loom_t1'
	g << '\t\t\tmut load := [8]u16{}'
	for cc in 0 .. ncores {
		mut terms := []string{}
		for slot, sc in tctx.telem_slots {
			if sc == cc {
				terms << 'u16(osal.scratch_get(${slot}))'
			}
		}
		if terms.len > 0 {
			g << '\t\t\tload[${cc}] = ${terms.join(' + ')}'
		}
	}
	g << '\t\t\tframe := telem.encode_cpuload(load, ${ncores})'
	g << '\t\t\tmut cf := can.Frame{'
	g << '\t\t\t\tid:  u32(0x${m.telem.id.hex()})'
	g << '\t\t\t\tlen: 8'
	g << '\t\t\t}'
	g << '\t\t\tfor j in 0 .. 8 {'
	g << '\t\t\t\tcf.data[j] = frame[j]'
	g << '\t\t\t}'
	g << '\t\t\t${ch}.send(cf)'
	g << '\t\t}'
	return g
}

// trace_bridge_loop_body: the owner's trace half, after its COM dispatch — serve the command on
// the TRACE channel (never the COM one; the two buses are distinct in this shape) and drain
// whatever the module has ready.
fn trace_bridge_loop_body(m Model, tctx TraceHostCtx) []string {
	cap := m.trace.buffer_records
	sat_core := tctx.sat_core
	mut g := []string{}
	g << '\t\tfor !tm.rsp_pending() && trace_ch.recv(mut trace_rx) { // one command per response'
	g << '\t\t\tmatch trace_rx.id {'
	g << '\t\t\t\tu32(0x${m.trace.cmd_id.hex()}) { // trace.cmd — the owner lane AND the satellite'
	g << '\t\t\t\t\ttm.on_cmd_multicore(trace_rx, mut sat, ${sat_core}, import_buf, ${cap + 1}, osal.now_us)'
	g << '\t\t\t\t}'
	if m.trace.dump_fc_bound {
		g << '\t\t\t\tu32(0x${m.trace.dump_fc_id.hex()}) { tm.on_dump_fc(loom_t1, trace_rx) } // ISO-TP FC'
	}
	g << '\t\t\t\telse {}'
	g << '\t\t\t}'
	g << '\t\t}'
	g << '\t\tfor trace_ch.tx_ready() && tm.produce(loom_t1, mut trace_txf) {'
	g << '\t\t\ttrace_ch.send(trace_txf)'
	g << '\t\t}'
	g << trace_bridge_telem(m, tctx)
	return g
}

// trace_sat_preamble: the satellite app partition's half — it receives its Capture through the
// `arg voidptr` the plain host partition signature already carries, and records FB spans into the
// ring run() gave it. Its loop dispatches profiled (trace_sat_dispatch).
fn trace_sat_preamble() []string {
	return [
		// `arg` IS the Capture pointer run() passed — the hook takes a voidptr, so it goes
		// straight through; casting it to a typed pointer first buys nothing and V reads
		// `&trace.Capture(arg)` as the address of a conversion.
		'\tsched.set_trace_hook(trace.fb_hook, arg)',
	]
}

// trace_profiled_dispatch: run_profiled replaces run + account wherever a lane is traced — it
// calls the hook per dispatch AND accounts the pass itself (a second sched.account() charged
// every pass twice, emb#270 r2).
fn trace_profiled_dispatch(needs_now bool) []string {
	mut g := ['\t\tsched.run_profiled(osal.now_us)']
	if needs_now {
		// only the OWNER reads it afterwards (produce / on_dump_fc); emitting it in a satellite
		// loop that has nothing after the dispatch is an unused variable.
		g << '\t\tloom_t1 := osal.now_us()'
	}
	return g
}

// trace_run_setup: what run() builds before spawning either lane — one capture origin for BOTH
// (a per-thread origin skews the lanes by the thread-start delay, invisibly), the satellite's
// ring and capture, the import staging (+1 for the core-offset record load_remote_buffer may
// prepend) and the shared freeze cell.
fn trace_run_setup(m Model, sat string, doc toml.Doc) []string {
	cap := m.trace.buffer_records
	return [
		'\ttrace_origin := osal.now_us()',
		'\tg_sat_buf = trace.new_buffer(&g_sat_ring[0], ${cap}, .ring, ${m.trace.pre_pct})',
		'\tg_sat_buf.start()',
		'\t// the satellite restarts its own ring when the owner posts a re-arm (#273)',
		'\tg_sat_cap = trace.satellite_capture(unsafe { &g_sat_buf }, trace_origin, ${handler_id_base(m, doc, sat)}, ${m.trace.budget_us},',
		'\t\tunsafe { &g_trace_freeze })',
	]
}

// trace_run_globals: what run() keeps for both lanes while it waits on them — the satellite's ring,
// its buffer and capture, the staging for the imported window (+1 for the core-offset record
// load_remote_buffer may prepend) and the generation-aware freeze cell (#273) both captures point
// at (thread_globals).
fn trace_run_globals(m Model) []string {
	cap := m.trace.buffer_records
	return thread_globals(['g_sat_ring [${cap}]trace.Record', 'g_sat_buf trace.TraceBuffer',
		'g_sat_cap trace.Capture', 'g_import_ring [${cap + 1}]trace.Record',
		'g_trace_freeze trace.FreezeSync'])
}

// trace_bridge_spawn_args: what run() hands the owner beyond its own COM channels.
fn trace_bridge_spawn_args(trace_bus string) string {
	return ', ${snake(trace_bus)}, unsafe { &g_sat_buf }, unsafe { &g_import_ring[0] }, trace_origin, unsafe { &g_trace_freeze }'
}
