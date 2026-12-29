module main

import toml

// gen_life.v — the lifecycle (ecu/coordinator.v, ecu/link.v; docs/lifecycle.md): an image that can
// sleep runs the ECU manager's ecu.Coordinator — an owner of a generated satellite, and a ThreadX
// node with NM, which takes part on its one core through the same mechanism (REQ-ECU-007). Across
// cores the owner publishes each command into the board's command cell and collects each
// satellite's acknowledgement from that core's cell (docs/xcore.md); every generated satellite takes
// each command once with an ecu.Participant bound to the boot identity its release carried (the
// owner nonce, xcore_sat_boot) and acknowledges it. The manager's own core is a participant too,
// in-process. A core acknowledges startup only once every FB thread on it has done its init and
// reached its loop (life_up_line), so Run is commanded only after every core's init (REQ-ECU-017).
// The manager steps on the comm thread, or on the first FB thread where there is none. An owner
// whose only satellite is hand-written (external = true, no image) runs no manager across cores:
// that core cannot take part. What the cores do for prepare-sleep, sleep and shutdown, and the
// demand that asks for them, are the generated main loop's (ROADMAP step 3): the demand here keeps
// the ECU in Run.

// life_on: this image runs the ECU manager — it can sleep: it owns a generated satellite, or it
// runs NM
fn life_on(m Model) bool {
	return m.target.threadx && (m.part.image.len > 0 || m.nm.on)
}

// life_across: the manager's participants are on several cores — it owns a generated satellite, and
// the board's cells carry the command and the acknowledgements (life_cores(m).len > 1)
fn life_across(m Model) bool {
	return life_on(m) && m.part.image.len > 0
}

// life_cores: the participating cores, the manager's first; on a one-core image just 0. Across
// cores a participant's index is its core number, so they must be 0 (the owner) then 1.. without a
// gap — the board's acknowledgement cells are per satellite core (xcore_map.h XCORE_LIFE_ACK_ADDR). A
// hand-written satellite (external = true, no image) runs no participant and is not one.
fn life_cores(m Model) []int {
	if !life_across(m) {
		return [0] // one core: the manager's own participant, whichever core the image runs on
	}
	mut owner := -1
	for pname, core in m.part.core_of {
		if !(m.part.external[pname] or { false }) {
			if owner >= 0 && core != owner {
				panic('loom2v: the lifecycle needs every partition of the owner image on one core ' +
					'(core ${owner} and core ${core})')
			}
			owner = core
		}
	}
	if owner != 0 {
		panic('loom2v: a satellite owner runs the ECU manager on core 0; its partitions are on core ${owner}')
	}
	mut cores := [0]
	mut sats := []int{}
	mut on := map[int]string{}
	for pname, _ in m.part.image {
		core := m.part.core_of[pname] or { 0 }
		if core in on {
			panic('loom2v: partitions "${on[core]}" and "${pname}" are both on core ${core}: a second ' +
				'core runs one partition, with all its FBs, and one that needs protection from another ' +
				'belongs on the main core (docs/memory-protection.md "The helper core")')
		}
		on[core] = pname
		sats << core
	}
	sats.sort()
	for i, c in sats {
		if c != i + 1 {
			panic('loom2v: the lifecycle numbers its participants by core: generated satellites must ' +
				'sit on cores 1..${sats.len} (they are on ${sats})')
		}
		cores << c
	}
	if cores.len > life_max_cores {
		panic('loom2v: at most ${life_max_cores} cores take part in the lifecycle (ecu.max_cores)')
	}
	return cores
}

// life_max_cores: ecu.max_cores, the Coordinator's bitmask (pinned equal by life_gen_test.v)
const life_max_cores = 8

// life_map: the fixed lifecycle cells and the owner window's channel base, as offsets — `ow+`
// from the owner-written window, `+` from the start of the shared window — which every two-core
// board has (boards/common/xcore_map.h; pinned equal by life_gen_test.v, board by board). Part of the layout id
// (life_layout_desc), so an image built against another map — a satellite from before the cells
// moved the owner window's channels, say — reads as a different build and is never trusted.
const life_map = 'cmd4@ow+0x20,ack3@+0x8C40/0x60,ch@ow+0xA0'

// life_layout_desc: the lifecycle's part of the cross-core layout id (gen_xcore.v)
fn life_layout_desc() string {
	return 'l:${life_map}|'
}

