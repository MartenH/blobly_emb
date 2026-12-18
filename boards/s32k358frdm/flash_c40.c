/* boards/s32k358frdm/flash_c40.c — the S32K358's embedded flash (the C40 array behind PFLASH)
 * for boot.FlashOps (boot/prog.v): erase, program, a read that survives an uncorrectable word,
 * and blank. board.mk names it as BOARD_FLASH.
 *
 * DATA FLASH ONLY, and not its first sector. The data-flash block is 0x10000000-0x1001FFFF,
 * sixteen 8 KB sectors, each with its own lock bit in PFCBLK4_SPELOCK. Sector 0 is refused: the
 * boot ROM looks for a boot header at 0x10000000 (docs/s32k358.md), so nothing this driver
 * writes may ever stand there. Everything else is refused too — code flash, and above all UTEST
 * (0x1B000000, one-time programmable): no path here computes another block's lock register, and a
 * sector stays locked except while this driver erases or programs it.
 *
 * THE ARRAY (the facts this file leans on; [SDK] and [NX] agree on each):
 *  - A program or erase runs on the main interface: the address goes to PFCPGM_PEADR_L, which
 *    takes the interface for the writer's domain (MCR.PEID shows it); the data to DATA[], indexed
 *    by the word's place in its 128-byte quad page; then MCR.PGM or MCR.ERS, then MCR.EHV. DONE
 *    rises when the high voltage is over; PEG alone, with neither PEP nor PES, says it worked.
 *    Clearing PGM or ERS gives the interface back.
 *  - An erase needs one write to DATA[0] first (the interlock).
 *  - Data is stored in 64-bit ECC segments: a program is 8-byte aligned, a whole number of
 *    segments, inside one quad page, and a segment is programmed once between erases.
 *  - The code that programs data flash runs from code flash, with interrupts on: the blocks are
 *    separate read partitions (docs/s32k358.md, the PR 6 results, has the measurement).
 *  - A read of a segment whose ECC cannot be corrected ends in a bus error. c40_rd64 takes that
 *    read at FAULTMASK with CCR.BFHFNMIGN set, where the core ignores the error and reports it in
 *    CFSR, so the caller gets a verdict and the image keeps running.
 *  - The D-cache is off on this board (board.c enables the I-cache alone), so a read after a
 *    program or an erase is the array's.
 *
 * [SDK] nxp-mcuxpresso/mcuxsdk-core drivers/flash_c40/fsl_c40_flash.c (BSD-3-Clause), read for the
 *       sequence. [NX] apache/nuttx arch/arm/src/s32k3xx/s32k3xx_progmem.c (Apache-2.0), likewise.
 * [HAL] hal_nxp S32K358_FLASH.h, S32K358_PFLASH.h, S32K358_XRDC.h: the registers. */
#include <stdint.h>
#include "S32K358_FLASH.h"
#include "S32K358_PFLASH.h"
#include "S32K358_XRDC.h"

#define DFLASH_BASE 0x10000000u
#define DFLASH_SIZE 0x00020000u
#define SECTOR_SIZE 0x00002000u
#define DFLASH_FIRST (DFLASH_BASE + SECTOR_SIZE) /* sector 0 is never written */
#define DFLASH_END (DFLASH_BASE + DFLASH_SIZE)
#define DFLASH_BLOCK 4u /* PFCBLK4_SPELOCK: the data-flash block's sector locks */
#define SEGMENT 8u      /* one ECC segment */
#define QUAD_PAGE 128u  /* the most one program takes, and the span DATA[] maps */

#define MCRS_VERDICT (FLASH_MCRS_PEG_MASK | FLASH_MCRS_PEP_MASK | FLASH_MCRS_PES_MASK)
/* how often PEADR is offered before the interface counts as held by somebody else */
#define PEADR_TRIES 16u
/* polls of DONE before an operation counts as hung: far past the longest erase */
#define DONE_POLLS 40000000u

#ifdef C40_HOST
/* the host test's stand-ins (tools/c40/c40_test.v): the two register blocks as plain memory, the
 * array behind c40_rd64, and what the array does when EHV is set */
