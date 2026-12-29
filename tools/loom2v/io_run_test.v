module main

import os
import toml
import tools.ecumodel

// The io thread and the start of the points as they are generated (gen_io.v), compiled and run on the PC with a
// clock, a kernel and a driver of the test's own: how long the thread may sleep, and what a refused point stops.

// A sleep of the kernel's ends on a tick, as tx_thread_sleep's does. One read of the clock, the t_bad-th, is wrong
// by t_off. Each sleep is printed, and each serve with the time it began at; a serve takes 3 ms.
const io_run_c = '
#pragma once
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/time.h>
#include <unistd.h>
static uint64_t t_now;
static long long t_off;
static int t_bad, t_reads, t_serves, t_last;
static uint64_t board_now_us(void) { return ++t_reads == t_bad ? t_now + (uint64_t)t_off : t_now; }
static void t_slept(uint64_t us) {
	printf("sleep %llu\\n", (unsigned long long)us);
	if (us > 60000000u) exit(0); /* over a minute: what comes after it is of no interest */
}
static uint32_t _tx_thread_sleep(uint32_t ticks) {
	t_slept(ticks * 1000ull);
	t_now = (t_now / 1000u + ticks) * 1000u;
	return 0;
}
static void t_sleep_us(uint64_t us) {
	t_slept(us);
	t_now += us;
}
static int32_t t_serve(void) {
	printf("serve %llu\\n", (unsigned long long)t_now);
	t_now += 3000u;
	if (++t_serves == t_last) exit(0);
	return 0;
}
static int32_t ioc_get_ever(int32_t cell, uint32_t *a, uint32_t *b) { (void)cell; (void)a; (void)b; return t_serve(); }
static int32_t iocb_get_ever(int32_t cell, void *v) { (void)cell; (void)v; return t_serve(); }
static void t_begin(uint64_t start, int bad, long long off, int serves) {
	t_now = start;
	t_bad = bad;
	t_off = off;
	t_last = serves;
}
static uint32_t *t_faults;
static void t_halted(int sig) {
	(void)sig;
	printf("halted, faults %u\\n", (unsigned)*t_faults);
	fflush(stdout);
	_exit(0);
}
/* what has not ended after a fifth of a second of its own time is halted: the halt is a loop, and a process that
 * waits for a processor uses none */
static void t_watch(uint32_t *faults) {
	struct itimerval t = {{0, 0}, {0, 200000}};
	t_faults = faults;
	setvbuf(stdout, NULL, _IONBF, 0);
	signal(SIGVTALRM, t_halted);
	setitimer(ITIMER_VIRTUAL, &t, NULL);
}
'

const io_run_driver = 'module io

__global t_refused string

pub fn cfg(ch int, name string, pin string, output bool, init u32, active_low int, kind int, param u32) bool {
	println("cfg \${name}")
	return name != t_refused
}

pub fn start() bool {
	println("start")
	return t_refused != "start"
}

pub fn gpio_write(ch int, level bool) {
}
'

const io_run_osal = 'module osal

fn C.board_now_us() u64
fn C.t_sleep_us(u64)

pub fn now_us() u64 {
	return C.board_now_us()
}

pub fn sleep_us(us u64) {
	C.t_sleep_us(us)
}

pub fn pin_to_core(core int) {
}
'

const io_run_main = '@[has_globals]
module main

import os
import driver.io
import osal
import sig
import loom

#include "@DIR/stub.h"

fn C.board_now_us() u64
fn C._tx_thread_sleep(u32) u32
fn C.ioc_get_ever(i32, &u32, &u32) i32
fn C.iocb_get_ever(i32, voidptr) i32
fn C.t_begin(u64, i32, i64, i32)
fn C.t_watch(&u32)

const lamp_ch = 0

__global io_startup_faults u32

fn main() {
	if os.args[1] == "boot" {
		t_refused = os.args[2]
		C.t_watch(&io_startup_faults)
		boot()
		println("app, faults \${io_startup_faults}")
		return
	}
	C.t_begin(os.args[2].u64(), i32(os.args[3].int()), os.args[4].i64(), 8)
	if os.args[1] == "target" {
		io_thread_entry(0)
	} else {
		partition_io()
	}
}
'

