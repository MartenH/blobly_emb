module main

import os

// The generated persistence code compiled and run: the start, the service of the communication thread and its flush, as
// loom2v emits them, with the real journal (nvm/) on a flash in memory. The passes, the clock, the application's writes,
// the network's sleep and the power cuts are the test's.

const nvm_run_dir = os.join_path(os.vtmp_dir(), 'nvm_run_${os.getpid()}')

// what both signals hold where nothing was restored: their declared default
const nvm_run_default = u32(4_000_000_000)

fn testsuite_end() {
	os.rmdir_all(nvm_run_dir) or {}
}

const nvm_run_c = '#include <stdint.h>
#include <string.h>

#define T_HALF (RECORDSu * 32u)
#define T_DEFAULT 4000000000u
static uint8_t t_flash[2 * T_HALF];
static uint32_t t_cell[2];
static int t_erases, t_programs;
static char t_ops[512]; /* the flash operations since t_pass, in order: P a record, E a half erased */
static uint32_t t_nops;

static inline void t_op(int c) {
	if (t_nops < sizeof(t_ops) - 1) {
		t_ops[t_nops++] = (char)c;
		t_ops[t_nops] = 0;
	}
}
static inline uint32_t nvm_map_a(void) {
	return 0;
}
static inline uint32_t nvm_map_b(void) {
	return T_HALF;
}
static inline uint32_t nvm_map_size(void) {
	return T_HALF;
}
static inline int bflash_erase(uint32_t addr, uint32_t size) {
	memset(t_flash + addr, 0xFF, size);
	t_erases++;
	t_op(69);
	return 1;
}
static inline int bflash_blank(uint32_t addr, uint32_t len) {
	for (uint32_t i = 0; i < len; i++) {
		if (t_flash[addr + i] != 0xFF) {
			return 0;
		}
	}
	return 1;
}
static inline int bflash_program(uint32_t addr, const uint8_t *data, uint32_t len) {
	if (!bflash_blank(addr, len)) {
		return 0;
	}
	memcpy(t_flash + addr, data, len);
	t_programs++;
	t_op(80);
	return 1;
}
static inline int bflash_read(uint32_t addr, uint8_t *out, uint32_t len) {
	memcpy(out, t_flash + addr, len);
	return 1;
}
static inline void ioc_pub(int32_t cell, uint32_t a, uint32_t b) {
	(void)b;
	t_cell[cell] = a;
}
static inline void ioc_get(int32_t cell, uint32_t *a, uint32_t *b) {
	*a = t_cell[cell];
	*b = 0;
}
static inline int t_erased(void) {
	return t_erases;
}
static inline int t_programmed(void) {
	return t_programs;
}
static inline void t_pass(void) {
	t_nops = 0;
	t_ops[0] = 0;
}
static inline const char *t_passed(void) {
	return t_ops;
}
static inline void t_blank(void) {
	memset(t_flash, 0xFF, sizeof(t_flash));
}
static inline void t_defaults(void) {
	t_cell[0] = T_DEFAULT;
	t_cell[1] = T_DEFAULT;
}
'

const nvm_run_main = '@[has_globals]
module main

import os
import nvm
import boot as bootfl

#include "@DIR/stub.h"

fn C.ioc_pub(i32, u32, u32)
fn C.ioc_get(i32, &u32, &u32)
fn C.t_blank()
fn C.t_defaults()
fn C.t_erased() i32
fn C.t_programmed() i32
fn C.t_op(i32)
fn C.t_pass()
fn C.t_passed() &char

enum NmState {
	normal
	prepare_bus_sleep
	bus_sleep
}

struct Nm {
mut:
	at NmState
}

fn (n &Nm) state() NmState {
	return n.at
}

__global g_nm Nm

struct Params {
mut:
	wrote bool
}

fn (mut p Params) take_wrote() bool {
	w := p.wrote
	p.wrote = false
	return w
}

__global g_param Params

// ops: the flash operations of the pass or the start, in order
fn ops() string {
	return unsafe { cstring_to_vstring(C.t_passed()) }
}

