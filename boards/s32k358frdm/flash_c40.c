/* boards/s32k358frdm/flash_c40.c — the S32K358's embedded flash (the C40 array behind PFLASH)
 * for boot.FlashOps (boot/prog.v): erase, program, a read that survives an uncorrectable word,
 * and blank. board.mk names it as BOARD_FLASH.
 *
 * DATA FLASH, and not its first sector. The data-flash block is 0x10000000-0x1001FFFF, sixteen
 * 8 KB sectors, each with its own lock bit in PFCBLK4_SPELOCK. Sector 0 is refused: the boot ROM
 * looks for a boot header at 0x10000000 (docs/s32k358.md), so nothing this driver writes may
 * ever stand there.
 *
 * THE APPLICATION SLOT, in the boot manager's image alone (-DBOARD_BOOT_IMAGE, boot/boot.mk):
 * bootmap.h's [APP_BASE, APP_BASE + APP_SIZE) in code-flash block 0, erased by 8 KB sector and
 * locked by 64 KB super sector (PFCBLK0_SSPELOCK: a code block's first 28 super sectors; the slot
 * lies inside them, asserted below). The boot manager runs from that same block, and a block
 * cannot be read while its high voltage is on. So the wait for an operation's end runs from RAM
 * (hv below), and for the slot with interrupts masked, since the vector table is in the block
 * too. A read of the slot fails on a segment past correcting. An application's image has no
 * such path: it writes data flash and nothing else.
 *
 * Everything else is refused — the boot manager's own region, CM7_2's image, the other code
 * blocks, and above all UTEST (0x1B000000, one-time programmable): no path here computes their
 * lock registers, and a sector stays locked except while this driver erases or programs it.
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
 *  - The code that programs data flash may run from code flash, with interrupts on: the blocks
 *    are separate read partitions (docs/s32k358.md, the PR 6 results, has the measurement).
 *    [SDK] runs its start-and-wait from RAM for every block, since it cannot know where its
 *    caller executes.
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
#include "watch.h"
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

#if defined(BOARD_BOOT_IMAGE) || defined(C40_HOST_SLOT)
#define C40_SLOT 1 /* this image writes the application slot too */
#include "bootmap.h"
#define CBLOCK0_BASE 0x00400000u
#define SUPER_SECTOR 0x00010000u /* 64 KB: one lock bit of PFCBLK0_SSPELOCK */
#define SUPER_SECTORS 28u        /* [HAL] PFCBLK_SSPELOCK's SSLCK is 28 bits: a block's first 1792 KB */
_Static_assert(APP_BASE % SUPER_SECTOR == 0u && APP_SIZE % SUPER_SECTOR == 0u && APP_BASE >= CBLOCK0_BASE + BOOT_SIZE
                   && APP_BASE + APP_SIZE <= CBLOCK0_BASE + SUPER_SECTORS * SUPER_SECTOR,
               "the application slot: whole super sectors of block 0 (a lock bit then guards nothing else), past the boot manager");
#endif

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
#define C40_RAMFUNC
#define C40_IRQ_OFF() 0u
#define C40_IRQ_BACK(p) ((void)(p))
#else
#include "S32K358.h"
#include "core_cm7.h"
#define C40 IP_FLASH
#define PFL IP_PFLASH
#define C40_HV()
#define C40_DOMAIN() (IP_XRDC->HWCFG1 & XRDC_HWCFG1_DID_MASK)
/* the linker scripts' .ramfunc: copied to SRAM with .data before main; long_call reaches it */
#define C40_RAMFUNC __attribute__((section(".ramfunc"), noinline, long_call))
#define C40_IRQ_OFF() c40_irq_off()
#define C40_IRQ_BACK(p) __set_PRIMASK(p)
static inline uint32_t c40_irq_off(void) {
	uint32_t p = __get_PRIMASK();
	__disable_irq();
	return p;
}

/* c40_rd64: one ECC segment at addr (8-byte aligned) into lo and hi; 0 when the read ended in a
 * bus error, the segment's ECC being past correcting. FAULTMASK is held for the two loads only, and
 * where the MPU is on (the boot manager runs without) it stays on under it: with it off the core may
 * read ahead from what the chip closes to it, which restarts the ECU (xrdc.c). */
