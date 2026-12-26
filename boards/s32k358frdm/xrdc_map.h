/* xrdc_map.h — who may reach what on the S32K358: the table of the chip's domain controller (XRDC), which
 * stands between every bus master and the memories and registers, outside the cores
 * (docs/memory-protection.md "Outside the cores"). mpu_map.h is what each core allows itself; this is what
 * the chip allows it, and DMA, which no MPU sees. NOT PROGRAMMED YET: no image includes it, tools/mpumap
 * holds it against the linker scripts, mpu_map.h and the register headers.
 *
 * A bus master belongs to a domain, and a domain has a right to each stretch of memory and each peripheral:
 *   0  CM7_0, and CM7_1 which checks it in lockstep
 *   1  CM7_2
 *   2  every other master: eDMA, the test port, the Ethernet and SD-card controllers. It reaches nothing.
 *      A master is in one domain whoever set it up, so what a DMA channel is to reach is opened here, for
 *      buffers named for it, by the driver that comes to need one
 *   3  the security core (HSE), which the chip puts there itself and locks. It keeps the whole chip
 *
 * Sources: [HAL] hal_nxp S32K358_XRDC.h, the registers and fields; [AN] NXP AN14715 Rev 1.0, the numbers of
 * the masters, the access codes, which memory lies behind which controller. That data flash is behind
 * controller 0 is NXP support's word (community.nxp.com, "XRDC MRC instance for DFLASH"). */
#ifndef BLOBLY_S32K358FRDM_XRDC_MAP_H
#define BLOBLY_S32K358FRDM_XRDC_MAP_H

#include "S32K358_XRDC.h"
#include "bootmap.h"
#include "crash.h"
#include "s32k358frdm.h"
#include "xcore.h"

/* A domain's right, three bits ([AN], the access codes): anything, or a read by privileged code */
#define XRDC_ALL 7u
#define XRDC_READ 1u
#define XRDC_NONE 0u
/* the rights of CM7_0 and of CM7_2, as a memory's word 2 and a peripheral's word 0 both hold them */
#define XRDC_RIGHTS(cm7_0, cm7_2) (XRDC_PDAC_W0_D0ACP(cm7_0) | XRDC_PDAC_W0_D1ACP(cm7_2) | XRDC_PDAC_W0_D3ACP(XRDC_ALL))
_Static_assert(XRDC_PDAC_W0_D0ACP_MASK == XRDC_XRDC_MRGD_W2_D0ACP_MASK && XRDC_PDAC_W0_D1ACP_MASK == XRDC_XRDC_MRGD_W2_D1ACP_MASK
	&& XRDC_PDAC_W0_D3ACP_MASK == XRDC_XRDC_MRGD_W2_D3ACP_MASK, "one layout for both");

/* The domain of master n, MDA_W0_n, valid and locked until the next reset. A core's word has one form
 * (DFMT 0), another master's the other. Master 3's is what the chip writes for the security core: it is
 * compared, never written. */
#define XRDC_CORE(domain) (XRDC_MDA_W0_0_DFMT0_VLD_MASK | XRDC_MDA_W0_0_DFMT0_LK1_MASK | XRDC_MDA_W0_0_DFMT0_DID(domain))
#define XRDC_OTHER (XRDC_MDA_W0_1_DFMT1_VLD_MASK | XRDC_MDA_W0_1_DFMT1_LK1_MASK | XRDC_MDA_W0_1_DFMT1_DFMT_MASK | XRDC_MDA_W0_1_DFMT1_DID(2u))
#define XRDC_HSE 3u
static const uint32_t g_xrdc_masters[8] = {
	XRDC_CORE(0u), /* CM7_0 */
	XRDC_OTHER,    /* eDMA */
	XRDC_OTHER,    /* the test port */
	XRDC_CORE(3u), /* HSE_B */
	XRDC_CORE(0u), /* CM7_1 */
	XRDC_OTHER,    /* EMAC, GMAC */
	XRDC_CORE(1u), /* CM7_2 */
	XRDC_OTHER,    /* uSDHC, GMAC_1 */
};

/* The memories, first and last byte, each behind the controller (MRC) it is reached through: 0 the flash, 1
 * SRAM_0 and SRAM_1, 2 the external flash, 3 SRAM_2 and the way into the cores' TCMs from outside. What no
 * row names is closed to the domains it leaves out. Rows that overlap add up, so none does but the security
 * core's own. A controller takes 32 bytes as its smallest step. */
