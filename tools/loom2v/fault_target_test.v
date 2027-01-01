module main

// @verifies REQ-DIAG-012 REQ-DIAG-047 REQ-NVM-015
import os
import comm.fault
import comm.uds
import tools.sysmodel

// Faults on a ThreadX target (docs/diagnostics.md §3.3): the fault memory on the comm thread, each
// fault-owning FB's report and control cells on the byte IOC, the operation cycle from NM (D3) or
// the power cycle — and what stays refused. Runs the real generator on testdata/threadx_node with
// its FBs on one thread and a connection and faults appended (a refusal is a panic, which cannot be
// caught in-process).

const fixture_dir = os.join_path(@DIR, 'testdata', 'threadx_node')

const ft_conn = '
[isotp]
bus           = "can0"
rx_id         = 0x7B0
tx_id         = 0x7B8
functional_id = 0x7DF
'

const ft_fault = '
[[fault]]
name     = "LoadImplausible"
dtc      = 0xC40100
from     = "LoadSlow.on_100ms"
debounce = { kind = "counter", fail = 3, pass = 3 }

[nvm]
min_write_ms = 1000
'

const ft_bin = sysmodel.tool_binary('loom2v') or { panic(err) }

fn ft_loom2v() string {
	return ft_bin
}

// one_thread: the fixture with every FB on its first thread — faults in a multi-thread partition
// are not generated yet (the refusal is the host's too).
fn one_thread(src string) string {
	mut s := src
	for t in ['load_mid', 'ctrl_slow'] {
		at := s.index('  [[partition.thread]]\n  name     = "${t}"') or { panic('no thread ${t}') }
		end := s.index_after('\n\n', at) or { panic('no end of thread ${t}') }
		s = s[..at] + s[end + 2..]
		s = s.replace('thread    = "${t}"', 'thread    = "load_fast"')
	}
	return s
}

