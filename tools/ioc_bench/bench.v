// ioc_bench — measure the signal cells under concurrent access from two cores, and check for torn
// reads. Writer on core 0, reader on core 1. The two forms of a cell: one word (a signal of at most
// 4 bytes) and the triple buffer (anything wider), as boards/common/iocb.c picks them. Reports ns/op
// and tear count (must be 0 = consistent snapshots).
//
//   v -prod run tools/ioc_bench/bench.v
module main

import osal

// The boards' signal cells (boards/common/iocb.c), which the host compiles too.
fn C.iocb_cfg(i32, u16)
fn C.iocb_pub(i32, voidptr)
fn C.iocb_get_ever(i32, voidptr) i32

// A wide signal record (~64 B): multiple fields that must stay mutually
// consistent. The reader checks the cross-field invariant to detect tearing.
struct Rec {
mut:
	seq u64
	a   u32
	b   u32
	c   u32
	pad [40]u8
}

// A small one, which fits a word: two fields that must stay mutually consistent.
struct Small {
mut:
	seq u16
	inv u16
}

const run_us = u64(1_000_000)

// the cell under test, by its id
enum Cell {
	word
	triple
}

fn fill(mut r Rec, n u64) {
	r.seq = n
	r.a = u32(n)
	r.b = u32(n) * 2 + 1
	r.c = u32(n) * 3 + 2
	r.pad[0] = u8(n)
}

// consistent reports whether a read record is internally coherent (not torn).
fn consistent(r Rec) bool {
	return r.a == u32(r.seq) && r.b == u32(r.seq) * 2 + 1 && r.c == u32(r.seq) * 3 + 2
		&& r.pad[0] == u8(r.seq)
}

struct Res {
	ops  u64
	tear u64
}

fn run(cell Cell, pace_us u64) Res {
	wt := spawn fn (cell Cell, pace_us u64) u64 {
		osal.pin_to_core(0)
		mut r := Rec{}
		mut s := Small{}
		deadline := osal.now_us() + run_us
		mut n := u64(0)
		for osal.now_us() < deadline {
			n++
			if cell == .word {
				s.seq = u16(n)
				s.inv = u16(~s.seq)
				C.iocb_pub(int(cell), &s)
			} else {
				fill(mut r, n)
				C.iocb_pub(int(cell), &r)
			}
			if pace_us > 0 {
				osal.sleep_us(pace_us) // periodic writer, like a real signal cycle
			}
		}
		return n
	}(cell, pace_us)

	rt := spawn fn (cell Cell) Res {
		osal.pin_to_core(1)
		mut r := Rec{}
		mut s := Small{}
		deadline := osal.now_us() + run_us
		mut n := u64(0)
		mut tear := u64(0)
		for osal.now_us() < deadline {
			if cell == .word {
				if C.iocb_get_ever(int(cell), &s) != 0 && s.inv != u16(~s.seq) {
					tear++
				}
			} else if C.iocb_get_ever(int(cell), &r) != 0 && !consistent(r) {
				tear++
			}
			n++
		}
		return Res{n, tear}
	}(cell)

	wt.wait()
	rr := rt.wait()
	return rr
}

fn report(name string, r Res) {
	ns := f64(run_us * 1000) / f64(r.ops)
	println('  ${name:-12}: ${r.ops:12} reads  (${ns:6.2} ns/op)  torn=${r.tear}')
}

fn main() {
	C.iocb_cfg(int(Cell.word), u16(sizeof(Small)))
	C.iocb_cfg(int(Cell.triple), u16(sizeof(Rec)))
	println('signal cells, 2 pinned cores, 1s/side:')
	println(' saturated writer (worst case):')
	report('word, 4 B', run(.word, 0))
	report('triple, ${sizeof(Rec)} B', run(.triple, 0))
	println(' paced writer @100us (realistic "signals at intervals"):')
	report('word, 4 B', run(.word, 100))
	report('triple, ${sizeof(Rec)} B', run(.triple, 100))
}
