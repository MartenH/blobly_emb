module mpumap

import os

// Who may reach what on the S32K358 (boards/s32k358frdm/xrdc_map.h, docs/memory-protection.md "Outside the
// cores"), read as its domain controller reads it and held against the linker scripts, the map each core
// allows itself (mpu_map.h) and the register headers. "The manual" is NXP's S32K3xx Reference Manual, Rev. 11.

const cm7_0 = 0
const cm7_2 = 1
const others = 2 // DMA, the test port, Ethernet, the SD card
const hse = 3 // the security core

struct Memory {
	mrc    u32
	first  u64
	last   u64
	rights u32
}

struct Table {
	masters  []u32
	memories []Memory
	slots    map[int]u32 // the slots this chip is known to have, and the word each gets
	rest     map[int]u32 // the others', which get one as well
}

// the CAN controllers CM7_2 drives (BOARD_SAT_CANS): none, FlexCAN1, FlexCAN0 and 2
const splits = [0, 2, 5]

fn table(cans int) Table {
	lines := output_of('#include <stdio.h>
#include "xrdc_map.h"
int main(void) {
	for (unsigned i = 0; i < 8; i++) printf("master %u\\n", (unsigned)g_xrdc_masters[i]);
	for (unsigned i = 0; i < sizeof g_xrdc_memories / sizeof g_xrdc_memories[0]; i++) {
		const struct xrdc_memory *m = &g_xrdc_memories[i];
		printf("memory %u %u %u %u\\n", (unsigned)m->mrc, (unsigned)m->first, (unsigned)m->last, (unsigned)m->rights);
	}
	for (unsigned s = 0; s < XRDC_SLOTS; s++) {
		uint32_t needs = 0;
		enum xrdc_slot_kind kind = xrdc_slot_kind(s, &needs);
		printf("%s %u %u\\n", kind == XRDC_SLOT_UNKNOWN ? "rest" : "slot", s, (unsigned)xrdc_slot_rights(s));
		if (kind == XRDC_SLOT_CHIPS) printf("chips %u %u\\n", s, (unsigned)needs);
	}
	for (unsigned i = 0; i < sizeof g_xrdc_shared / sizeof g_xrdc_shared[0]; i++) printf("shared %u\\n", (unsigned)g_xrdc_shared[i].slot);
	return 0;
}
',
		['-DBOARD_SAT_CANS=${cans}', '-I${nxp}/header', '-I${nxp}/include', '-I${repo}/boards/common',
			'-I${repo}/boards/s32k358frdm'])
	mut masters, mut memories, mut slots, mut rest := []u32{}, []Memory{}, map[int]u32{}, map[int]u32{}
	for line in lines {
		f := line.fields()
		match f[0] {
			'master' {
				masters << f[1].u32()
			}
			'memory' {
				memories << Memory{f[1].u32(), f[2].u64(), f[3].u64(), f[4].u32()}
			}
			'slot' {
				slots[f[1].int()] = f[2].u32()
			}
			'rest' {
				rest[f[1].int()] = f[2].u32()
			}
			'chips' {
				needs := f[2].u32()
				assert slots[f[1].int()] & needs == needs, 'slot ${f[1]}: its own word gives a core less than it needs'
			}
			else {
				assert f[1].int() in slots, 'slot ${f[1]} has a right and gets no word'
			}
		}
	}
	return Table{masters, memories, slots, rest}
}

fn code(rights u32, domain int) u32 {
	return rights >> (3 * domain) & 7
}

// allowed: what an access code lets a domain do, the manual's table 91 for the four codes the table uses, which
// tell apart whether an access is secure and not whether it has privileges. The cores' are secure, CM7_2's as
// well (the bench, docs/s32k358.md); the other masters' words say that theirs are not.
fn allowed(rights u32, domain int) Rights {
	secure := domain != others
	c := code(rights, domain)
	assert c in [u32(0), 1, 3, 7], 'access code ${c}'
	write := c == 7 || (secure && c == 3)
	read := write || (secure && c == 1)
	return Rights{read, write, read}
}

