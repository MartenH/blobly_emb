// Backend harness: a self-contained FB (inline) running on the OSAL backend
// across two AMP partitions. Same V source builds on POSIX (make demo) or
// ThreadX (make demo-threadx). Independent of any example so it always builds.
module main

import osal
import loom

// The boards' signal cells (boards/common/iocb.c), which the host compiles too.
fn C.iocb_cfg(i32, u16)
fn C.iocb_pub(i32, voidptr)
fn C.iocb_get(i32, voidptr)
fn C.iocb_get_ever(i32, voidptr) i32

const ch_speed = 0
const ch_over = 1
const ch_ctrl = 2
const ch_result = 3

struct FilteredSpeed {
mut:
	kph   u16
	valid bool
}

struct Overspeed {
mut:
	active bool
}

struct Ctrl {
mut:
	stop u8
}

struct Result {
mut:
	first_on int
	on_count u32
}

// A minimal FB: overspeed threshold.
struct OverspeedDetector {
mut:
	active bool
}

fn (mut fb OverspeedDetector) on_10ms(inp FilteredSpeed) Overspeed {
	fb.active = inp.valid && inp.kph > 120
	return Overspeed{
		active: fb.active
	}
}

struct AppState {
mut:
	det OverspeedDetector
}

fn app_tick(ctx voidptr) {
	mut st := unsafe { &AppState(ctx) }
	mut speed := FilteredSpeed{}
	C.iocb_get(ch_speed, &speed)
	mut over := st.det.on_10ms(speed)
	C.iocb_pub(ch_over, &over)
}

fn partition_app(_ i32, _ voidptr) {
	mut st := AppState{}
	mut sched := loom.Scheduler{}
	sched.every(10_000, app_tick, &st)
	for {
		sched.run(osal.now_us())
		mut c := Ctrl{}
		if C.iocb_get_ever(ch_ctrl, &c) != 0 && c.stop != 0 {
			break
		}
		osal.sleep_us(5000)
	}
}

fn partition_io(_ i32, _ voidptr) {
	mut first_on := -1
	mut on_count := 0
	for cycle in 0 .. 30 {
		mut fs := FilteredSpeed{
			kph:   u16(cycle * 10)
			valid: true
		}
		C.iocb_pub(ch_speed, &fs)
		osal.sleep_us(30000)
		mut ov := Overspeed{}
		if C.iocb_get_ever(ch_over, &ov) != 0 && ov.active {
			on_count++
			if first_on < 0 {
				first_on = cycle * 10
			}
		}
	}
	mut res := Result{
		first_on: first_on
		on_count: u32(on_count)
	}
	C.iocb_pub(ch_result, &res)
	mut c := Ctrl{
		stop: 1
	}
	C.iocb_pub(ch_ctrl, &c)
}

fn main() {
	osal.ioc_shared_init()
	// each cell's storage, before the fork: the pool is shared, and so is its bookkeeping
	C.iocb_cfg(ch_speed, u16(sizeof(FilteredSpeed)))
	C.iocb_cfg(ch_over, u16(sizeof(Overspeed)))
	C.iocb_cfg(ch_ctrl, u16(sizeof(Ctrl)))
	C.iocb_cfg(ch_result, u16(sizeof(Result)))
	backend := $if threadx ? { 'ThreadX' } $else { 'POSIX' }
	println('OverspeedDetector FB on ${backend} AMP (real Loom, inline FB):')
	pid_io := osal.start_core(0, partition_io, unsafe { nil })
	pid_app := osal.start_core(1, partition_app, unsafe { nil })
	osal.wait_core(pid_io)
	osal.wait_core(pid_app)
	mut res := Result{
		first_on: -1
	}
	C.iocb_get(ch_result, &res)
	println('  overspeed first active at kph=${res.first_on} (expect 130 = first >120), count=${res.on_count}')
}