extern FLASH_Type c40_host_flash;
extern PFLASH_Type c40_host_pflash;
int c40_rd64(uint32_t addr, uint32_t *lo, uint32_t *hi);
void c40_host_hv(void);
uint32_t c40_host_domain(void);
#define C40 (&c40_host_flash)
#define PFL (&c40_host_pflash)
#define C40_HV() c40_host_hv()
#define C40_DOMAIN() c40_host_domain()
#else
#include "S32K358.h"
#include "core_cm7.h"
#define C40 IP_FLASH
#define PFL IP_PFLASH
#define C40_HV()
#define C40_DOMAIN() (IP_XRDC->HWCFG1 & XRDC_HWCFG1_DID_MASK)

/* c40_rd64: one ECC segment at addr (8-byte aligned) into lo and hi; 0 when the read ended in a
 * bus error, the segment's ECC being past correcting. FAULTMASK is held for the two loads only. */
int c40_rd64(uint32_t addr, uint32_t *lo, uint32_t *hi) {
	const volatile uint32_t *p = (const volatile uint32_t *)addr;
	uint32_t ccr = SCB->CCR;
	uint32_t fm = __get_FAULTMASK();
	SCB->CCR = ccr | SCB_CCR_BFHFNMIGN_Msk;
	__set_FAULTMASK(1u);
	SCB->CFSR = SCB_CFSR_BUSFAULTSR_Msk; /* write-one-to-clear: this read's verdict only */
	__DSB();
	__ISB();
	uint32_t a = p[0];
	uint32_t b = p[1];
	__DSB();
	uint32_t bus = SCB->CFSR & SCB_CFSR_BUSFAULTSR_Msk;
	SCB->CFSR = bus;
	__set_FAULTMASK(fm);
	SCB->CCR = ccr;
	__ISB();
	if (bus != 0u) {
		C40->MCRS = FLASH_MCRS_EER_MASK | FLASH_MCRS_SBC_MASK; /* write-one-to-clear: the array's flags of it */
		return 0;
	}
	*lo = a;
	*hi = b;
	return 1;
}
#endif

/* whole range inside the sectors this driver may write */
static int in_dflash(uint32_t addr, uint32_t len) {
	return addr >= DFLASH_FIRST && addr < DFLASH_END && len <= DFLASH_END - addr;
}

static uint32_t sector_bit(uint32_t addr) {
	return 1u << ((addr - DFLASH_BASE) / SECTOR_SIZE);
}

/* take: the sector unlocked and the main interface taken for addr; 0 when an operation is still
 * open, or another domain holds the interface */
static int take(uint32_t addr) {
	if ((C40->MCR & (FLASH_MCR_PGM_MASK | FLASH_MCR_ERS_MASK | FLASH_MCR_EHV_MASK)) != 0u) return 0;
	C40->MCRS = FLASH_MCRS_PEP_MASK | FLASH_MCRS_PES_MASK; /* write-one-to-clear */
	PFL->PFCBLK_SPELOCK[DFLASH_BLOCK] &= ~sector_bit(addr);
	uint32_t dom = C40_DOMAIN();
	for (uint32_t i = 0; i < PEADR_TRIES; i++) {
		PFL->PFCPGM_PEADR_L = addr;
		if (((C40->MCR & FLASH_MCR_PEID_MASK) >> FLASH_MCR_PEID_SHIFT) == dom) return 1;
	}
	PFL->PFCBLK_SPELOCK[DFLASH_BLOCK] |= sector_bit(addr);
	return 0;
}

/* run: the operation `op` (MCR.PGM or MCR.ERS) on what take() and the DATA writes set up, to its
 * end; the sector locked again. 1 when the array reports it good. */