// at: what a domain may do at an address: each row that covers it is asked by itself, and what one of them
// allows is allowed (the manual, 19.7.2); a row covers what lies behind its own controller
fn (t Table) at(addr u64, domain int) Rights {
	mrc := controller(addr) or {
		slot := int((addr - 0x40000000) / 0x4000)
		return allowed(t.slots[slot] or { t.rest[slot] }, domain)
	}
	mut got := Rights{}
	for m in t.memories {
		if m.mrc == mrc && m.first <= addr && addr <= m.last {
			r := allowed(m.rights, domain)
			got = Rights{got.read || r.read, got.write || r.write, got.exec || r.exec}
		}
	}
	return got
}

// controller: the one an address lies behind (the manual, 19.1.5; the data flash: NXP support), none for a register
fn controller(addr u64) ?u32 {
	return match true {
		addr >= 0x00400000 && addr < 0x20000000 { u32(0) }
		addr >= 0x20400000 && addr < 0x20480000 { u32(1) }
		addr >= 0x20480000 && addr < 0x204C0000 { u32(3) }
		addr >= 0x68000000 && addr < 0x70000000 { u32(2) }
		addr >= 0x40000000 && addr < 0x40600000 { none }
		else { panic('0x${addr:x}: neither a memory nor a register') }
	}
}

// @verifies REQ-MPU-021
fn test_every_master_is_in_its_domain() {
	t := table(0)
	// what the bench read there with nothing programmed (docs/s32k358.md, PR 3): bit 29 is the form of the
	// word, which the chip fixes, and the security core's is written and locked by the chip
	at_reset := [u32(0), 0x20000000, 0x20000000, 0xC0000003, 0, 0x20000000, 0, 0x20000000]
	domains := [cm7_0, others, others, hse, cm7_0, others, cm7_2, others]
	for i, word in t.masters {
		assert word & 0x20000000 == at_reset[i] & 0x20000000, 'master ${i}: 0x${word:x} has the other form'
		// valid, and locked but for CM7_0's own, which goes into another domain to read its refusals (xrdc.c)
		assert word >> 30 == if i == 0 { u32(2) } else { 3 }, 'master ${i}: 0x${word:x}'
		// a master that is no core: never secure (bits 7..6 = 1), with privileges as it says itself (5..4 = 2)
		attributes := if word & 0x20000000 != 0 { u32(0x60) } else { 0 }
		assert word & 0x1FFFFFFF == attributes | u32(domains[i]), 'master ${i}: 0x${word:x}'
	}
	assert t.masters[3] == at_reset[3]
}

fn test_a_row_is_one_the_controller_takes() {
	t := table(0)
	for i, m in t.memories {
		assert m.first % 32 == 0 && m.last % 32 == 31 && m.first < m.last, m.str()
		assert m.rights >> 12 == 0, m.str()
		if m.first == 0 && m.last == 0xFFFFFFFF {
			assert allowed(m.rights, hse) == Rights{true, true, true}
			for domain in [cm7_0, cm7_2, others] {
				assert allowed(m.rights, domain) == Rights{}, 'a row over everything is the security core alone: ${m}'
			}
			continue
		}
		assert controller(m.first)? == m.mrc && controller(m.last)? == m.mrc, m.str()
		for o in t.memories[i + 1..] {
			whole := o.first == 0 && o.last == 0xFFFFFFFF
			assert whole || o.first > m.last || o.last < m.first, 'the rights of two rows add up where they overlap: ${m} ${o}'
		}
	}
	// how many each controller has (the manual, 19.1.5), the first one's without the security core's three
	for mrc, most in [13, 16, 4, 16] {
		rows := t.memories.filter(it.mrc == mrc).len
		assert rows >= 1 && rows <= most, 'controller ${mrc} has ${rows} rows'
	}
}