// io_run_build: the thread of a node with one output every 10 ms, a target's and a host's, and the start of a node
// with three outputs, in one program
fn io_run_build(dir string) string {
	mut m := Model{}
	m.sig_of['Lamp'] = SigInfo{
		name:      'Lamp'
		val_field: 'on'
		val_type:  'bool'
	}
	m.host_cells = [ecumodel.HostCell{
		sig:  'Lamp'
		name: 'lamp_ch'
	}]
	lamp := IoPoint{
		name:      'Lamp'
		pin:       'PB0'
		kind:      'gpio'
		period_ms: 10
		output:    true
	}
	m.io_points = [lamp]
	cells := {
		'Lamp': 0
	}
	mut src := io_run_main.split_into_lines()
	src << emit_io_target_entry(m, toml.parse_text('') or { panic(err) }, cells, false, 0)
	src << emit_partition_io(m, [])
	fan := IoPoint{
		...lamp
		name:    'Fan'
		pin:     'PE9'
		kind:    'pwm'
		freq_hz: 20000
		ch:      1
	}
	m.io_points = [lamp, fan, IoPoint{
		...lamp
		name: 'Horn'
		ch:   2
	}]
	src << 'fn boot() {'
	src << emit_io_target_boot(m, cells)
	src << '}'
	for f, text in {
		'v.mod':          "Module { name: 'io_run' }\n"
		'stub.h':         io_run_c
		'driver/io/io.v': io_run_driver
		'osal/osal.v':    io_run_osal
		'sig/sig.v':      'module sig\n\npub struct Lamp {\npub mut:\n\ton bool\n}\n'
		'main.v':         src.join('\n') + '\n'
	} {
		p := os.join_path(dir, f)
		os.mkdir_all(os.dir(p)) or { panic(err) }
		os.write_file(p, text) or { panic(err) }
	}
	exe := os.join_path(dir, 'run')
	b := os.exec([@VEXE, '-nocache', '-enable-globals', '-cc', 'cc', '-gc', 'none', '-path',
		'${dir}|@vlib|@vmodules|${@VMODROOT}', '-o', exe, dir])
	assert b.exit_code == 0, b.output
	return exe
}

fn io_run(exe string, args []string) string {
	mut cmd := [exe]
	cmd << args
	r := os.exec(cmd)
	assert r.exit_code == 0, '${args}: ${r.output}'
	return r.output
}

struct IoPacing {
	longest u64   // the longest sleep, us
	gaps    []u64 // between a serve and the next
}

fn pacing_of(out string) IoPacing {
	mut longest := u64(0)
	mut gaps := []u64{}
	mut last := u64(0)
	for l in out.split_into_lines() {
		us := l.all_after(' ').u64()
		if l.starts_with('sleep ') {
			if us > longest {
				longest = us
			}
		} else if l.starts_with('serve ') {
			if last != 0 {
				gaps << us - last
			}
			last = us
		}
	}
	return IoPacing{longest, gaps}
}

const io_run_exe = os.join_path(os.vtmp_dir(), 'io_run_${os.getpid()}')

fn testsuite_begin() {
	io_run_build(io_run_exe)
}

fn testsuite_end() {
	os.rmdir_all(io_run_exe) or {}
}

// The cadence is the period, though a serve takes a third of it; and no sleep is longer than a period, whichever
// read of the clock is wrong by more than an hour, either way. Such a read costs a period at most.
// @verifies REQ-IO-024
fn test_no_sleep_of_the_io_thread_is_longer_than_its_period() {
	exe := os.join_path(io_run_exe, 'run')
	for emitted in ['target', 'host'] {
		for start in ['5000000000', '5000000300'] {
			clean := pacing_of(io_run(exe, [emitted, start, '0', '0']))
			assert clean.longest <= 10000
			assert clean.gaps == []u64{len: 7, init: 10000}, '${emitted}: ${clean.gaps}'
			for bad in 1 .. 10 {
				for off in ['4000000000', '-4000000000'] {
					p := pacing_of(io_run(exe, [emitted, start, bad.str(), off]))
					what := '${emitted}, read ${bad} wrong by ${off} us: ${p}'
					assert p.longest <= 10000, what
					assert p.gaps.len == 7, what
					assert p.gaps.all(it <= 20000), what
					assert p.gaps[5..] == [u64(10000), 10000], what
				}
			}
		}
	}
}

// An output the driver refuses, where it is declared or at the start (a PWM pad with no timer, a carrier its timer
// cannot make), is counted and halts the node before any application thread, with every other point declared and
// the driver started.
// @verifies REQ-IO-022
fn test_a_refused_output_halts_the_node_before_the_application() {
	exe := os.join_path(io_run_exe, 'run')
	declared := 'cfg Lamp\ncfg Fan\ncfg Horn\nstart\n'
	assert io_run(exe, ['boot', 'none']) == declared + 'app, faults 0\n'
	for refused in ['Lamp', 'Fan', 'Horn', 'start'] {
		assert io_run(exe, ['boot', refused]) == declared + 'halted, faults 1\n', refused
	}
}
