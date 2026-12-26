module main

import os

// The memory map every image runs under (boards/<board>/mpu_map.h, docs/memory-protection.md "The
// map"), read as the MPU reads it and held against the board's linker scripts: what they call flash
// is executed and never written, what they call RAM is written and never executed.

const repo = @VMODROOT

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

const cases = [
	Case{'h723', [], ['bare.ld', 'threadx.ld']},
	Case{'h735dk', [], ['bare.ld', 'threadx.ld']},
	Case{'h755zi', ['CORE_CM7'], ['bare.ld', 'threadx.ld']},
	Case{'h755zi', ['CORE_CM4'], ['cm4_bare.ld', 'cm4_threadx.ld']},
	// CM7_2's image, whose map is CM7_0's without the block of code that runs from RAM: that row is
	// a linker address, which only the image has (its size and place: an ASSERT in the scripts)
	Case{'s32k358frdm', ['BOARD_SATELLITE'], ['bare.ld', 'threadx.ld', 'threadx_cm7_2.ld']},
	Case{'sim_m7', ['BOARD_BEHIND_BOOT'], ['threadx.ld']},
	Case{'sim_m7', [], ['bare.ld']},
]

// map_of: the board's table as its compiler sees it
fn map_of(c Case, count int) Map {
	dir := os.join_path(os.vtmp_dir(), 'mpumap_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'map.c')
	exe := os.join_path(dir, 'map')
	os.write_file(src, '#include <stdio.h>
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
') or {
		panic(err)
	}
	defs := c.defs.map('-D${it}').join(' ')
	built := os.execute('cc -DMCU_MPU_REGIONS=${count} ${defs} -I${repo}/boards/common -I${repo}/boards/${c.board} ${src} -o ${exe}')
	assert built.exit_code == 0, built.output
	ran := os.execute(exe)
	assert ran.exit_code == 0
	lines := ran.output.trim_space().split_into_lines()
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

fn count_of(c Case) int {
	return states(c.board, if 'CORE_CM4' in c.defs { 'MCU_MPU_REGIONS_SAT' } else { 'MCU_MPU_REGIONS' })
}

fn test_every_board_is_here() {
	for b in os.ls(os.join_path(repo, 'boards')) or { panic(err) } {
		if b == 'linux' {
			continue // a process: Linux's page tables, no MPU and no linker script (boards/linux/board.c)
		}
		if os.is_file(os.join_path(repo, 'boards', b, 'board.mk')) {
			assert cases.any(it.board == b), '${b} has no case here'
			lds := os.ls(os.join_path(repo, 'boards', b)) or { panic(err) }
			for ld in lds.filter(it.ends_with('.ld')) {
				assert cases.any(it.board == b && ld in it.lds), '${b}/${ld} is held against no map'
			}
		}
	}
}

// 16 regions leave one for the running thread's application memory; 8 do not, and app_call.c refuses them
fn test_a_region_is_one_the_mpu_takes_and_the_table_leaves_room_for_the_others() {
	for c in cases {
		count := count_of(c)
		assert count in [8, 16], c.str()
		got := map_of(c, count).regions
		others := if count == 16 { 3 } else { 2 }
		assert got.len >= 4 && got.len <= count - others, '${c}: ${got.len} regions of ${count}, ${others} of them the guards and application memory'
		for r in got {
			assert r.rasr & 1 == 1 && r.size >= 32, '${c}: ${r}'
			assert r.base % r.size == 0, '${c}: region at 0x${r.base:x} is not aligned to its size'
			parts := (r.rasr >> 8) & 0xFF
			assert parts == 0 || (parts < 0xFF && r.size >= 256), '${c}: ${r}: parts of a region this size are not left out'
		}
	}
}

// @verifies REQ-MPU-005
fn test_the_map_follows_the_linker_scripts() {
	for c in cases {
		got := map_of(c, count_of(c))
		for ld in c.lds {
			mem := memories(os.join_path(repo, 'boards', c.board, ld))
			assert 'FLASH' in mem && 'RAM' in mem, '${c.board}/${ld}: ${mem}'
			for name, m in mem {
				last := m[0] + if m[1] > 0 { m[1] - 1 } else { 0 }
				// a program behind the boot manager starts above it: its own code is at APP_BASE
				first := if name == 'FLASH' && c.defs == ['BOARD_BEHIND_BOOT'] { u64(0x20000) } else { m[0] }
				want := if name == 'FLASH' {
					Rights{true, false, true}
				} else {
					Rights{true, true, false}
				}
				for addr in [first, if last > first { last } else { first }] {
					r := rights(got, addr) or {
						assert false, '${c.board}/${ld}: no region covers ${name} at 0x${addr:x}'
						continue
					}
					assert r == want, '${c.board}/${ld}: ${name} at 0x${addr:x}: ${r}'
				}
			}
		}
	}
}

// The map itself gives application code its constants and its code, and no memory: what it may write is the
// one region mpu.c opens for its thread. What no region covers, a peripheral, is closed to it.
// @verifies REQ-MPU-011
fn test_application_code_reaches_flash_alone() {
	for c in cases {
		got := map_of(c, count_of(c))
		for ld in c.lds {
			for name, m in memories(os.join_path(repo, 'boards', c.board, ld)) {
				last := m[0] + if m[1] > 0 { m[1] - 1 } else { 0 }
				if name == 'FLASH' {
					code := if c.defs == ['BOARD_BEHIND_BOOT'] { u64(0x20000) } else { last }
					assert app_rights(got, code) == Rights{true, false, true}, '${c.board}/${ld}: ${name}'
				} else {
					assert app_rights(got, m[0]) == Rights{} && app_rights(got, last) == Rights{}, '${c.board}/${ld}: ${name}'
				}
			}
		}
		if 'CORE_CM4' !in c.defs {
			bm := os.read_file(os.join_path(repo, 'boards', c.board, 'bootmap.h')) or { panic(err) }
			assert app_rights(got, bm.all_after('#define NVM_A_ADDR ').all_before('u').u64()) == Rights{}, '${c}: the journal'
		}
		for addr in [u64(0x40000000), 0x58024400, 0xE000ED94] {
			assert app_rights(got, addr) == Rights{}, '${c}: 0x${addr:x}'
		}
	}
}

fn test_address_0_is_closed_and_unlisted_flash_is_read_only() {
	for c in cases {
		got := map_of(c, count_of(c))
		if c.board == 'sim_m7' && c.defs.len == 0 {
			continue // the one image that lies at address 0
		}
		for addr in [u64(0), 4, 0xFFFC] {
			assert rights(got, addr)? == Rights{}, '${c}: 0x${addr:x}'
		}
		// the chip's own constants, which a fenced core does not get either
		assert rights(got, 0x1FF00000)? == Rights{!got.fence, false, false}, c.str()
	}
}

// The core with too few regions to separate its threads is fenced in as a whole: beside its own code and RAM
// it reaches the shared memory, of which it writes its own half, and the semaphore block. Everything else is
// closed to the platform's code as well, and one region is left.
// @verifies REQ-MPU-018
fn test_a_core_with_8_regions_is_fenced() {
	for c in cases {
		count := count_of(c)
		got := map_of(c, count)
		assert got.fence == (count == 8), '${c}: ${count} regions'
		if !got.fence {
			continue
		}
		assert c.board == 'h755zi' && c.defs == ['CORE_CM4'], '${c}: say below what this core reaches'
		assert got.regions.len == count - 3, 'one region is left for one block of registers'
		open, read := Rights{true, true, false}, Rights{true, false, false}
		for addr, want in {
			u64(0x08000000): Rights{} // the Cortex-M7's program
			0x080FFFFC:      Rights{}
			0x08100000:      Rights{true, false, true}
			0x081BFFFC:      Rights{true, false, true}
			0x081C0000:      Rights{} // the journal
			0x081FFFFC:      Rights{}
			0x10040000:      Rights{} // SRAM3, the ADC's
			0x20000000:      Rights{} // the Cortex-M7's RAM
			0x24000000:      Rights{}
			0x30000000:      Rights{}
			0x38000000:      read // the shared memory, the owner's half
			0x38007FFC:      read
			0x38008000:      open // and this core's
			0x3800FFFC:      open
			0x38010000:      Rights{}
			0x38800000:      Rights{} // the backup RAM
			0x40020000:      Rights{} // DMA1
			0x4000A000:      Rights{} // FDCAN1
			0x40024400:      Rights{} // the flash cache of this core, set up before
			0x52002000:      Rights{} // the flash controller
			0x58024400:      Rights{} // clocks
			0x58024800:      Rights{} // power
			0x58026400:      open // HSEM
			0x580264FC:      open
			0x58026500:      Rights{} // its interrupt enables and its key
		} {
			assert rights(got, addr)? == want, '${c}: 0x${addr:x}'
		}
	}
}

// The list the build names a closed address by (scripts/check_fence.sh) says what the map does: what is on
// it is closed, and no peripheral that is closed is missing.
// @verifies REQ-MPU-019
fn test_what_the_fence_closes_has_a_name() {
	c := cases.filter('CORE_CM4' in it.defs)[0]
	got := map_of(c, count_of(c))
	list := os.read_lines(os.join_path(repo, 'boards', c.board, 'closed.txt')) or { panic(err) }
	mut named := []u64{}
	for line in list.filter(!it.starts_with('#')) {
		from, to := '0x${line.fields()[0]}'.u64(), '0x${line.fields()[1]}'.u64()
		assert from < to && line.fields().len > 2, line
		for addr in [from, to & ~u64(3)] {
			assert rights(got, addr)? == Rights{}, '0x${addr:x} is open: ${line}'
		}
		for k := from & ~u64(0x3FF); k <= to; k += 0x400 {
			named << k
		}
	}
	// the start of every block of registers of the chip (RM0399, table 8)
	for block in [u64(0x40000000), 0x40004400, 0x4000A000, 0x4000AC00, 0x40010000, 0x40013000, 0x40020000,
		0x40020400, 0x40022000, 0x40024400, 0x40028000, 0x40040000, 0x40080000, 0x48020000, 0x48021800,
		0x50000000, 0x52000000, 0x52001000, 0x52002000, 0x52005000, 0x52007000, 0x58000000, 0x58004800,
		0x58020000, 0x58024400, 0x58024800, 0x58025400, 0x58026000, 0x58027000] {
		assert rights(got, block)? == Rights{}
		assert block in named, '0x${block:x} is closed and has no name'
	}
}

// the journal is written: by stores where the flash is programmed so, and there alone
fn test_the_journal_is_written_as_the_board_writes_it() {
	for c in cases {
		if 'CORE_CM4' in c.defs {
			continue // has no journal
		}
		got := map_of(c, count_of(c))
		bm := os.read_file(os.join_path(repo, 'boards', c.board, 'bootmap.h')) or { panic(err) }
		at := fn [bm] (name string) u64 {
			return bm.all_after('#define ${name} ').all_before('u').u64()
		}
		stores := c.board != 's32k358frdm' // flash_c40.c hands the data to the flash controller
		for sector in ['NVM_A_ADDR', 'NVM_B_ADDR'] {
			for addr in [at(sector), at(sector) + at('NVM_SIZE') - 4] {
				assert rights(got, addr)? == Rights{true, stores, false}, '${c}: 0x${addr:x}'
			}
		}
	}
}

// Every image an application is starts the MPU, and moves the guard with its threads: the start code
// every list links, with mpu.c, and tx_switch.c where there is a kernel. A bootloader alone does not.
// @verifies REQ-MPU-005
fn test_every_image_links_it_and_starts_it() {
	for f in ['crt0.S', 'startup.c'] {
		src := os.read_file(os.join_path(repo, 'boards/common', f)) or { panic(err) }
		call := src.all_after('#ifndef BOARD_BOOT_IMAGE').all_before('#endif')
		assert call.contains('mpu_start'), '${f} does not start the MPU'
		assert src.count('#ifndef BOARD_BOOT_IMAGE') == 1
	}
	mut lists := 0
	for c in cases {
		mk := os.read_file(os.join_path(repo, 'boards', c.board, 'board.mk')) or { panic(err) }
		src := mk.replace('\\\n', ' ')
		crash := src.split_into_lines().filter(it.starts_with('BOARD_CRASH ') || it.starts_with('BOARD_CRASH='))
		assert crash.len == 1 && crash[0].contains('/mpu.c '), '${c.board}: BOARD_CRASH leaves out mpu.c'
		for line in src.split_into_lines().filter(it.starts_with('BOARD_BSP_')) {
			if line.contains('/crt0.S') {
				assert line.contains('$(BOARD_CRASH)') && line.contains('/tx_switch.c'), '${c.board}: ${line}'
				lists++
			}
		}
		for line in src.split_into_lines().filter(it.starts_with('BOARD_DEFS')) {
			assert line.contains('$(call mpu_defs,$(MCU_MPU_REGIONS') || line.contains('= $(BOARD_DEFS) '), '${c.board}: ${line}'
		}
	}
	assert lists >= 6
}

fn argument(call string, n int) string {
	return call.all_before(');').replace('\n', ' ').split(',')[n].trim_space()
}

// A thread written in C has the guard's room beside the stack it needs, as a generated one has
// (tools/loom2v/gen_stack.v): the array it hands the kernel says so where it is declared.
// @verifies REQ-MPU-006
fn test_every_c_thread_has_the_guards_room() {
	mut found := 0
	for dir in ['boards', 'driver', 'examples'] {
		for f in os.walk_ext(os.join_path(repo, dir), '.c') {
			if f.contains('/build/') || f.ends_with('/boot_net.c') { // a bootloader's, which has no guards
				continue
			}
			src := os.read_file(f) or { panic(err) }
			mut stacks := []string{}
			for part in src.split('tx_thread_create(')[1..] { // control block, name, entry, argument, stack
				stacks << argument(part, 4)
			}
			for part in src.split('nx_ip_create(')[1..] { // instance, name, address, mask, pool, driver, stack
				stacks << argument(part, 6)
			}
			for stack in stacks {
				decl := src.split_into_lines().filter(it.contains(' ${stack}['))
				assert decl.len == 1, '${f}: the stack ${stack} is declared ${decl.len} times'
				size := decl[0].all_after('${stack}[').all_before(']')
				macro_ := src.all_after('#define ${size} ').all_before('\n')
				assert size.contains('MPU_GUARD_ROOM') || macro_.contains('MPU_GUARD_ROOM'), '${f}: ${decl[0]}'
				found++
			}
		}
	}
	assert found >= 5, 'found only ${found} threads in C'
	user := os.read_file(os.join_path(repo, 'boards/common/tx_user.h')) or { panic(err) }
	assert user.contains('#define TX_TIMER_THREAD_STACK_SIZE ${1024 + 256}\n'), "the kernel's own thread"
}