struct xrdc_memory {
	uint32_t mrc, first, last, rights;
};
#define XRDC_SRAM_0 0x20400000u
#define XRDC_SRAM_1 0x20440000u
#define XRDC_RECORD (CRASH_WORDS * 4u)
#define XRDC_CRASH_1 (CRASH_ADDR + XRDC_RECORD) /* CM7_2's crash record */
static const struct xrdc_memory g_xrdc_memories[] = {
	/* CM7_0's program. CM7_2's, which CM7_0 looks into before it starts it: read-only to CM7_2 by its MPU
	 * (mpu_map.h), here open, since a right to read alone leaves out code that runs without privileges */
	{0, BOOT_BASE, BOARD_SAT_VTOR - 1u, XRDC_RIGHTS(XRDC_ALL, XRDC_NONE)},
	{0, BOARD_SAT_VTOR, BOARD_SAT_VTOR + 0x7FFFFu, XRDC_RIGHTS(XRDC_READ, XRDC_ALL)},
	{0, 0x10000000u, 0x1001FFFFu, XRDC_RIGHTS(XRDC_ALL, XRDC_NONE)},  /* the data flash, with the journal */
	{0, 0x1B000000u, 0x1B001FFFu, XRDC_RIGHTS(XRDC_READ, XRDC_NONE)}, /* the flash that is programmed once */
	{1, XRDC_SRAM_0, XRDC_SRAM_1 - 1u, XRDC_RIGHTS(XRDC_ALL, XRDC_NONE)},
	{1, XRDC_SRAM_1, XCORE_BASE - 1u, XRDC_RIGHTS(XRDC_READ, XRDC_ALL)},
	{3, XCORE_BASE, XCORE_SAT_BASE - 1u, XRDC_RIGHTS(XRDC_ALL, XRDC_READ)}, /* the shared memory, a half each */
	{3, XCORE_SAT_BASE, XCORE_SAT_BASE + XCORE_HALF - 1u, XRDC_RIGHTS(XRDC_READ, XRDC_ALL)},
	{3, XCORE_SAT_BASE + XCORE_HALF, XRDC_CRASH_1 - 1u, XRDC_RIGHTS(XRDC_ALL, XRDC_NONE)},
	{3, XRDC_CRASH_1, XRDC_CRASH_1 + XRDC_RECORD - 1u, XRDC_RIGHTS(XRDC_ALL, XRDC_ALL)},
	{3, XRDC_CRASH_1 + XRDC_RECORD, XCORE_BASE + XCORE_SIZE - 1u, XRDC_RIGHTS(XRDC_ALL, XRDC_NONE)},
	/* the security core's: its own program and what else we do not know of */
	{0, 0u, 0xFFFFFFFFu, XRDC_RIGHTS(XRDC_NONE, XRDC_NONE)},
	{1, 0u, 0xFFFFFFFFu, XRDC_RIGHTS(XRDC_NONE, XRDC_NONE)},
	{2, 0u, 0xFFFFFFFFu, XRDC_RIGHTS(XRDC_NONE, XRDC_NONE)},
	{3, 0u, 0xFFFFFFFFu, XRDC_RIGHTS(XRDC_NONE, XRDC_NONE)},
};

/* The registers: a slot is 16 KB from 0x40000000 on. The slots that hold any ([HAL], every block's address),
 * first and last: each gets a word, CM7_0's alone unless g_xrdc_shared says otherwise. A slot with no word is
 * closed, to the security core too. */
#define XRDC_SLOT(address) (((address) - 0x40000000u) >> 14)
static const uint16_t g_xrdc_slots[][2] = {
	{3, 3},     {32, 36},   {38, 42},   {44, 47},   {128, 143}, {148, 149}, {151, 164}, {170, 171},
	{173, 173}, {175, 175}, {177, 187}, {191, 191}, {193, 209}, {212, 217}, {219, 221}, {223, 225},
	{227, 227}, {229, 229}, {231, 232}, {236, 236}, {257, 258}, {260, 286}, {289, 289}, {291, 298},
	{303, 304}, {307, 307}, {311, 311}, {313, 315}, {323, 325},
};

/* What CM7_2 has of them, as in mpu_map.h: what it writes is closed to CM7_0. A CAN controller belongs to
 * the core that drives it (BOARD_SAT_CANS). */
#define XRDC_CAN(n) (((BOARD_SAT_CANS >> (n)) & 1) != 0 ? XRDC_RIGHTS(XRDC_NONE, XRDC_ALL) : XRDC_RIGHTS(XRDC_ALL, XRDC_NONE))
static const struct {
	uint32_t slot, rights;
} g_xrdc_shared[] = {
	{XRDC_SLOT(0x400BC000u), XRDC_RIGHTS(XRDC_NONE, XRDC_ALL)}, /* MU_2's side B (mu2.h) */
	{XRDC_SLOT(0x40274000u), XRDC_RIGHTS(XRDC_ALL, XRDC_READ)}, /* STM_0, the time base */
	{XRDC_SLOT(0x402D8000u), XRDC_RIGHTS(XRDC_ALL, XRDC_READ)}, /* MC_CGM and MC_ME: which clocks run */
	{XRDC_SLOT(0x402DC000u), XRDC_RIGHTS(XRDC_ALL, XRDC_READ)},
	{XRDC_SLOT(0x4039C000u), XRDC_RIGHTS(XRDC_ALL, XRDC_READ)}, /* CONFIGURATION_GPR: FIRC's divider */
	{XRDC_SLOT(0x40304000u), XRDC_CAN(0)},
	{XRDC_SLOT(0x40308000u), XRDC_CAN(1)},
	{XRDC_SLOT(0x4030C000u), XRDC_CAN(2)},
};

static inline uint32_t xrdc_slot_rights(uint32_t slot) {
	for (uint32_t i = 0; i < sizeof g_xrdc_shared / sizeof g_xrdc_shared[0]; i++) {
		if (g_xrdc_shared[i].slot == slot) return g_xrdc_shared[i].rights;
	}
	return XRDC_RIGHTS(XRDC_ALL, XRDC_NONE);
}

#endif