// life_transition_us: [lifecycle] transition_ms (the schema's default where absent), in µs — the
// time a transition may take before it fails naming the cores that did not acknowledge (REQ-ECU-013)
fn life_transition_us(doc toml.Doc) u64 {
	t := doc.value_opt('lifecycle') or { toml.Any(map[string]toml.Any{}) }
	ms := schema_int(t.as_map(), 'lifecycle', 'transition_ms', schema_key('lifecycle', 'transition_ms').default_int(),
		'[lifecycle]')
	return u64(ms) * 1000
}

// life_owner_decls: the owner's board seams (xcore_owner.c)
fn life_owner_decls(m Model) []string {
	if !life_across(m) {
		return []string{}
	}
	return [
		'fn C.xcore_owner_nonce() u32 // this boot\'s identity: the lifecycle\'s boot (xcore_owner.c)',
		'fn C.xcore_life_pub(&u32) // the lifecycle command to every satellite (ecu.Command.lanes)',
		'fn C.xcore_life_ack_read(int, &u32) int // a satellite\'s acknowledgement: {rd_seq, lanes[3]}, 1 = newer',
	]
}

// life_owner_threads: the owner's FB threads by the name the generated code gives each (a
// single-thread partition's is its partition's)
fn life_owner_threads(part string, app_threads []string) []string {
	return if app_threads.len > 1 { app_threads } else { [part] }
}

// life_owner_globals: the manager's state, in the owner's __global block
fn life_owner_globals(m Model, threads []string) []string {
	if !life_on(m) {
		return []string{}
	}
	mut g := ['\tg_life_self ecu.Participant // this core\'s own part in the lifecycle']
	if life_across(m) {
		g << '\tg_life_ack [${life_cores(m).len}][4]u32 // per satellite core: the acknowledgement reader {rd_seq, lanes}'
	}
	g << life_up_globals(threads)
	return g
}

// life_up_globals: one flag per FB thread, each written by its own thread alone
fn life_up_globals(threads []string) []string {
	return threads.map('\tg_life_up_${it} bool // thread ${it} has done its init (life_up_line)')
}

// life_up_line: a FB thread's last act before its loop — its init is done, which the core's
// startup acknowledgement waits for
fn life_up_line(thr string) string {
	return '\tg_life_up_${thr} = true // this thread\'s init is done: the core\'s startup waits for it (gen_life.v)'
}

// life_core_up_fn: every FB thread of this image has done its init
fn life_core_up_fn(threads []string) []string {
	cond := if threads.len == 0 { 'true' } else { threads.map('g_life_up_${it}').join(' && ') }
	return [
		'',
		'// life_core_up: every FB thread of this core has done its init (gen_life.v)',
		'fn life_core_up() bool {',
		'\treturn ${cond}',
		'}',
	]
}

// life_owner_swd: the ECU manager itself, read by name on the bench (the SWD-observable rule)
fn life_owner_swd(m Model) []string {
	if !life_on(m) {
		return []string{}
	}
	return exported_global('g_life', 'ecu.Coordinator')
}

// life_owner_fns: publish the command (across cores), and the manager's step
fn life_owner_fns(m Model, threads []string) []string {
	if !life_on(m) {
		return []string{}
	}
	cores := life_cores(m)
	mut g := life_core_up_fn(threads)
	if life_across(m) {
		g << [
			'',
			'// life_publish: the current command into the satellites\' cell',
			'fn life_publish() {',
			'\tl := g_life.cmd.lanes()',
			'\tC.xcore_life_pub(&l[0])',
			'}',
		]
	}
	g << [
		'',
		'// life_step: one pass of the ECU manager — each core\'s acknowledgement, then the next command.',
		'// This core acknowledges once all its FB threads have done their init; the demand keeps the ECU',
		'// in Run (prepare-sleep and shutdown are driven by the generated main loop, ROADMAP step 3).',
		'fn life_step(now u64) {',
		'\tif life_core_up() && g_life_self.take(g_life.cmd) {',
		'\t\tg_life.ack(g_life_self.ack(), now)',
		'\t}',
	]
	for c in cores[1..] {
		g << '\tif C.xcore_life_ack_read(${c}, &g_life_ack[${c}][0]) == 1 {'
		g << '\t\tif a := ecu.ack_of(${c}, [g_life_ack[${c}][1], g_life_ack[${c}][2], g_life_ack[${c}][3]]!) {'
		g << '\t\t\tg_life.ack(a, now)'
		g << '\t\t}'
		g << '\t}'
	}
	demand := '\tg_life.step(ecu.Demand{ init_done: true, app_busy: true }, now)'
	if life_across(m) {
		g << '\tseq := g_life.cmd.seq'
		g << demand
		g << '\tif g_life.cmd.seq != seq {'
		g << '\t\tlife_publish()'
		g << '\t}'
	} else {
		g << demand // this core reads the next command from g_life itself, on the next pass
	}
	g << '}'
	return g
}