// power_on: nothing is left of the run before but the flash; the cells hold the declared defaults until the start
// restores what it finds
fn power_on() {
	g_nvm = nvm.Journal{}
	g_nvmres_distance_n = 0
	g_nvmres_trip_n = 0
	C.t_defaults()
	C.t_pass()
	boot()
}

// report: what the signals start with
fn report(what string) {
	mut distance, mut trip, mut unused := u32(0), u32(0), u32(0)
	C.ioc_get(0, &distance, &unused)
	C.ioc_get(1, &trip, &unused)
	println("\${what} \${distance} \${trip}")
}

fn main() {
	C.t_blank()
	power_on()
	net := os.args[2]
	match os.args[1] {
		"cuts" {
			mut from := 0
			for from < 101_500 {
				to := from + 650 + (from * 7) % 331
				passes(from, to, 10_000, false, net)
				state := g_nm.at
				power_on()
				report("cut \${to} \${state} -\${ops()}")
				from = to
			}
		}
		"shutdowns" {
			for seconds in 1 .. 400 {
				C.t_blank()
				power_on()
				passes(0, seconds + 2, 1_000_000, false, "ends")
				done := ops()
				power_on()
				report("shutdown \${seconds} \${done}")
			}
		}
		else {
			erased, programmed := C.t_erased(), C.t_programmed()
			passes(0, 101_500, 10_000, os.args[1] == "once", net)
			println("programmed \${C.t_programmed() - programmed}")
			println("erased \${C.t_erased() - erased}")
		}
	}
}
'

// the passes of the communication thread after `from` and up to `to`, `step` us apart. Both signals change in every pass,
// or in the 100th only. The bus goes to sleep every 101.5 s, in two steps that no write is due at ("sleeps"), never
// ("awake"), or in the last two passes, 10 ms each after the one before ("ends"). A tester codes a parameter while the
// bus is awake, and again while it sleeps
const nvm_run_pass = '	mut t1 := u64(0)
	for pass in from + 1 .. to + 1 {
		ends := net == "ends" && pass > to - 2
		t1 += if ends { u64(10_000) } else { step }
		at := pass % 10_150
		was := g_nm.at
		g_nm.at = if ends {
			if pass < to { NmState.prepare_bus_sleep } else { NmState.bus_sleep }
		} else if net != "sleeps" || at < 9540 {
			NmState.normal
		} else if at < 9770 {
			NmState.prepare_bus_sleep
		} else {
			NmState.bus_sleep
		}
		if !once || pass == 100 {
			C.ioc_pub(0, u32(pass), 0)
			C.ioc_pub(1, u32(pass), 0)
		}
		g_param.wrote = net == "sleeps" && at in [5_005, 9_900]
		distance, tried, trip := g_nvm_distance_a, g_nvm_distance_t, g_nvm_trip_a
		if ends && pass == to {
			C.t_op(45) // the second step to the sleep, after a dash
		} else {
			C.t_pass()
		}'

const nvm_run_report = '		if g_nvm_distance_t != tried {
			what := if g_nvm_distance_a != distance { "wrote" } else { "refused" }
			println("\${what} \${t1 / 1000}")
		}
		if g_nvm_trip_a != trip {
			println("\${g_nm.at} \${t1 / 1000}")
		}
		step_to_sleep := g_nm.at != was && g_nm.at != .normal
		if ops().contains("E") {
			println(if step_to_sleep { "erase_step" } else { "erase_run" })
		}
		if !step_to_sleep && ops().len > most {
			most = ops().len
		}
	}
	println("most \${most}")'