static int run(uint32_t addr, uint32_t op) {
	C40->MCR |= op;
	C40->MCR |= FLASH_MCR_EHV_MASK;
	C40_HV();
	uint32_t n = 0;
	while ((C40->MCRS & FLASH_MCRS_DONE_MASK) == 0u && ++n < DONE_POLLS) {
	}
	uint32_t st = C40->MCRS;
	C40->MCR &= ~FLASH_MCR_EHV_MASK;
	/* an operation cut short at the bound is aborted by that write: its bit clears once DONE is up */
	for (uint32_t k = 0; (C40->MCRS & FLASH_MCRS_DONE_MASK) == 0u && k < DONE_POLLS; k++) {
	}
	C40->MCR &= ~op; /* gives the interface back */
	PFL->PFCBLK_SPELOCK[DFLASH_BLOCK] |= sector_bit(addr);
	return n < DONE_POLLS && (st & MCRS_VERDICT) == FLASH_MCRS_PEG_MASK;
}

/* bflash_erase: every 8 KB sector that [addr, addr+size) touches, lowest first. */
int bflash_erase(uint32_t addr, uint32_t size) {
	if (size == 0u || !in_dflash(addr, size)) return 0;
	uint32_t end = addr + size;
	for (uint32_t s = addr & ~(SECTOR_SIZE - 1u); s < end; s += SECTOR_SIZE) {
		if (!take(s)) return 0;
		C40->DATA[0] = 0xFFFFFFFFu; /* the erase interlock */
		C40->MCR &= ~FLASH_MCR_ESS_MASK;
		if (!run(s, FLASH_MCR_ERS_MASK)) return 0;
	}
	return 1;
}

/* bflash_program: addr and len whole ECC segments, in erased flash; one program per quad page it
 * touches, lowest first, so a cut leaves a programmed prefix. */
int bflash_program(uint32_t addr, const uint8_t *data, uint32_t len) {
	if ((addr % SEGMENT) != 0u || (len % SEGMENT) != 0u || len == 0u || !in_dflash(addr, len)) return 0;
	while (len > 0u) {
		uint32_t off = addr % QUAD_PAGE;
		uint32_t n = QUAD_PAGE - off;
		if (n > len) n = len;
		if (!take(addr)) return 0;
		for (uint32_t i = 0; i < n; i += 4u) {
			C40->DATA[(off + i) / 4u] = (uint32_t)data[i] | ((uint32_t)data[i + 1u] << 8) |
			                            ((uint32_t)data[i + 2u] << 16) | ((uint32_t)data[i + 3u] << 24);
		}
		if (!run(addr, FLASH_MCR_PGM_MASK)) return 0;
		addr += n;
		data += n;
		len -= n;
	}
	return 1;
}

/* bflash_read: a copy, segment by segment through c40_rd64 inside data flash, so a segment past
 * correcting comes back ZEROED (no record parses valid with eight zero bytes in place of its own:
 * the CRC above rejects it) and the scan goes on. Outside data flash, a plain copy. */
int bflash_read(uint32_t addr, uint8_t *out, uint32_t len) {
	uint32_t i = 0;
	while (i < len) {
		uint32_t a = addr + i;
		if (a < DFLASH_BASE || a >= DFLASH_END) {
			out[i++] = *(const uint8_t *)(uintptr_t)a;
			continue;
		}
		uint32_t w[2] = {0u, 0u};
		if (!c40_rd64(a & ~(SEGMENT - 1u), &w[0], &w[1])) w[0] = w[1] = 0u;
		for (uint32_t k = a % SEGMENT; k < SEGMENT && i < len; k++, i++) {
			out[i] = (uint8_t)(w[k / 4u] >> (8u * (k % 4u)));
		}
	}
	return 1;
}

/* bflash_blank: is every segment of the range erased? One whose read fails was touched (a cut
 * program can leave a segment that is neither its data nor erased): not blank. */
int bflash_blank(uint32_t addr, uint32_t len) {
	if ((addr % SEGMENT) != 0u || (len % SEGMENT) != 0u || !in_dflash(addr, len)) return 0;
	for (uint32_t i = 0; i < len; i += SEGMENT) {
		uint32_t lo, hi;
		if (!c40_rd64(addr + i, &lo, &hi)) return 0;
		if ((lo & hi) != 0xFFFFFFFFu) return 0;
	}
	return 1;
}