int c40_rd64(uint32_t addr, uint32_t *lo, uint32_t *hi) {
	const volatile uint32_t *p = (const volatile uint32_t *)addr;
	uint32_t ccr = SCB->CCR;
	uint32_t mpu = MPU->CTRL;
	uint32_t fm = __get_FAULTMASK();
	SCB->CCR = ccr | SCB_CCR_BFHFNMIGN_Msk;
	if ((mpu & MPU_CTRL_ENABLE_Msk) != 0u) MPU->CTRL = mpu | MPU_CTRL_HFNMIENA_Msk;
	__DSB();
	__ISB();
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
	MPU->CTRL = mpu;
	__DSB();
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

/* whole range inside the data-flash sectors this driver may write */
static int in_dflash(uint32_t addr, uint32_t len) {
	return addr >= DFLASH_FIRST && addr < DFLASH_END && len <= DFLASH_END - addr;
}

/* whole range inside the application slot, in an image that writes it */
static int in_slot(uint32_t addr, uint32_t len) {
#ifdef C40_SLOT
	return addr >= APP_BASE && addr < APP_BASE + APP_SIZE && len <= APP_BASE + APP_SIZE - addr;
#else
	(void)addr;
	(void)len;
	return 0;
#endif
}

static int writable(uint32_t addr, uint32_t len) {
	return in_dflash(addr, len) || in_slot(addr, len);
}

/* lock_of: the lock register that guards addr (a writable address) and addr's bit in it: the
 * data-flash block locks by sector, the slot by super sector */
static volatile uint32_t *lock_of(uint32_t addr, uint32_t *bit) {
#ifdef C40_SLOT
	if (addr < DFLASH_BASE) {
		*bit = 1u << ((addr - CBLOCK0_BASE) / SUPER_SECTOR);
		return &PFL->PFCBLK_SSPELOCK[0];
	}
#endif
	*bit = 1u << ((addr - DFLASH_BASE) / SECTOR_SIZE);
	return &PFL->PFCBLK_SPELOCK[DFLASH_BLOCK];
}

/* take: addr's lock opened and the main interface taken for addr; 0 when an operation is still
 * open, or another domain holds the interface */
static int take(uint32_t addr) {
	if ((C40->MCR & (FLASH_MCR_PGM_MASK | FLASH_MCR_ERS_MASK | FLASH_MCR_EHV_MASK)) != 0u) return 0;
	C40->MCRS = FLASH_MCRS_PEP_MASK | FLASH_MCRS_PES_MASK; /* write-one-to-clear */
	uint32_t bit;
	volatile uint32_t *lock = lock_of(addr, &bit);
	*lock &= ~bit;
	uint32_t dom = C40_DOMAIN();
	for (uint32_t i = 0; i < PEADR_TRIES; i++) {
		PFL->PFCPGM_PEADR_L = addr;
		if (((C40->MCR & FLASH_MCR_PEID_MASK) >> FLASH_MCR_PEID_SHIFT) == dom) return 1;
	}
	*lock |= bit;
	return 0;
}

/* hv: the high voltage on for the operation MCR.`op` names, until the array is done or the bound
 * runs out; then off, the wait for an operation cut short there to end, and the operation's bit
 * cleared, which gives the interface back. Returns MCRS as the array reported it, 0 at the bound.
 * From RAM, and calling nothing: between the two writes of EHV the block operated on cannot be
 * read, and for the slot that is the block this image executes from. */
C40_RAMFUNC static uint32_t hv(uint32_t op) {
	C40->MCR |= FLASH_MCR_EHV_MASK;
	C40_HV();
	uint32_t n = 0;
	while ((C40->MCRS & FLASH_MCRS_DONE_MASK) == 0u && ++n < DONE_POLLS) {
	}
	uint32_t st = n < DONE_POLLS ? C40->MCRS : 0u;
	C40->MCR &= ~FLASH_MCR_EHV_MASK;
	/* an operation cut short at the bound is aborted by that write: its bit clears once DONE is up */
	for (uint32_t k = 0; (C40->MCRS & FLASH_MCRS_DONE_MASK) == 0u && k < DONE_POLLS; k++) {
	}
	C40->MCR &= ~op;
	return st;
}

/* run: the operation `op` (MCR.PGM or MCR.ERS) on what take() and the DATA writes set up, to its
 * end; addr's lock closed again. 1 when the array reports it good. On the slot, interrupts are
 * masked for the operation: their vectors and handlers are in the block that cannot be read. */
static int run(uint32_t addr, uint32_t op) {
	uint32_t bit;
	volatile uint32_t *lock = lock_of(addr, &bit);
	int code = addr < DFLASH_BASE;
	uint32_t pm = 0u;
	C40->MCR |= op;
	if (code) pm = C40_IRQ_OFF();
	uint32_t st = hv(op);
	if (code) C40_IRQ_BACK(pm);
	*lock |= bit;
	return (st & MCRS_VERDICT) == FLASH_MCRS_PEG_MASK;
}

/* bflash_erase: every 8 KB sector that [addr, addr+size) touches, lowest first. */
int bflash_erase(uint32_t addr, uint32_t size) {
	if (size == 0u || !writable(addr, size)) return 0;
	uint32_t end = addr + size;
	for (uint32_t s = addr & ~(SECTOR_SIZE - 1u); s < end; s += SECTOR_SIZE) {
		if (!take(s)) return 0;
		C40->DATA[0] = 0xFFFFFFFFu; /* the erase interlock */
		C40->MCR &= ~FLASH_MCR_ESS_MASK;
		watch_hold_ms(WATCH_HOLD_MAX); /* the calling thread waits here, and those below it with it */
		int ok = run(s, FLASH_MCR_ERS_MASK);
		watch_hold_ms(0);
		if (!ok) return 0;
	}
	return 1;
}

/* bflash_program: addr and len whole ECC segments, in erased flash; one program per quad page it
 * touches, lowest first, so a cut leaves a programmed prefix. */
int bflash_program(uint32_t addr, const uint8_t *data, uint32_t len) {
	if ((addr % SEGMENT) != 0u || (len % SEGMENT) != 0u || len == 0u || !writable(addr, len)) return 0;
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

/* bflash_read: a copy, segment by segment through c40_rd64 inside data flash and the slot, so a
 * segment past correcting does not fault the reader. In data flash it comes back ZEROED and the
 * scan goes on (no record parses valid with eight zero bytes in place of its own: the CRC above
 * rejects it). In the slot the read FAILS there: an image may hold eight zero bytes where the
 * segment is, and its check must not pass on bytes that were never read. Anywhere else, a plain
 * copy. */
int bflash_read(uint32_t addr, uint8_t *out, uint32_t len) {
	uint32_t i = 0;
	while (i < len) {
		uint32_t a = addr + i;
		int slot = in_slot(a, 1u);
		if ((a < DFLASH_BASE || a >= DFLASH_END) && !slot) {
			out[i++] = *(const uint8_t *)(uintptr_t)a;
			continue;
		}
		uint32_t w[2] = {0u, 0u};
		if (!c40_rd64(a & ~(SEGMENT - 1u), &w[0], &w[1])) {
			if (slot) return 0;
			w[0] = w[1] = 0u;
		}
		for (uint32_t k = a % SEGMENT; k < SEGMENT && i < len; k++, i++) {
			out[i] = (uint8_t)(w[k / 4u] >> (8u * (k % 4u)));
		}
	}
	return 1;
}

/* bflash_blank: is every segment of the range erased? One whose read fails was touched (a cut
 * program can leave a segment that is neither its data nor erased): not blank. */
int bflash_blank(uint32_t addr, uint32_t len) {
	if ((addr % SEGMENT) != 0u || (len % SEGMENT) != 0u || !writable(addr, len)) return 0;
	for (uint32_t i = 0; i < len; i += SEGMENT) {
		uint32_t lo, hi;
		if (!c40_rd64(addr + i, &lo, &hi)) return 0;
		if ((lo & hi) != 0xFFFFFFFFu) return 0;
	}
	return 1;
}

#if defined(BOARD_BOOT_IMAGE) && !defined(C40_HOST)
/* boot_slot_guard (boards/common/boot_glue.c has the default, for a flash whose torn word reads
 * as data): the boot manager's own memory-mapped reads of the slot, the image check at the boot
 * decision among them, lie between a call with 1 and a call with 0. A segment past correcting
 * ends a read in a bus error here, and a download cut by a reset can leave such segments; taken
 * as a fault, that would keep the boot manager from ever reaching its programming session.
 * Between the calls the core ignores the error (FAULTMASK with CCR.BFHFNMIGN, as c40_rd64) and
 * the read returns whatever the bus gives. The call with 0 returns 1 when no read failed; 0 says
 * what was read cannot be trusted, whatever a check made of it. Not nested. */
int boot_slot_guard(int on) {
	static uint32_t ccr, fm;
	if (on) {
		ccr = SCB->CCR;
		fm = __get_FAULTMASK();
		SCB->CCR = ccr | SCB_CCR_BFHFNMIGN_Msk;
		__set_FAULTMASK(1u);
		SCB->CFSR = SCB_CFSR_BUSFAULTSR_Msk; /* write-one-to-clear: these reads' verdict only */
		__DSB();
		__ISB();
		return 1;
	}
	__DSB();
	uint32_t bus = SCB->CFSR & SCB_CFSR_BUSFAULTSR_Msk;
	SCB->CFSR = bus;
	__set_FAULTMASK(fm);
	SCB->CCR = ccr;
	__ISB();
	if (bus != 0u) C40->MCRS = FLASH_MCRS_EER_MASK | FLASH_MCRS_SBC_MASK; /* write-one-to-clear: the array's flags of it */
	return bus == 0u;
}
#endif