// nvm_run_build: a node that keeps two signals, Distance at once and Trip at the shutdown, with at most a write of
// Distance a second; with network management or without, and so many records in a half of its journal. Built once
fn nvm_run_build(nm bool, records int) string {
	dir := os.join_path(nvm_run_dir, '${nm}_${records}')
	exe := os.join_path(dir, 'run')
	if os.exists(exe) {
		return exe
	}
	mut m := Model{}
	m.nvm.on = true
	m.nvm.min_write_ms = 1000
	m.nvm.sector_records = u32(records)
	m.nm.on = nm
	m.nvm_names = ['Distance', 'Trip']
	m.nvm_ids = {
		'Distance': u16(0x1234)
		'Trip':     u16(0x5678)
	}
	for name, persist in {
		'Distance': 'now'
		'Trip':     'shutdown'
	} {
		m.sig_of[name] = SigInfo{
			name:    name
			fields:  [SigField{'v', 'u32'}]
			persist: persist
		}
	}
	cells := {
		'Distance': 0
		'Trip':     1
	}
	mut src := nvm_run_main.split_into_lines()
	src << nvm_c_decls(m)
	src << nvm_globals(m)
	src << nvm_flash_wrappers(m)
	src << 'fn boot() {'
	src << nvm_boot_lines(m, cells)
	src << '}'
	src << nvm_flush_fn(m, cells)
	src << 'fn passes(from int, to int, step u64, once bool, net string) {'
	src << '\tmut most := 0 // the most flash operations of a pass that is no step to the sleep'
	src << nvm_comm_locals(m, cells)
	src << nvm_run_pass
	src << nvm_service(m, cells)
	coded := Model{
		...m
		params: [ParamCfg{}]
		target: TargetCfg{
			...m.target
			threadx: true
		}
	}
	src << nvm_sleep_write_lines(coded)
	src << nvm_run_report
	src << '}'
	for f, text in {
		'v.mod':  "Module { name: 'nvm_run' }\n"
		'stub.h': nvm_run_c.replace('RECORDS', records.str())
		'main.v': src.join('\n') + '\n'
	} {
		os.mkdir_all(dir) or { panic(err) }
		os.write_file(os.join_path(dir, f), text) or { panic(err) }
	}
	b := os.exec([@VEXE, '-nocache', '-enable-globals', '-cc', 'cc', '-gc', 'none', '-path',
		'${dir}|@vlib|@vmodules|${@VMODROOT}', '-o', exe, dir])
	assert b.exit_code == 0, b.output
	return exe
}

struct NvmRun {
mut:
	tried      []u64 // the time of each write of Distance, one the journal refused included, in ms
	refused    int
	trips      map[string]int // the writes of Trip in each state of the network
	programmed int            // records
	erased     int            // halves of the journal
	most       int            // the most flash operations in one pass that was no step to the sleep
	erasing    map[string]int // the passes that erased: a step to the sleep, or any other
}

fn nvm_lines(exe string, what string, network string) []string {
	r := os.exec([exe, what, network])
	assert r.exit_code == 0, r.output
	return r.output.split_into_lines()
}

fn nvm_run(exe string, changes string, network string) NvmRun {
	mut run := NvmRun{}
	for l in nvm_lines(exe, changes, network) {
		n := l.all_after(' ').int()
		match l.all_before(' ') {
			'wrote' {
				run.tried << u64(n)
			}
			'refused' {
				run.tried << u64(n)
				run.refused++
			}
			'programmed' {
				run.programmed = n
			}
			'erased' {
				run.erased = n
			}
			'most' {
				run.most = n
			}
			'erase_step', 'erase_run' {
				run.erasing[l]++
			}
			else {
				run.trips[l.all_before(' ')]++
			}
		}
	}
	return run
}

// @verifies REQ-NVM-005 REQ-NVM-007 REQ-NVM-012
fn test_a_signal_that_changes_in_every_pass_is_written_at_its_floor() {
	exe := nvm_run_build(true, 128)
	once := nvm_run(exe, 'once', 'awake')
	assert once.tried == [u64(1000)] && once.refused == 0 && once.programmed == 1

	// 101,500 changes: a write a second, and one more at each of the ten sleeps' two steps and at the parameter coded
	// in it. The shutdown's value is written with the network's sleep only. A half of the journal is erased when all it
	// has room for beside the three newest records has been written, and at a step to the sleep only
	run := nvm_run(exe, 'every', 'sleeps')
	early := []int{len: run.tried.len - 1, init: int(run.tried[index + 1] - run.tried[index])}.filter(it < 1000)
	assert early.len == 30 && run.tried.len <= 1015 + 30 && run.refused == 0
	assert run.trips['normal'] == 0 && run.trips['prepare_bus_sleep'] == 10
	assert run.programmed < 1200
	assert run.erased > 0 && run.erased * (128 - 3) <= run.programmed
	assert run.erasing == {
		'erase_step': run.erased
	}

	// with no sleep to erase in, the journal is full after its two halves: what it refuses waits a second too, and
	// writes nothing. A write costs itself and at most the two records of the other values: no pass waits for more
	full := nvm_run(exe, 'every', 'awake')
	assert full.tried == []u64{len: 1015, init: u64(index + 1) * 1000} && full.trips.len == 0
	assert full.refused > 700 && full.programmed <= 2 * 128 && full.erased == 0
	assert full.most <= 1 + 2
}