// ft_generate runs loom2v on the one-thread fixture with `edit` applied and `extra` appended;
// returns the exit code, the output, the glue and gen/loom_build.mk.
fn ft_generate(name string, edit fn (string) string, extra string) (int, string, string, string) {
	tmp := os.join_path(os.temp_dir(), 'fault_target_${name}_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	ex := fixture_dir
	os.mkdir_all(tmp) or { panic(err) }
	ecu := os.join_path(tmp, 'ecu.toml')
	src := os.read_file(os.join_path(ex, 'ecu.toml')) or { panic(err) }
	os.write_file(ecu, edit(one_thread(src)) + extra) or { panic(err) }
	dbc := os.join_path(tmp, 'bus.dbc')
	os.cp(os.join_path(ex, 'bus.dbc'), dbc) or { panic(err) }
	glue := os.join_path(tmp, 'gen.v')
	r := os.exec([ft_loom2v(), ecu, dbc, os.join_path(tmp, 'sig.v'), os.join_path(tmp, 'ports.v'),
		glue, os.join_path(tmp, 'manifest.csv')])
	return r.exit_code, r.output, os.read_file(glue) or { '' }, os.read_file(os.join_path(tmp,
		'loom_build.mk')) or { '' }
}

fn same(src string) string {
	return src
}

// in_order asserts every step appears in `glue`, each after the one before it
fn in_order(glue string, steps []string) {
	mut at := -1
	for step in steps {
		i := glue[at + 1..].index(step) or {
			assert false, 'step "${step}" missing or out of order (after offset ${at})'
			return
		}
		at = at + 1 + i
	}
}

fn test_the_comm_thread_owns_the_fault_memory_and_nm_moves_its_cycle() {
	code, out, glue, mk := ft_generate('nm', same, ft_conn + ft_fault)
	assert code == 0, out
	// the FB side: debounce after the handler, the cells on the byte IOC (no osal on a target)
	in_order(glue, [
		'fdeb_load_slow [1]fault.Debounce',
		'fctl_load_slow fault.Control',
		'frep_load_slow fault.Reports',
		'loom.app_call(app_app_load_slow_on_100ms)',
		'C.ioc_pub(', // the handler's outputs (Workload) BEFORE its fault report: a snapshot taken on
		// reading the report sees this dispatch's outputs, not the previous one's
		'fault_now := C.board_now_us()',
		'C.iocb_get(1, &st.fctl_load_slow)',
		'st.fdeb_load_slow[0].apply(st.fctl_load_slow.gen[0], st.fctl_load_slow.held[0])',
		'st.fdeb_load_slow[0].step(outp.fault.load_implausible, fault_now, true)',
		'C.iocb_pub(0, &st.frep_load_slow)',
	])
	assert !glue.contains('fault_rep_load_slow_ch'), 'a target FB published through osal'
	// the debouncer is configured when the FB thread starts
	in_order(glue, ['pub fn run() {', 'g_st_app = Partition_app_state{}', 'mut st := &g_st_app', 'st.fdeb_load_slow[0] = fault.Debounce{',
		'fail_thr: 3', 'for {'])
	// the comm thread: the memory in bss, configured after the connection, consumed at the pass
	// top (before the drain serves a request), its cycle moved by NM after the NM tick
	in_order(glue, [
		'g_fmem fault.Memory',
		'g_fcycle_on bool',
		'g_frep_load_slow fault.Reports',
		'g_fctl_load_slow fault.Control',
		'fn comm_thread_entry(',
		'g_diag.init(',
		'g_fmem.slots[0].dtc = u32(0xc40100) // LoadImplausible',
		'g_fmem.slots[0].confirm = u8(1)',
		'g_fmem.n = 1',
		'g_fmem.init()',
		'g_diag.server.faults = g_fmem.uds_ops()',
		// NM may start awake: the cycle begins before the loop's first consume (codex on #350 r3)
		'g_fcycle_on = g_nm.awake()',
		'g_fmem.cycle_start()',
		'for {',
		'g_diag.housekeep(',
		'C.iocb_get(0, &g_frep_load_slow)',
		'g_fmem.consume(0, g_frep_load_slow.r[0])',
		'g_fctl_load_slow.gen[0] = g_fmem.control_gen(0)',
		'g_fctl_load_slow.held[0] = g_fmem.control_held(0)', // a held generation, beside it (#364)
		'C.iocb_pub(1, &g_fctl_load_slow)',
		'for ch.recv(mut rx) {',
		'g_diag.serve()',
		'g_nm.produce(t1, ch.tx_ready(), mut nm_txf)',
		'if g_nm.awake() != g_fcycle_on {',
		'g_fmem.cycle_start()',
		// the falling edge consumes what the FBs reported since the pass top before ending it
		'} else {',
		'C.iocb_get(0, &g_frep_load_slow)',
		'g_fmem.consume(0, g_frep_load_slow.r[0])',
		'g_fmem.cycle_end()',
		'nm_up := g_nm.awake()',
	])
	assert !glue.contains('g_fmem.cycle_start() // [fault_memory] cycle = "power"')
	// both cells' arenas exist before any thread runs
	in_order(glue, ['fn tx_application_define(', 'C.iocb_cfg(0, u16(sizeof(fault.Reports)))',
		'C.iocb_cfg(1, u16(sizeof(fault.Control)))', 'C._tx_initialize_kernel_enter()'])
	assert glue.contains('fn C.iocb_get(i32, voidptr)')
	// the image links the byte IOC
	assert mk.contains('LOOM_FAULT_SRCS = $(REPO)/boards/common/iocb.c'), mk
}

// a server table may list what the fault memory serves on the target — it performs it now
fn test_the_target_serves_0x14_0x19_0x85_from_its_table() {
	table := '
[uds.services]
"0x10" = {}
"0x14" = {}
"0x19" = {}
"0x22" = {}
"0x3E" = {}
"0x85" = {}
'
	code, out, glue, _ := ft_generate('table', same, ft_conn + ft_fault + table)
	assert code == 0, out
	assert glue.contains('g_diag.server.services[1] = uds.Service{sid: 0x14}')
	assert glue.contains('g_diag.server.services[2] = uds.Service{sid: 0x19}')
	assert glue.contains('g_diag.server.services[5] = uds.Service{sid: 0x85}')
	// without a fault memory the same table is refused, as on the host
	c2, o2, _, _ := ft_generate('table_nofault', same, ft_conn + table)
	assert c2 != 0
	assert o2.contains('0x14: this build cannot perform it — the node has no fault memory'), o2
	// and a table that hides the faults a node declares is refused too
	c3, o3, _, _ := ft_generate('table_unread', same, ft_conn + ft_fault + table.replace('"0x19" = {}\n', ''))
	assert c3 != 0
	assert o3.contains('[uds] services leaves out 0x19 — nothing could read the faults'), o3
}

// a node with no NM states its cycle: the power cycle begins with the comm thread
fn test_the_power_cycle_begins_with_the_comm_thread() {
	no_nm := fn (src string) string {
		at := src.index('[nm]') or { panic('no [nm]') }
		end := src.index_after('\n\n', at) or { panic('no end of [nm]') }
		return src[..at] + src[end + 2..]
	}
	code, out, glue, _ := ft_generate('power', no_nm, ft_conn + ft_fault +
		'\n[fault_memory]\ncycle = "power"\n')
	assert code == 0, out
	in_order(glue, ['g_fmem.init()', 'g_diag.server.faults = g_fmem.uds_ops()',
		'g_fmem.cycle_start() // [fault_memory] cycle = "power"', 'for {'])
	assert !glue.contains('g_fcycle_on')
	assert !glue.contains('g_fmem.cycle_end()')
	// and with neither NM nor a declared cycle, nothing would ever start one
	c2, o2, _, _ := ft_generate('nocycle', no_nm, ft_conn + ft_fault)
	assert c2 != 0
	assert o2.contains('needs an operation cycle: [nm]'), o2
}

// boot_fn: the generated boot() — mount, prune, restore, up to the kernel start — as one string
// (diag_target_test.v has its own: each test file is its own program).
fn boot_fn(glue string) string {
	at := glue.index('pub fn boot() {') or { return '' }
	return glue[at..].all_before('\n}\n')
}

// The fault memory on the target is persisted (R6b): wired to the journal and restored from it
// before the power cycle begins, written every pass after the cycle's step, flushed with the
// persisted signals at every quiet point (the ECUReset included, after the latest reports and
// their snapshots), its blocks in the prune keep-set, a node without NM erasing at boot — and the
// journal's storage and flash driver linked by the generator, never named in a Makefile.
// @verifies REQ-NVM-006 REQ-NVM-007 REQ-NVM-014
// (the NM node below: the flush at both sleep edges, and after a write made in bus sleep, ending in
// the marker; what the marker means at the next mount is nvm/journal_test.v's test_clean_is_honest)
fn test_the_fault_memory_is_persisted_in_the_journal() {
	no_nm := fn (src string) string {
		at := src.index('[nm]') or { panic('no [nm]') }
		end := src.index_after('\n\n', at) or { panic('no end of [nm]') }
		return src[..at] + src[end + 2..]
	}
	snap := ft_conn + '[[did]]\nid    = 0xF190\nascii = "BLOBLY"\n' + ft_fault.replace('fail = 3, pass = 3 }',
		'fail = 3, pass = 3 }\nfreeze   = [0xF190]\npriority = 7') + '\n[fault_memory]\ncycle = "power"\n'
	code, out, glue, mk := ft_generate('persist', no_nm, snap)
	assert code == 0, out
	in_order(glue, ['fn comm_thread_entry', 'g_fmem.slots[0].priority = u8(7)', 'g_fmem.slots[0].freeze[0] = u16(0xf190)',
		'g_fmem.slots[0].freeze_len[0] = u8(6)', 'g_fmem.slots[0].nfreeze = 1', 'g_fmem.slots[0].snap_id = u16(0x',
		'g_fmem.cap = 1', 'g_fmem.init()', 'g_fmem.store = fault.Store{', 'full:     nvm_store_full', 'g_fmem.restore()',
		'g_fmem.cycle_start() // [fault_memory] cycle = "power"', 'for {',
		'g_fmem.consume(0, g_frep_load_slow.r[0])', 'if g_fmem.capture_due() {', 'g_diag.refresh_now()',
		'g_fmem.capture(&g_diag.server)', 'g_fmem.persist(t1, false)',
		'if g_diag.reset_due() != 0 {', 'g_fmem.consume(0, g_frep_load_slow.r[0])',
		'if nvm_flush(t1, true) != 0 && diag_reset_tries < 20 {', 'C.diag_sys_reset()',
		'fn nvm_flush(', 'if !g_fmem.persist(t1, true) {',
		'fn nvm_store_put(_ voidptr, id u16, data &u8, len u16) bool {',
		'return g_nvm.put(id, data, len)', 'return g_nvm.last_refusal.for_space()', 'pub fn boot() {', 'if g_nvm.mounted {',
		'keep := [', '/* the fault memory status */', 'g_nvm.prune(&keep[0], 3)',
		'g_nvm.erase_pending() // the boot quiet point (no NM)',
		'if g_nvm.free_records() < g_nvm.slots() / 2 && g_nvm.compact() {', 'g_nvm.erase_pending()'])
	// the run itself never erases: a single-bank erase stalls the whole MCU for 1-2 s
	// (the ECUReset path's flush may still erase: after the answer, with the MCU about to restart)
	run := glue.all_after('fn comm_thread_entry').all_before('if g_diag.reset_due() != 0 {')
	assert !run.contains('erase_pending()') && !run.contains('nvm_flush(t1, true)'), 'an erase at run time'
	assert mk.contains(r'$(REPO)/boards/common/nvm_map.c $(BOARD_FLASH)'), mk
	assert !glue.contains('fmem_put'), 'the fault memory has a store seam of its own again'
	// with NM: no erase at boot (the sleep edges are the quiet points), and a write made in bus
	// sleep re-lays the clean marker through the whole choreography
	c2, o2, g2, _ := ft_generate('persist_nm', same, ft_conn + ft_fault)
	assert c2 == 0, o2
	assert boot_fn(glue).contains('erase_pending()'), 'boot_fn found no erase in a node without NM'
	assert !boot_fn(g2).contains('erase_pending'), 'an NM node erases at boot:\n${boot_fn(g2)}'
	assert !g2.contains('g_fmem.refused && g_nvm.pending_erase'), 'an NM node erased outside its sleep edges'
	in_order(g2, ['if g_fmem.ending { // woken inside the grace', 'g_fmem.consume(0, g_frep_load_slow.r[0])',
		'g_fmem.cycle_start()', 'g_fmem.end_cycle_after(t1, u64(200000)) // the cycle-end barrier',
		'if g_fmem.cycle_end_due(t1) {', 'g_fmem.consume(0, g_frep_load_slow.r[0])', 'g_fmem.cycle_end()',
		'g_fmem.persist(t1, false)', 'fmem_wrote := g_fmem.take_wrote()',
		'if fmem_wrote && g_nm.state() == .bus_sleep {', '_ = nvm_flush(t1, false)'])
	// the choreography is emitted once, as a function every site calls: the fault memory flushed in
	// its pass, the recovery erase only with `erase`, no marker while the cycle's end waits for its
	// barrier, and the trailing erase only with `erase`
	for gl in [glue, g2] {
		assert gl.count('fn nvm_flush(') == 1 && gl.count('for nvm_pass') == 1
		// called only once the comm thread has set the bookkeeping it reads (nvm_comm_locals)
		init := gl.index('// [nvm]: last-persisted values') or { -1 }
		call := gl.index('nvm_flush(t1, ') or { -1 }
		assert init > gl.index('fn comm_thread_entry') or { -1 } && call > init, 'a flush before its bookkeeping'
	}
	// before the ECUReset block an NM node's pass flushes only without its erase
	run2 := g2.all_after('fn comm_thread_entry').all_before('if g_diag.reset_due() != 0 {')
	assert !run2.contains('nvm_flush(t1, true)') && !run2.contains('erase_pending'), 'an erase at run time'
	flush := g2.all_after('fn nvm_flush(').all_before('\n}\n')
	in_order(flush, ['for nvm_pass := 0; nvm_pass < 2; nvm_pass++ {', 'if !g_fmem.persist(t1, true) {',
		'if nvm_flush_ok || nvm_pass > 0 || !erase {', 'break', 'g_nvm.erase_pending()', 'if g_fmem.ending {',
		'nvm_flush_ok = false', 'nvm_flush_ok = g_nvm.mark_clean()', 'if erase {',
		'g_nvm.erase_pending() // cleanup AFTER values + marker are durable',
		'return if nvm_flush_ok { u32(0) } else { u32(1) }'])
	assert flush.count('erase_pending()') == 2, flush
	// taken every pass, whatever NM's state: a write made awake never runs an in-sleep flush later
	assert g2.count('g_fmem.take_wrote()') == 1
	assert !g2.contains('&& g_fmem.take_wrote()') && !g2.contains('g_fmem.wrote')
	// REQ-NVM-015: the flush a write made in bus sleep runs (a DoIP tester's 0x14 among them) lays the
	// marker in one pass and never erases — the answer waits behind this thread; the edges still do
	sleep_flush := g2.all_after('if fmem_wrote && g_nm.state() == .bus_sleep {').all_before('\n\t\t}\n')
	assert sleep_flush.trim_space() == '_ = nvm_flush(t1, false)', 'the flush in bus sleep erases:\n${sleep_flush}'
	edge := g2.all_after('(nm_now == .prepare_bus_sleep || nm_now == .bus_sleep) {').all_before('nvm_prev_nm = nm_now')
	assert edge.contains('_ = nvm_flush(t1, true)'), edge
	// an ECUReset ends a cycle still waiting for its barrier, before its flush
	in_order(g2, ['if g_diag.reset_due() != 0 {', 'g_fmem.consume(0, g_frep_load_slow.r[0])',
		'if g_fmem.ending {', 'g_fmem.cycle_end()', 'if nvm_flush(t1, true) != 0 && diag_reset_tries < 20 {',
		'C.diag_sys_reset()'])
	// and no persistence without the storage declared
	c3, o3, _, _ := ft_generate('nonvm', same, ft_conn + ft_fault.all_before('[nvm]'))
	assert c3 != 0
	assert o3.contains('[[fault]] on the target needs [nvm]'), o3
}

// A snapshot names this node's DIDs, at most max_freeze of them, each readable wherever 0x19 is —
// never a side door around a DID's gate (docs/diagnostics.md §6) — and the entries are bounded.
fn test_snapshot_declarations_are_checked() {
	did := '[[did]]\nid    = 0xF190\nascii = "BLOBLY"\n[[did]]\nid    = 0xF191\nascii = "X"\nread  = { session = ["extended"] }\n[[did]]\nid    = 0xF193\nascii = "Y"\nread  = { security = 1 }\n'
	cases := {
		'unknown':  ['freeze = [0xF1A9]', 'is not a [[did]] of this node']
		'twice':    ['freeze = [0xF190, 0xF190]', 'names DID 0xf190 twice']
		'gated':    ['freeze = [0xF191]', 'is not readable in every session 0x19 is served in']
		'locked':   ['freeze = [0xF193]', 'which 0x19 does not demand']
		'many':     ['freeze = [0xF190, 0xF191, 1, 2, 3]', 'a snapshot holds at most 4']
		'priority': ['priority = 0', 'priority 0 must be 1']
	}
	for name, c in cases {
		code, out, _, _ := ft_generate('snap_${name}', same, ft_conn + did + ft_fault.replace('fail = 3, pass = 3 }',
			'fail = 3, pass = 3 }\n' + c[0]))
		assert code != 0, name
		assert out.contains(c[1]), '${name}: ${out}'
	}
	for entries, msg in {
		'0': 'entries = 0 must be 1 .. 8'
		'9': 'entries = 9 must be 1 .. 8'
	} {
		code, out, _, _ := ft_generate('entries_${entries}', same, ft_conn + did + ft_fault.replace('fail = 3, pass = 3 }',
			'fail = 3, pass = 3 }\nfreeze = [0xF190]') + '\n[fault_memory]\nentries = ${entries}\n')
		assert code != 0 && out.contains(msg), out
	}
	// judged on the gate 0x22 enforces: a level or a session its row adds is the DID's too
	for name, c in {
		'row_locked': ['"0x22" = { security = 1 }', 'which 0x19 does not demand']
		'row_narrow': ['"0x22" = { sessions = ["extended"] }', 'is not readable in every session 0x19 is served in']
	} {
		table := '\n[uds.services]\n"0x10" = {}\n"0x19" = {}\n"0x27" = {}\n${c[0]}\n"0x3E" = {}\n'
		rc, ro, _, _ := ft_generate('snap_${name}', same, ft_conn + did + ft_fault.replace('fail = 3, pass = 3 }',
			'fail = 3, pass = 3 }\nfreeze = [0xF190]') + table)
		assert rc != 0, '${name}: accepted'
		assert ro.contains(c[1]), '${name}: ${ro}'
	}
	code, out, _, _ := ft_generate('entries_nosnap', same, ft_conn + ft_fault + '\n[fault_memory]\nentries = 1\n')
	assert code != 0 && out.contains('no [[fault]] declares a snapshot'), out
	// a journal too small for the fault memory and its rewrite headroom
	wide := '[[did]]\nid    = 0xF192\nascii = "${'W'.repeat(32)}"\n'
	c2, o2, _, _ := ft_generate('tiny', same, ft_conn + wide + ft_fault.replace('fail = 3, pass = 3 }',
		'fail = 3, pass = 3 }\nfreeze = [0xF192]') + 'sector_records = 8\n')
	assert c2 != 0 && o2.contains('records of sector headroom'), o2
}

fn test_what_the_target_does_not_generate_yet_is_refused() {
	// a cycle signal: the comm thread keeps no bool to watch
	code, out, _, _ := ft_generate('cycsig', same, ft_conn + ft_fault +
		'\n[fault_memory]\ncycle = "Command.code"\n')
	assert code != 0
	assert out.contains('a cycle signal on the target is not generated yet'), out
	// a signal-status fault watches a status the signal must carry (the host's rule; rx_target_test
	// covers the target's detector)
	sigf := '
[[fault]]
name   = "CommandTimeout"
dtc    = 0xC10000
signal = "Command"
on     = "timeout"
'
	c2, o2, _, _ := ft_generate('sigfault', same, ft_conn + sigf)
	assert c2 != 0
	assert o2.contains('Command needs `status = "RxStatus"`'), o2
	// faults in a multi-thread partition (the original layout), as on the host
	c3, o3, _, _ := ft_generate('multi', fn (src string) string {
		return os.read_file(os.join_path(fixture_dir, 'ecu.toml')) or {
			panic(err)
		}
	}, ft_conn + ft_fault)
	assert c3 != 0
	assert o3.contains('in a multi-thread partition — not generated yet'), o3
}

// a [[service]]'s thread is no FB thread: an FB keeps its faults beside one, its debouncers set up on
// its own thread before the first dispatch, and none of it on the service's
fn test_an_fb_owns_faults_beside_a_service() {
	code, out, glue, _ := ft_generate('service', with_service, ft_conn + ft_fault +
		'\n[[service]]\nname    = "Packer"\nthread  = "pack"\nwait_ms = 50\ndeadline_ms = 1000\nstack   = 2048\n')
	assert code == 0, out
	fb_state := glue.all_after('struct Thread_load_fast_state {').all_before('\n}\n')
	assert fb_state.contains('fdeb_load_slow [1]fault.Debounce'), fb_state
	assert !glue.all_after('struct Thread_pack_state {').all_before('\n}\n').contains('fault.'), glue
	run := glue.all_after('fn run_load_fast() {').all_before('\n}\n')
	init := run.index('st.fdeb_load_slow[0] = fault.Debounce{') or { -1 }
	assert init >= 0, run
	assert init > run.index('g_st_load_fast = Thread_load_fast_state{}') or { panic(run) }
	assert init < run.index('\tfor {') or { panic(run) }
	assert !glue.all_after('fn run_pack() {').all_before('\n}\n').contains('fault.'), glue
}

fn with_service(src string) string {
	at := '  [[partition.thread]]\n  name     = "load_fast"\n  priority = 11\n\n'
	assert src.count(at) == 1
	return src.replace(at, at + '  [[partition.thread]]\n  name     = "pack"\n  priority = 20\n\n')
}

// the cells: two per fault-owning FB, after the eth signals' channels, in first-declaration order
fn test_fault_cells_follow_the_eth_channels() {
	mut m := Model{}
	m.target.threadx = true
	m.faults = [
		FaultCfg{
			name: 'A'
			fb:   'Second'
		},
		FaultCfg{
			name: 'B'
			fb:   'First'
		},
		FaultCfg{
			name: 'C'
			fb:   'Second'
		},
	]
	assert fault_cell(m, 'Second', false) == 0
	assert fault_cell(m, 'Second', true) == 1
	assert fault_cell(m, 'First', false) == 2
	assert fault_cell(m, 'First', true) == 3
}

// both owners configure and consume the fault memory through the same lines — only the names of
// the memory and the cells differ — so the target answers 0x19 from the state the host would
fn test_the_target_and_the_host_feed_the_memory_alike() {
	mut m := Model{}
	m.faults = [
		FaultCfg{
			name:    'A'
			dtc:     0x123456
			fb:      'Mon'
			confirm: 2
			aging:   3
		},
		FaultCfg{
			name:    'B'
			dtc:     0x654321
			fb:      'Mon'
			confirm: 1
		},
	]
	host := fault_slot_lines(m, 'st.fmem', '\t').join('\n') + '\n' +
		fault_consume_lines(m, 'Mon', 'st.fmem', 'st.frep_mon', 'st.fctl_mon', '\t').join('\n')
	m.target.threadx = true
	target := fault_slot_lines(m, 'g_fmem', '\t').join('\n') + '\n' +
		fault_consume_lines(m, 'Mon', 'g_fmem', 'g_frep_mon', 'g_fctl_mon', '\t').join('\n')
	assert target == host.replace('st.fmem', 'g_fmem').replace('st.frep_mon', 'g_frep_mon').replace('st.fctl_mon',
		'g_fctl_mon')
	assert host.contains('st.fmem.consume(1, st.frep_mon.r[1])')
	assert host.contains('st.fmem.slots[0].aging = u8(3)')
}

// the power cycle is the host bridge's to choose too: begun at bridge start, moved by no frame
fn test_the_host_bridge_takes_the_power_cycle_too() {
	tmp := os.join_path(os.temp_dir(), 'fault_target_host_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	ex := os.join_path(@VMODROOT, 'examples', 'overspeed')
	os.mkdir_all(tmp) or { panic(err) }
	src := os.read_file(os.join_path(ex, 'ecu.toml')) or { panic(err) }
	assert src.contains('cycle = "IgnitionOn.on"')
	ecu := os.join_path(tmp, 'ecu.toml')
	os.write_file(ecu, src.replace('cycle = "IgnitionOn.on"', 'cycle = "power"')) or { panic(err) }
	dbc := os.join_path(tmp, 'bus.dbc')
	os.cp(os.join_path(ex, 'bus.dbc'), dbc) or { panic(err) }
	glue := os.join_path(tmp, 'gen.v')
	r := os.exec([ft_loom2v(), ecu, dbc, os.join_path(tmp, 'sig.v'), os.join_path(tmp, 'ports.v'),
		glue, os.join_path(tmp, 'manifest.csv')])
	assert r.exit_code == 0, r.output
	g := os.read_file(glue) or { panic(err) }
	in_order(g, ['st.fmem.init()', 'st.conn_diag.server.faults = st.fmem.uds_ops()',
		'st.fmem.cycle_start() // [fault_memory] cycle = "power"'])
	assert g.count('st.fmem.cycle_start()') == 1, 'a frame still moves the cycle'
	// one capture site, after the drain where the signal-status faults are consumed and a cycle edge
	// or a clear may move the status, before the request is served
	assert g.count('st.fmem.capture(') == 2
	in_order(g, ['st.fmem.consume(0, st.frep_engine_monitor.r[0])', 'st.fmem.capture(&st.conn_diag.server)',
		'for st.chan.recv(mut rx) {', 'st.fmem.capture(&st.conn_diag.server)', 'st.conn_diag.serve()'])
	assert !g.contains('st.fmem.cycle_end()')
}

// snap_model: a persisted ThreadX memory with the given faults, each with a snapshot of DID 0xF190.
fn snap_model(faults []FaultCfg) Model {
	mut m := Model{}
	m.target.on = true
	m.target.threadx = true
	m.nvm.on = true
	m.nvm.sector_records = 4096
	m.dids = [DidCfg{
		id:    0xF190
		bytes: [u8(1), 2, 3]
	}]
	m.faults = faults
	return m
}

// A snapshot's block id is the fault's own — its DTC and its snapshot's schema — whatever order
// the faults are declared in: an update that reorders them restores every snapshot.
fn test_snapshot_ids_do_not_depend_on_declaration_order() {
	a := FaultCfg{
		name:   'A'
		dtc:    0x010101
		freeze: [0xF190]
	}
	b := FaultCfg{
		name:   'B'
		dtc:    0x020202
		freeze: [0xF190]
	}
	c := FaultCfg{
		name: 'C'
		dtc:  0x030303
	}
	st1, ids1, b1 := derive_fault_nvm(snap_model([a, b, c]))
	st2, ids2, b2 := derive_fault_nvm(snap_model([c, b, a]))
	assert st1 == st2
	assert ids1[0] == ids2[2] && ids1[1] == ids2[1] && ids1[2] == 0 && ids2[0] == 0
	assert b1[0] == b2[2] && b1[1] == b2[1]
	assert ids1[0] != ids1[1] && ids1[0] != b1[0]
}

// A collision is refused at generation, naming the pin — both blocks' CURRENT ids — rather than
// resolved by declaration order; pinned ids are used as given. Pinning a deployed fault at its
// current [A, B] changes neither block, so a committed image that claims B keeps its snapshot.
fn test_a_snapshot_id_collision_is_refused_and_a_pin_resolves_it() {
	did := '[[did]]\nid    = 0xF190\nascii = "BLOBLY"\n'
	ident := 'fault_snapshot:${0xC40100}:${0xF190}=6'
	first_a := nvm_hash16(ident)
	first_b := nvm_hash16(ident + ':B')
	second := '\n[[fault]]\nname     = "LoadLow"\ndtc      = 0xC40101\nfrom     = "LoadSlow.on_100ms"\nfreeze   = [0xF190]\nsnapshot_ids = [${first_a}, 4243]\n'
	base := ft_conn + did + ft_fault.replace('fail = 3, pass = 3 }', 'fail = 3, pass = 3 }\nfreeze = [0xF190]')
	code, out, _, _ := ft_generate('snapcollide', same, base.replace('[nvm]', second + '\n[nvm]'))
	assert code != 0 && out.contains('collides with a snapshot block of [[fault]] "LoadImplausible"'), out
	// the message names BOTH current ids, so a pin can keep the block that is not colliding
	assert out.contains('snapshot_ids = [0x${first_a.hex()}, 0x${u16(4243).hex()}]'), out
	c2, o2, g2, _ := ft_generate('snappin', same, base.replace('[nvm]', second.replace('${first_a}',
		'4242') + '\n[nvm]'))
	assert c2 == 0, o2
	assert g2.contains('g_fmem.slots[1].snap_id = u16(0x${u16(4242).hex()})')
	assert g2.contains('g_fmem.slots[1].snap_id_b = u16(0x${u16(4243).hex()})')
	// the deployed fault pinned at its current ids: both blocks where they were
	pinned := ft_fault.replace('fail = 3, pass = 3 }', 'fail = 3, pass = 3 }\nfreeze = [0xF190]\nsnapshot_ids = [${first_a}, ${first_b}]')
	c3, o3, g3, _ := ft_generate('snapkeep', same, ft_conn + did + pinned)
	assert c3 == 0, o3
	assert g3.contains('g_fmem.slots[0].snap_id = u16(0x${first_a.hex()})')
	assert g3.contains('g_fmem.slots[0].snap_id_b = u16(0x${first_b.hex()})')
	// the old single-id key says what it became; a pin needs both ids, distinct
	for bad, msg in {
		'snapshot_id = 7':          'is `snapshot_ids = [A, B]`'
		'snapshot_ids = [7]':       'two distinct ids'
		'snapshot_ids = [7, 7]':    'two distinct ids'
	} {
		c4, o4, _, _ := ft_generate('snapbad', same, ft_conn + did + ft_fault.replace('fail = 3, pass = 3 }',
			'fail = 3, pass = 3 }\nfreeze = [0xF190]\n' + bad))
		assert c4 != 0 && o4.contains(msg), '${bad}: ${o4}'
	}
}

// The journal budget holds EVERY snapshot block whole, not only the entries' worth: a tombstone
// waits for the image that frees its block, so refusals and power cuts can leave all of them live.
// Three faults with 44-byte snapshot blocks (3 records each), two blocks each (A / B) and one entry:
// 2 (image) + 18 + 1 (marker) = 21, twice that 42 — over 40, which a budget of one block per
// snapshot (24) would have passed.
// @verifies REQ-NVM-011
fn test_the_journal_budget_holds_every_snapshot_whole() {
	wide := '[[did]]\nid    = 0xF192\nascii = "${'W'.repeat(32)}"\n'
	mut extra := ''
	for k in 1 .. 3 {
		extra += '\n[[fault]]\nname     = "Load${k}"\ndtc      = 0xC4010${k}\nfrom     = "LoadSlow.on_100ms"\nfreeze   = [0xF192]\n'
	}
	cfg := ft_conn + wide + ft_fault.replace('fail = 3, pass = 3 }', 'fail = 3, pass = 3 }\nfreeze = [0xF192]').replace('[nvm]',
		extra + '\n[fault_memory]\nentries = 1\n\n[nvm]') + 'sector_records = 40\n'
	code, out, _, _ := ft_generate('budget', same, cfg)
	assert code != 0 && out.contains('the journal needs 42 records'), out
	// a sector this small wears out at the default rates: the capacity alone is under test here
	c2, o2, _, _ := ft_generate('budget_ok', same, cfg.replace('sector_records = 40', 'sector_records = 42') +
		'endurance = 10000000\n\n[nvm.assume]\ncycles_per_day = 1\nresets_per_day = 0\nclears_per_day = 0\nsetting_changes_per_day = 0\n')
	assert c2 == 0, o2
}

// @verifies REQ-CAN-TP-022
// the maximum message must hold what the configuration determines the server exchanges whole: here
// the fault's snapshot answer (0x19 04: the DTC header, the record number, the DID count, F190's
// identifier and its 6 bytes = 16) — one byte short is refused naming it, the exact length generates
fn test_a_maximum_message_short_of_a_snapshot_answer_is_refused() {
	no_nm := fn (src string) string {
		at := src.index('[nm]') or { panic('no [nm]') }
		end := src.index_after('\n\n', at) or { panic('no end of [nm]') }
		return src[..at] + src[end + 2..]
	}
	snap := '[[did]]\nid    = 0xF190\nascii = "BLOBLY"\n' + ft_fault.replace('fail = 3, pass = 3 }',
		'fail = 3, pass = 3 }\nfreeze   = [0xF190]') + '\n[fault_memory]\ncycle = "power"\n'
	tx := 'functional_id = 0x7DF'
	c1, o1, _, _ := ft_generate('mm_short', no_nm, ft_conn.replace(tx, tx + '\nmax_message = 15') + snap)
	assert c1 != 0, 'loom2v accepted a max_message short of the snapshot answer'
	assert o1.contains('[isotp] max_message = 15 cannot hold [[fault]] "LoadImplausible"\'s snapshot (0x19 04): 16 bytes'), o1
	c2, o2, glue, _ := ft_generate('mm_exact', no_nm, ft_conn.replace(tx, tx + '\nmax_message = 16') + snap)
	assert c2 == 0, o2
	assert glue.contains('g_diag_req [16]u8') && glue.contains('&g_diag_req[0], &g_diag_resp[0], 16)')
}

// @verifies REQ-CAN-TP-022
// the DTC answers the configuration determines bound the maximum too: with one [[fault]] and no
// snapshot the longest is a DTC's extended data (0x19 06, fault.extended_answer_len), and with three
// the DTC list (0x19 02 / 0A, uds.dtc_list_len) — one byte short of either is refused naming it, the
// exact length generates
fn test_a_maximum_message_short_of_a_dtc_list_or_extended_data_is_refused() {
	no_nm := fn (src string) string {
		at := src.index('[nm]') or { panic('no [nm]') }
		end := src.index_after('\n\n', at) or { panic('no end of [nm]') }
		return src[..at] + src[end + 2..]
	}
	tx := 'functional_id = 0x7DF'
	cycle := '\n[fault_memory]\ncycle = "power"\n'
	ext := fault.extended_answer_len()
	assert ext > uds.dtc_list_len(1), 'one fault: the extended data is the longer'
	c1, o1, _, _ := ft_generate('mm_ext', no_nm, ft_conn.replace(tx, tx + '\nmax_message = ${ext - 1}') +
		ft_fault + cycle)
	assert c1 != 0, 'loom2v accepted a max_message short of the extended data'
	assert o1.contains("[isotp] max_message = ${ext - 1} cannot hold a DTC's extended data (0x19 06): ${ext} bytes"), o1
	c2, o2, _, _ := ft_generate('mm_ext_ok', no_nm, ft_conn.replace(tx, tx + '\nmax_message = ${ext}') +
		ft_fault + cycle)
	assert c2 == 0, o2
	// three faults: the list (3 + 4 x 3 = 15) passes the extended data
	mut three := ft_fault
	for i, name in ['LoadHigh', 'LoadLow'] {
		three += '\n[[fault]]\nname     = "${name}"\ndtc      = 0xC4010${i + 1}\nfrom     = "LoadSlow.on_100ms"\ndebounce = { kind = "counter", fail = 3, pass = 3 }\n'
	}
	list := uds.dtc_list_len(3)
	assert list > ext
	c3, o3, _, _ := ft_generate('mm_list', no_nm, ft_conn.replace(tx, tx + '\nmax_message = ${list - 1}') +
		three + cycle)
	assert c3 != 0, 'loom2v accepted a max_message short of the DTC list'
	assert o3.contains('[isotp] max_message = ${list - 1} cannot hold the DTC list (0x19 02 / 0A) of 3 [[fault]]s: ${list} bytes'), o3
	c4, o4, _, _ := ft_generate('mm_list_ok', no_nm, ft_conn.replace(tx, tx + '\nmax_message = ${list}') +
		three + cycle)
	assert c4 == 0, o4
}