// life_boot_lines: boot(), last before the kernel starts — on an owner immediately before the
// satellite is released: the manager under this boot's nonce, its startup command published, so a
// satellite reads it from its first pass. On one core the boot identity is the constant 1: nothing
// crosses a boot in-process, so no report can carry another startup's identity (REQ-ECU-016's "per
// startup" is met by construction, not by a value). Its time is started by the manager's thread
// (life_comm_start): the ThreadX low-level init clears the cycle counter board_now_us reads, so a
// time taken here is on another timeline.
fn life_boot_lines(m Model, doc toml.Doc) []string {
	if !life_on(m) {
		return []string{}
	}
	n := life_cores(m).len
	boot := if life_across(m) { 'C.xcore_owner_nonce()' } else { 'u32(1)' }
	mut g := [
		'\tg_life = ecu.new_coordinator(${n}, u64(${life_transition_us(doc)}), ${boot}, 0)',
		'\tg_life_self = ecu.Participant{',
		'\t\tcore: 0',
		'\t\tboot: g_life.cmd.ident.boot',
		'\t}',
	]
	if life_across(m) {
		g << '\tlife_publish() // startup, before the release'
	}
	return g
}

// life_comm_start: the manager's thread (the comm thread, else the first FB thread), once its own
// init is done and just before its loop — start the startup command's time, now the kernel (and its
// clock) runs, and take the first step at once: an acknowledgement a satellite made already waits in
// its cell. While a transition waits the comm thread wakes every tick (the comm wait, g_life.waiting),
// and a FB thread passes every tick anyway, so no acknowledgement is read later than a tick after it
// was made.
fn life_comm_start(m Model) []string {
	if !life_on(m) {
		return []string{}
	}
	return [
		'\tg_life.start(C.board_now_us()) // startup is timed from here: the kernel cleared the clock boot() saw',
		'\tlife_step(C.board_now_us())',
	]
}

// life_comm_line: the manager thread's per-pass step
fn life_comm_line(m Model) []string {
	if !life_on(m) {
		return []string{}
	}
	return ['\t\tlife_step(C.board_now_us()) // the ECU manager (gen_life.v)']
}

// life_sat_decls: a satellite's board seams (xcore_sat.c)
fn life_sat_decls() []string {
	return [
		'fn C.xcore_sat_boot() u32 // the owner nonce this core was released under (xcore_sat.c)',
		'fn C.xcore_life_cmd_read(&u32) int // the lifecycle command: {owner nonce, rd_seq, lanes[4]}',
		'fn C.xcore_life_ack_init(int) // this core\'s acknowledgement cell, once per boot',
		'fn C.xcore_life_ack_pub(int, &u32) // this core\'s acknowledgement (ecu.Ack.lanes)',
	]
}

// life_sat_globals: a satellite's participant, its command reader, and its threads' init flags
fn life_sat_globals(threads []string) []string {
	mut g := [
		'\tg_life_part ecu.Participant // this core\'s part in the lifecycle (set by boot())',
		'\tg_life_cmd [6]u32 // the command reader {owner nonce, rd_seq, lanes}',
	]
	g << life_up_globals(threads)
	return g
}

// life_sat_fns: one pass of the satellite's participant (its first thread's loop)
fn life_sat_fns(threads []string) []string {
	mut g := life_core_up_fn(threads)
	g << [
		'',
		'// life_serve: take the ECU manager\'s command once and acknowledge it, once every FB thread of',
		'// this core has done its init. Every command reaching a satellite so far asks nothing of it but',
		'// the acknowledgement (ROADMAP step 3 adds the work).',
		'fn life_serve() {',
		'\tif !life_core_up() || C.xcore_life_cmd_read(&g_life_cmd[0]) == 0 {',
		'\t\treturn',
		'\t}',
		'\tc := ecu.command_of([g_life_cmd[2], g_life_cmd[3], g_life_cmd[4], g_life_cmd[5]]!) or { return }',
		'\tif g_life_part.take(c) {',
		'\t\tl := g_life_part.ack().lanes()',
		'\t\tC.xcore_life_ack_pub(g_life_part.core, &l[0])',
		'\t}',
		'}',
	]
	return g
}

// life_sat_boot_lines: bind the participant to the boot it was released under, right after the release
fn life_sat_boot_lines(core int) []string {
	return [
		'\tg_life_part = ecu.Participant{',
		'\t\tcore: ${core}',
		'\t\tboot: C.xcore_sat_boot() // the identity of the release (REQ-ECU-016)',
		'\t}',
		'\tC.xcore_life_ack_init(${core})',
	]
}