// A power cut at 128 moments of ten days' runs: a value kept at once is at most its floor and a pass old; one kept at the
// shutdown is the last one where the bus slept, written in its sleep or before, and the default where it was awake.
// @verifies REQ-NVM-009
fn test_a_power_cut_loses_what_the_policy_says() {
	exe := nvm_run_build(true, 128)
	mut asleep, mut oldest := 0, 0
	for l in nvm_lines(exe, 'cuts', 'sleeps').filter(it.starts_with('cut ')) {
		f := l.split(' ') // cut, pass, network, the start's flash operations, Distance, Trip
		at, distance, trip := f[1].int(), f[4].int(), f[5].u32()
		oldest = if at - distance > oldest { at - distance } else { oldest }
		assert at - distance <= 101, l
		if f[2] == 'bus_sleep' {
			assert trip == u32(distance), l
			asleep++
		} else if f[2] == 'normal' {
			assert trip == nvm_run_default, l
		}
		assert f[3] == '-', 'a start with network management wrote or erased: ${l}'
	}
	assert asleep >= 5 && oldest > 90
}

// An erase waits for its moment, however full a half is: a step to the sleep, and not the sleep itself. Without network
// management it is the start, and a node that starts often enough refuses nothing.
// @verifies REQ-NVM-007
fn test_an_erase_waits_for_an_erase_point() {
	small := nvm_run(nvm_run_build(true, 6), 'every', 'sleeps')
	assert small.refused > 500 && small.erasing == {
		'erase_step': 20
	}
	lines := nvm_lines(nvm_run_build(false, 128), 'cuts', 'awake')
	assert lines.filter(it.starts_with('cut ') && it.contains('E ')).len > 5
	assert lines.filter(it.starts_with('erase_') || it.starts_with('refused')).len == 0
}

// A shutdown after each of 399 run lengths, up to more than both halves hold, and on the smallest half loom2v lets these
// two signals have, which is then full at every possible record of it. Both last values are there at the next start,
// whatever was refused before.
// @verifies REQ-NVM-011 REQ-NVM-012
fn test_a_shutdown_writes_everything_before_it_erases() {
	for records in [128, 6] {
		mut full := 0
		for l in nvm_lines(nvm_run_build(true, records), 'shutdowns', 'ends').filter(it.starts_with('shutdown ')) {
			f := l.split(' ') // shutdown, seconds, the two steps' flash operations, Distance, Trip
			seconds := f[1].int()
			assert f[3].int() == seconds + 2 && f[4].int() == seconds + 2, '${records}: ${l}'
			// an erase before a value only where the run had filled both halves, and once
			first := f[2].all_before('-').all_before_last('P').count('E')
			assert first == 0 || (first == 1 && seconds > 2 * (records - 2)), '${records}: ${l}'
			full += first
		}
		assert full == 399 - 2 * (records - 2) - 1, '${records}: ${full}'
	}
}

// An application's write ends at the signal's cell: of the generated functions only the start, the communication thread
// and its flush name the journal.
// @verifies REQ-NVM-012
fn test_no_application_thread_waits_for_the_journal() {
	for ex in ['s32k358_threadx', 'linux_two_core'] {
		glue := os.read_file(os.join_path(@VMODROOT, 'examples', ex, 'gen', 'loom_gen.v')) or { panic(err) }
		fns := glue.replace('\npub fn ', '\nfn ').split('\nfn ')[1..]
		using := fns.filter(it.contains('g_nvm.') || it.contains('nvm_flush(')).map(it.all_before('('))
		assert using == ['comm_thread_entry', 'nvm_flush', 'boot'], ex
	}
}