// @verifies REQ-MPU-021
fn test_dma_reaches_nothing_and_the_security_core_everything() {
	for cans in splits {
		t := table(cans)
		mut all := t.memories.map(it.rights)
		all << t.slots.values()
		all << t.rest.values()
		assert t.slots.len + t.rest.len == 384 && t.slots.len > 100
		for r in all {
			assert allowed(r, others) == Rights{}, '0x${r:x}'
			assert allowed(r, hse) == Rights{true, true, true}, '0x${r:x}'
			// CM7_0, secure as it is, reaches what is its own from DMA's domain as well (xrdc.c)
			assert code(r, others) == 3, '0x${r:x}'
		}
		// a slot the memory map does not list is CM7_0's: one whose word does not count is open to all
		for slot, r in t.rest {
			assert allowed(r, cm7_0).write && allowed(r, cm7_2) == Rights{}, 'slot ${slot}'
		}
	}
}

// @verifies REQ-MPU-021
fn test_a_core_writes_its_own_memory_and_the_other_reads_at_most() {
	t := table(0)
	board := os.join_path(repo, 'boards/s32k358frdm')
	for ld, owner in {
		'threadx.ld':       cm7_0
		'bare.ld':          cm7_0
		'threadx_cm7_2.ld': cm7_2
	} {
		for name, m in memories(os.join_path(board, ld)) {
			first := if m[0] == 0 { u64(0x00400000) } else { m[0] } // __flash_base__, unless a [boot] node's
			for addr in [first, first + if m[1] > 0 { m[1] - 1 } else { 0x7FFFF }] {
				own := t.at(addr, owner)
				assert own.read && own.write == (owner == cm7_0 || addr >= 0x20000000), '${ld}: ${name} at 0x${addr:x}'
				assert !t.at(addr, 1 - owner).write, '${ld}: ${name} at 0x${addr:x}'
			}
		}
	}
	open, read, closed := Rights{true, true, true}, Rights{true, false, true}, Rights{}
	for addr, want in {
		u64(0x00400000): [open, closed] // the boot manager
		0x00420000:      [open, closed] // the application slot
		0x0047FFFF:      [open, closed]
		0x00480000:      [read, read] // CM7_2's program
		0x004FFFFF:      [read, read]
		0x00500000:      [closed, closed]
		0x10002000:      [open, closed] // the journal
		0x1001FFFF:      [open, closed]
		0x10020000:      [closed, closed]
		0x1B000000:      [read, closed] // programmed once
		0x20400000:      [open, closed] // CM7_0's RAM
		0x2043FFFF:      [open, closed]
		0x20440000:      [read, open] // CM7_2's
		0x2047FFFF:      [read, open]
		0x20480000:      [open, read] // the shared memory, the owner's half
		0x20487FFF:      [open, read]
		0x20488000:      [read, open] // the satellite's
		0x2048FFFF:      [read, open]
		0x20490000:      [open, closed]
		0x204BFF40:      [open, closed] // CM7_0's crash record
		0x204BFF7F:      [open, closed]
		0x204BFF80:      [open, open] // CM7_2's, which CM7_0 reads and clears
		0x204BFFBF:      [open, open]
		0x204BFFC0:      [open, closed] // the boot cells
		0x204BFFFF:      [open, closed]
		0x68000000:      [closed, closed] // an external flash
	} {
		assert t.at(addr, cm7_0) == want[0], '0x${addr:x}'
		assert t.at(addr, cm7_2) == want[1], '0x${addr:x}'
	}
}

// edges: the first and the last address of every stretch either of a core's maps tells apart
fn (t Table) edges(mpu Map) []u64 {
	mut out := t.slots.keys().map(0x40000000 + u64(it) * 0x4000)
	for m in t.memories.filter(it.first != 0) {
		out << [m.first, m.last]
	}
	for r in mpu.regions.filter(it.size < 1 << 30) {
		for part in 0 .. 8 {
			out << [r.base + u64(part) * (r.size / 8), r.base + u64(part + 1) * (r.size / 8) - 1]
		}
	}
	return out
}

