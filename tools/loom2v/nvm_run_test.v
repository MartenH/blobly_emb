module main

import os

// The generated persistence code compiled and run: the start, the service of the communication thread and its flush, as
// loom2v emits them, with the real journal (nvm/) on a flash in memory. The passes, the clock, the application's writes
// and the network's sleep are the test's.

const nvm_run_c = '#include <stdint.h>
#include <string.h>

#define T_HALF 4096u /* 128 records */
static uint8_t t_flash[2 * T_HALF];
static uint32_t t_cell[2];
static int t_erases, t_programs, t_no_erase;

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
static inline void t_begin(void) {
	memset(t_flash, 0xFF, sizeof(t_flash));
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
fn C.t_begin()
fn C.t_erased() i32
fn C.t_programmed() i32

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

fn main() {
	C.t_begin()
	boot()
	erased, programmed := C.t_erased(), C.t_programmed()
	passes(os.args[1] == "once", os.args[2] == "sleeps")
	println("programmed \${C.t_programmed() - programmed}")
	println("erased \${C.t_erased() - erased}")
}
'

// a pass every 10 ms for 1015 s. Both signals change in every pass, or in the 100th only; the bus goes to sleep every
// 101.5 s, in two steps that no write is due at, or never. A tester codes a parameter while the bus is awake, and again
// while it sleeps
const nvm_run_pass = '	mut t1 := u64(0)
	for pass in 1 .. 101_501 {
		t1 += 10_000
		at := pass % 10_150
		g_nm.at = if !sleeps || at < 9540 {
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
		g_param.wrote = sleeps && at in [5_005, 9_900]
		distance, tried, trip := g_nvm_distance_a, g_nvm_distance_t, g_nvm_trip_a'

const nvm_run_report = '		if g_nvm_distance_t != tried {
			what := if g_nvm_distance_a != distance { "wrote" } else { "refused" }
			println("\${what} \${t1 / 1000}")
		}
		if g_nvm_trip_a != trip {
			println("\${g_nm.at} \${t1 / 1000}")
		}
	}'

// nvm_run_build: a node that keeps two signals, Distance at once and Trip at the shutdown, with at most a write of
// Distance a second
fn nvm_run_build(dir string) string {
	mut m := Model{}
	m.nvm.on = true
	m.nvm.min_write_ms = 1000
	m.nvm.sector_records = 128
	m.nm.on = true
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
	src << 'fn passes(once bool, sleeps bool) {'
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
		'stub.h': nvm_run_c
		'main.v': src.join('\n') + '\n'
	} {
		os.mkdir_all(dir) or { panic(err) }
		os.write_file(os.join_path(dir, f), text) or { panic(err) }
	}
	exe := os.join_path(dir, 'run')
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
}

fn nvm_run(exe string, changes string, network string) NvmRun {
	r := os.exec([exe, changes, network])
	assert r.exit_code == 0, r.output
	mut run := NvmRun{}
	for l in r.output.split_into_lines() {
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
			else {
				run.trips[l.all_before(' ')]++
			}
		}
	}
	return run
}

// @verifies REQ-NVM-005
fn test_a_signal_that_changes_in_every_pass_is_written_at_its_floor() {
	dir := os.join_path(os.vtmp_dir(), 'nvm_run_${os.getpid()}')
	exe := nvm_run_build(dir)
	defer {
		os.rmdir_all(dir) or {}
	}
	once := nvm_run(exe, 'once', 'awake')
	assert once.tried == [u64(1000)] && once.refused == 0 && once.programmed == 1

	// 101,500 changes: a write a second, and one more at each of the ten sleeps' two steps and at the parameter coded
	// in it. The shutdown's value is written with the network's sleep only. A half of the journal is erased when all it
	// has room for beside the three newest records has been written
	run := nvm_run(exe, 'every', 'sleeps')
	early := []int{len: run.tried.len - 1, init: int(run.tried[index + 1] - run.tried[index])}.filter(it < 1000)
	assert early.len == 30 && run.tried.len <= 1015 + 30 && run.refused == 0
	assert run.trips['normal'] == 0 && run.trips['prepare_bus_sleep'] == 10
	assert run.programmed < 1200
	assert run.erased > 0 && run.erased * (128 - 3) <= run.programmed

	// with no sleep to erase in, the journal is full after its two halves: what it refuses waits a second too, and
	// writes nothing
	full := nvm_run(exe, 'every', 'awake')
	assert full.tried == []u64{len: 1015, init: u64(index + 1) * 1000} && full.trips.len == 0
	assert full.refused > 700 && full.programmed <= 2 * 128 && full.erased == 0
}
