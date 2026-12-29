/* xcore.h — the memory the H755's two cores share: D3 SRAM4 (0x38000000, 64 KB), reachable from both.
 * The layout is boards/common/xcore_map.h; what is here is this board's own. */
#ifndef BLOBLY_H755_XCORE_H
#define BLOBLY_H755_XCORE_H

#include <stdint.h>
#include <stddef.h> /* offsetof, for the checks against the vendor header */

#define XCORE_BASE 0x38000000u
#define XCORE_SIZE 0x00010000u

#include "xcore_map.h"

/* the HSEM semaphore whose release is the doorbell between the cores (doorbell.c) */
#define XCORE_DOORBELL_SEM 0u

/* Bench-only control cell (NOT part of the transport): the CM7 sets it to 1 to ask the CM4
 * producer to BURST — block after block, unpaced by the M4 service loop — so bulkperf can measure
 * what gets through; the CM7 clears it after its timing window. */
#define XCORE_BULK_BURST_ADDR (XCORE_BASE + 0x0C00u)

/* satellite: the CM4's ART accelerator, the cache in front of its flash fetches. It is off at
 * reset, and off every fetch from bank 2 waits on the flash: the same work measured 19.6 % of the
 * CM4 with it off and 7.5 % on (system_full's h755_node_m4). Its clock goes on through the CM4's own
 * RCC view (RCC_C2_AHB1ENR.ARTEN), so no read-modify-write races the CM7's, and it caches the 1 MB
 * page this code runs from (PCACHEADDR = address bits 31:20). The CM7's NvM journal shares bank 2,
 * but the CM4 never reads it, so a journal write leaves no stale line the CM4 could fetch. The
 * numbers are spelled out so the host tests can include this header; where the vendor header is
 * in, they are checked against it. The fence closes both registers, so the CM4's memory map calls this
 * before it is on (mpu_map.h MPU_FIRST), which is before the owner has set the clocks: a cache in front
 * of the flash depends on none. */
#define XCORE_RCC_C2_AHB1ENR 0x58024598u
#define XCORE_RCC_ARTEN      (1u << 14)
#define XCORE_ART_CTR        0x40024400u
#define XCORE_ART_EN         1u
#define XCORE_ART_PAGE_MSK   0x000FFF00u
#ifdef RCC_C2_BASE
_Static_assert(XCORE_RCC_C2_AHB1ENR == RCC_C2_BASE + offsetof(RCC_Core_TypeDef, AHB1ENR), "RCC_C2 AHB1ENR");
_Static_assert(XCORE_RCC_ARTEN == RCC_AHB1ENR_ARTEN, "ARTEN");
_Static_assert(XCORE_ART_CTR == ART_BASE + offsetof(ART_TypeDef, CTR), "ART CTR");
_Static_assert(XCORE_ART_EN == ART_CTR_EN && XCORE_ART_PAGE_MSK == ART_CTR_PCACHEADDR_Msk, "ART CTR bits");
#endif

static inline void xcore_sat_art_on(void) {
	volatile uint32_t *en = (volatile uint32_t *)(uintptr_t)XCORE_RCC_C2_AHB1ENR;
	volatile uint32_t *ctr = (volatile uint32_t *)(uintptr_t)XCORE_ART_CTR;
	*en |= XCORE_RCC_ARTEN;
	(void)*en; /* read back: the clock is on before the ART is written */
	uint32_t page = (uint32_t)(uintptr_t)&xcore_sat_art_on;
	*ctr = (page >> 12) & XCORE_ART_PAGE_MSK; /* the page first, with the cache off */
	*ctr |= XCORE_ART_EN;
	XCORE_DSB();
	XCORE_ISB();
}

#endif