// What a core's MPU opens the chip opens too, or its image would fault on what it is to do, or on what the
// core read ahead by itself.
// @verifies REQ-MPU-021
fn test_the_chip_opens_what_a_cores_mpu_does() {
	for cans in splits {
		t := table(cans)
		for domain, defs in {
			cm7_0: 'RAMFUNC_BASE=0x20410000u'
			cm7_2: 'BOARD_SATELLITE'
		} {
			c := Case{'s32k358frdm', [defs, 'BOARD_SAT_CANS=${cans}'], []}
			mpu := map_of(c, count_of(c))
			mut opened := 0
			for addr in t.edges(mpu) {
				own := rights(mpu, addr) or { continue } // a register, of which CM7_0's map says nothing
				if own == Rights{} || (addr >= 0x20000000 && addr < 0x20020000) {
					continue // closed, or the core's fast RAM, which the core reaches with nothing in between
				}
				chip := t.at(addr, domain)
				assert (chip.read || !own.read) && (chip.write || !own.write) && (chip.exec || !own.exec), '${defs}: 0x${addr:x}: the MPU opens what the chip closes'
				opened++
			}
			assert opened > 20, defs
		}
	}
}

// What the chip opens to CM7_2 beyond its MPU is named here.
// @verifies REQ-MPU-021
fn test_the_chip_opens_little_more_to_cm7_2() {
	for cans in splits {
		t := table(cans)
		c := Case{'s32k358frdm', ['BOARD_SATELLITE', 'BOARD_SAT_CANS=${cans}'], []}
		mpu := map_of(c, count_of(c))
		for addr in t.edges(mpu) {
			own, chip := rights(mpu, addr)?, t.at(addr, cm7_2)
			record := addr >= 0x204BFF80 && addr <= 0x204BFFBF // written with the MPU off (crash.c)
			// and read: the controller's log (xrdc.c), and SIUL2 and DCM by a debugger on that core's port
			reads := addr in [u64(0x40278000), 0x40290000, 0x402AC000] && chip == Rights{true, false, true}
			assert record || reads || (chip.read == own.read && chip.write == own.write), '0x${addr:x}'
		}
	}
}

// @verifies REQ-MPU-021
fn test_every_block_of_registers_has_a_slot_and_its_core() {
	// a DMA channel's registers fill a slot each, and the header has the whole of them as one block
	mut blocks := register_blocks()
	tcd := os.read_file(os.join_path(nxp, 'header/S32K358_DMA_TCD.h')) or { panic(err) }
	for part in tcd.split('_CSR; ')[1..] {
		at := part.all_before('\n').all_after('offset: ').all_before(' ').u64()
		blocks['TCD at 0x${at:x}'] = blocks['TCD'] + at
	}
	blocks.delete('QUADSPI_ARDB') // the external flash's buffer, a memory
	blocks.delete('SWT_2') // a watchdog that the manual's memory map does not give this chip
	// what that map has and no header: the debug port's pages, the pins' by groups, the flash's second set
	for slot in [144, 145, 146, 147, 165, 166, 167, 168, 169, 188] {
		blocks['slot ${slot} of the manual'] = 0x40000000 + u64(slot) * 0x4000
	}
	for cans in splits {
		t := table(cans)
		mut want := map[int]bool{}
		mut reads, mut writes, mut taken := []string{}, []string{}, []string{}
		for name, at in blocks {
			slot := int((at - 0x40000000) / 0x4000)
			want[slot] = true
			assert slot in t.slots, '${name} is in slot ${slot}, which no row lists'
			r := allowed(t.slots[slot], cm7_2)
			if r.write {
				writes << name
			} else if r.read {
				reads << name
			}
			if !allowed(t.slots[slot], cm7_0).write {
				taken << name
			}
		}
		assert t.slots.keys().filter(it !in want) == [], 'slots with no registers'
		reads.sort()
		writes.sort()
		taken.sort()
		assert reads == ['CONFIGURATION_GPR', 'DCM', 'DCM_GPR', 'MC_CGM', 'MC_ME', 'SIUL2', 'STM_0', 'XRDC']
		mut its_own := []string{}
		for n in 0 .. 3 {
			if cans >> n & 1 == 1 {
				its_own << 'CAN_${n}'
			}
		}
		its_own << 'MU_2__MUB'
		assert writes == its_own && taken == its_own, 'what CM7_2 writes is closed to CM7_0: ${writes} ${taken}'
	}
}
