module mpumap

import os

// What the tests of the boards' protection maps share: a board's MPU table as its compiler sees it
// (mpu_map.h) and as the MPU reads it, the linker scripts' memories, and the S32K358's blocks of registers.

const repo = @VMODROOT
const nxp = os.join_path(repo, 'third_party/hal_nxp/s32/drivers/s32k3/BaseNXP')

struct Region {
	base u64
	size u64
	rasr u32
}

struct Map {
	regions []Region
	fence   bool // what no region covers is closed, not left to the processor's default map
}

struct Rights {
	read  bool
	write bool
	exec  bool
}

struct Case {
	board string
	defs  []string // what picks the core's part of the map
	lds   []string
}

// output_of: the lines that a C program prints, built for the host with these arguments
fn output_of(src string, args []string) []string {
	dir := os.join_path(os.vtmp_dir(), 'mpumap_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	c, exe := os.join_path(dir, 'map.c'), os.join_path(dir, 'map')
	os.write_file(c, src) or { panic(err) }
	mut cmd := ['cc', '-Wall', '-Werror', c, '-o', exe]
	cmd << args
	built := os.exec(cmd)
	assert built.exit_code == 0, built.output
	ran := os.exec([exe])
	assert ran.exit_code == 0, ran.output
	return ran.output.trim_space().split_into_lines()
}

// map_of: the board's table as its compiler sees it
fn map_of(c Case, count int) Map {
	mut args := ['-DMCU_MPU_REGIONS=${count}', '-I${repo}/boards/common', '-I${repo}/boards/${c.board}']
	args << c.defs.map('-D${it}')
	lines := output_of('#include <stdio.h>
#include "mpu.h"
#include "bootmap.h"
#include "mpu_map.h"
int main(void) {
	for (unsigned i = 0; i < sizeof g_mpu_map / sizeof g_mpu_map[0]; i++)
		printf("%u %u\\n", (unsigned)g_mpu_map[i].base, (unsigned)g_mpu_map[i].rasr);
#ifdef MPU_FENCE
	printf("fence\\n");
#endif
	return 0;
}
',
		args)
	return Map{
		regions: lines.filter(it != 'fence').map(region(it.all_before(' ').u64(), it.all_after(' ').u32()))
		fence:   'fence' in lines
	}
}

fn region(base u64, rasr u32) Region {
	return Region{
		base: base
		size: u64(1) << (((rasr >> 1) & 31) + 1)
		rasr: rasr
	}
}

// rights: what the platform's code may do at an address: the last region that covers it decides. None where
// that is the processor's default map
fn rights(map_ Map, addr u64) ?Rights {
	r := deciding(map_, addr) or { return if map_.fence { ?Rights(Rights{}) } else { none } }
	ap := (r.rasr >> 24) & 7
	return Rights{
		read:  ap != 0
		write: ap in [u32(1), 3]
		exec:  ap != 0 && r.rasr & (1 << 28) == 0
	}
}

// app_rights: what application code may do there, which has no privileges: where no region covers an
// address, nothing
fn app_rights(map_ Map, addr u64) Rights {
	r := deciding(map_, addr) or { return Rights{} }
	ap := (r.rasr >> 24) & 7
	return Rights{
		read:  ap in [u32(3), 6]
		write: ap == 3
		exec:  ap in [u32(3), 6] && r.rasr & (1 << 28) == 0
	}
}

fn deciding(map_ Map, addr u64) ?Region {
	mut got := ?Region(none)
	for r in map_.regions {
		// one of the region's eight parts, which it may leave out
		if addr < r.base || addr >= r.base + r.size || (r.rasr >> (8 + (addr - r.base) / (r.size / 8))) & 1 == 1 {
			continue
		}
		assert (r.rasr >> 24) & 7 in [u32(0), 1, 3, 5, 6], 'an access right the test does not know: ${r}'
		got = r
	}
	return got
}

// memories: the linker script's MEMORY lines, name to (origin, length); a length of 0 where the script
// computes it
fn memories(ld string) map[string][]u64 {
	src := os.read_file(ld) or { panic(err) }
	mut out := map[string][]u64{}
	for line in src.all_after('MEMORY').all_before('}').split_into_lines() {
		if !line.contains('ORIGIN') {
			continue
		}
		name := line.trim_space().all_before(' ')
		origin := line.all_after('ORIGIN').all_after('=').all_before(',').all_after_last(':').trim_space()
		length := if line.contains('LENGTH') {
			line.all_after('LENGTH').all_after('=').trim_space().all_before(' ')
		} else {
			''
		}
		out[name] = [number(origin), number(length)]
	}
	return out
}

fn number(s string) u64 {
	return if s.ends_with('K') { s.trim_right('K').u64() * 1024 } else { s.u64() }
}

// states: a board.mk variable's number
fn states(board string, name string) int {
	mk := os.read_file(os.join_path(repo, 'boards', board, 'board.mk')) or { panic(err) }
	line := mk.split_into_lines().filter(it.all_before(':=').trim_space() == name)
	assert line.len == 1, '${board}/board.mk states ${name} ${line.len} times'
	return line[0].all_after(':=').trim_space().int()
}

// second_core: the image of a core that runs beside the main one, which keeps the journal, the flash and
// the clocks
fn second_core(c Case) bool {
	return 'CORE_CM4' in c.defs || 'BOARD_SATELLITE' in c.defs
}

fn count_of(c Case) int {
	return states(c.board, if 'CORE_CM4' in c.defs { 'MCU_MPU_REGIONS_SAT' } else { 'MCU_MPU_REGIONS' })
}

// register_blocks: every block of registers of the S32K358, by name, as the register headers have them
// (make deps-cmsis), but for those inside a core
fn register_blocks() map[string]u64 {
	dir := os.join_path(nxp, 'header')
	mut out := map[string]u64{}
	for f in os.ls(dir) or { panic('${err}: make deps-cmsis fetches the register headers') } {
		for line in os.read_lines(os.join_path(dir, f)) or { panic(err) } {
			if !line.starts_with('#define IP_') || !line.all_before(' (').trim_space().ends_with('_BASE') {
				continue
			}
			at := line.all_after('(').all_before('u)').u64()
			if at < 0xE0000000 {
				out[line.all_after('#define IP_').all_before('_BASE ')] = at
			}
		}
	}
	assert out.len > 100, '${dir}: ${out.len} blocks of registers'
	return out
}
