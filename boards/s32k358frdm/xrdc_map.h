/* xrdc_map.h — who may reach what on the S32K358: the table of the chip's domain controller (XRDC), which
 * stands between every bus master and the memories and registers, outside the cores
 * (docs/memory-protection.md "Outside the cores"). mpu_map.h is what each core allows itself; this is what
 * the chip allows it, and DMA, which no MPU sees. xrdc.c programs it; tools/mpumap holds it against the linker
 * scripts, mpu_map.h and the register headers.
 *
 * A bus master belongs to a domain, and a domain has a right to each stretch of memory and each peripheral:
 *   0  CM7_0, and CM7_1 which checks it in lockstep
 *   1  CM7_2
 *   2  every other master: eDMA, the test port, the Ethernet and SD-card controllers. It reaches nothing.
 *      The chip can give a DMA channel the domain of the core that set it up; here all of them are in this
 *      one, and what a channel is to reach is opened for the buffers named for it, by the driver that comes
 *      to need one
 *   3  the security core (HSE), which the chip puts there itself and locks. It keeps the whole chip
 *
 * And an access is secure or not. The cores' are, by the chip's wiring: CM7_2's too, whatever [RM] table 73
 * says (bench, docs/s32k358.md "The protection between the cores"). The other masters' are not, by their words
 * here. So a right for secure accesses alone opens nothing to domain 2, but for CM7_0: it goes into that domain
 * for as long as it takes to read what was refused there (xrdc.c), and has to reach its own memory meanwhile.
 *
 * Sources: [RM] NXP S32K3xx Reference Manual, Rev. 11, chapter 19 and its memory map (an attachment of the
 * PDF): the numbers of the masters, the access codes, which memory lies behind which controller, the slots;
 * [HAL] hal_nxp S32K358_XRDC.h, the registers and fields. That the data flash is behind controller 0 is NXP
 * support's word (community.nxp.com, "XRDC MRC instance for DFLASH"). */
#ifndef BLOBLY_S32K358FRDM_XRDC_MAP_H
#define BLOBLY_S32K358FRDM_XRDC_MAP_H

#include "S32K358_XRDC.h"
#include "bootmap.h"
#include "crash.h"
#include "s32k358frdm.h"
#include "xcore.h"

/* A domain's right, three bits ([RM] table 91): what a secure access may do, and with which of the codes that
 * let it do that another may do nothing. ALL is the one code that lets either do anything. With privileges and
 * without alike: which of the two a program needs is its core's MPU to say. */
#define XRDC_NONE 0u
#define XRDC_READ 1u
#define XRDC_SECURE 3u /* anything, for a secure access alone */
#define XRDC_ALL 7u
/* set where an access that is not secure may do anything at all */
#define XRDC_OPEN 4u
/* the rights of CM7_0 and of CM7_2, NONE, READ or ALL, as a memory's word 2 and a peripheral's word 0 both
 * hold them, with the other masters' (none) and the security core's (all) */
#define XRDC_RIGHTS(cm7_0, cm7_2)                                                                                   \
	(XRDC_PDAC_W0_D0ACP(XRDC_##cm7_0) | XRDC_PDAC_W0_D1ACP(XRDC_##cm7_2) | XRDC_PDAC_W0_D2ACP(XRDC_SECURE)          \
	 | XRDC_PDAC_W0_D3ACP(XRDC_ALL))
_Static_assert(XRDC_PDAC_W0_D0ACP_MASK == XRDC_XRDC_MRGD_W2_D0ACP_MASK
	&& XRDC_PDAC_W0_D1ACP_MASK == XRDC_XRDC_MRGD_W2_D1ACP_MASK
	&& XRDC_PDAC_W0_D2ACP_MASK == XRDC_XRDC_MRGD_W2_D2ACP_MASK
	&& XRDC_PDAC_W0_D3ACP_MASK == XRDC_XRDC_MRGD_W2_D3ACP_MASK,
	"one layout for both");

/* The domain of master n, MDA_W0_n, valid. A core's word has one form (DFMT 0), another master's the other,
 * which also says whether its accesses are secure (SA: never) and privileged (PA: as the master says). All
 * are locked until the next reset but CM7_0's own, which it changes to read the log. Master 3's is what the
 * chip writes for the security core: it is compared, never written. */
#define XRDC_CM7_0_IN(domain) (XRDC_MDA_W0_0_DFMT0_VLD_MASK | XRDC_MDA_W0_0_DFMT0_DID(domain))
#define XRDC_CORE(domain) (XRDC_CM7_0_IN(domain) | XRDC_MDA_W0_0_DFMT0_LK1_MASK)
#define XRDC_OTHER                                                                                                  \
	(XRDC_MDA_W0_1_DFMT1_VLD_MASK | XRDC_MDA_W0_1_DFMT1_LK1_MASK | XRDC_MDA_W0_1_DFMT1_DFMT_MASK                    \
	 | XRDC_MDA_W0_1_DFMT1_SA(1u) | XRDC_MDA_W0_1_DFMT1_PA(2u) | XRDC_MDA_W0_1_DFMT1_DID(2u))
#define XRDC_HSE 3u
static const uint32_t g_xrdc_masters[8] = {
	XRDC_CM7_0_IN(0u), /* CM7_0 */
	XRDC_OTHER,        /* eDMA */
	XRDC_OTHER,        /* the test port */
	XRDC_CORE(3u),     /* HSE_B */
	XRDC_CORE(0u),     /* CM7_1 */
	XRDC_OTHER,        /* EMAC, GMAC */
	XRDC_CORE(1u),     /* CM7_2 */
	XRDC_OTHER,        /* uSDHC, GMAC_1 */
};

/* The memories, first and last byte, each behind the controller (MRC) it is reached through: 0 the flash, 1
 * SRAM_0 and SRAM_1, 2 the external flash, 3 SRAM_2 and the way into the cores' TCMs from outside. What no
 * row names is closed to the domains it leaves out. Rows that overlap add up, so none does but the security
 * core's own. A controller takes 32 bytes as its smallest step. The last three rows of controller 0 are the
 * security core's to fill ([RM] 32.13.2): XRDC_HSE_ROWS is the first of them. */
#define XRDC_HSE_ROWS 13u
/* What the chip's start-up code fills them with, locked and open to every master (bench, 2026-12-27: rows 14
 * and 15, access 0xFFF; 13 it leaves empty): the first part of the flash that is programmed once, and the end
 * of the code flash, where its own program lies. Neither holds anything of the images', and nothing takes the
 * right away, so to these two CM7_2 is held by its own MPU alone, and DMA by nothing. */
static const struct {
	uint32_t first, last;
} g_xrdc_chips_rows[] = {
	{0x1B000000u, 0x1B0006FFu},
	{0x00BF4000u, 0x00BFFFFFu},
};
struct xrdc_memory {
	uint32_t mrc, first, last, rights;
};
#define XRDC_SRAM_0 0x20400000u
#define XRDC_SRAM_1 0x20440000u
#define XRDC_RECORD (CRASH_WORDS * 4u)
#define XRDC_CRASH_1 (CRASH_ADDR + XRDC_RECORD) /* CM7_2's crash record */
static const struct xrdc_memory g_xrdc_memories[] = {
	/* CM7_0's program, and CM7_2's, which CM7_0 looks into before it starts it */
	{0, BOOT_BASE, BOARD_SAT_VTOR - 1u, XRDC_RIGHTS(ALL, NONE)},
	{0, BOARD_SAT_VTOR, BOARD_SAT_VTOR + 0x7FFFFu, XRDC_RIGHTS(READ, READ)},
	{0, 0x10000000u, 0x1001FFFFu, XRDC_RIGHTS(ALL, NONE)},  /* the data flash, with the journal */
	{0, 0x1B000000u, 0x1B001FFFu, XRDC_RIGHTS(READ, NONE)}, /* the flash that is programmed once */
	{1, XRDC_SRAM_0, XRDC_SRAM_1 - 1u, XRDC_RIGHTS(ALL, NONE)},
	{1, XRDC_SRAM_1, XCORE_BASE - 1u, XRDC_RIGHTS(READ, ALL)},
	{3, XCORE_BASE, XCORE_SAT_BASE - 1u, XRDC_RIGHTS(ALL, READ)}, /* the shared memory, a half each */
	{3, XCORE_SAT_BASE, XCORE_SAT_BASE + XCORE_HALF - 1u, XRDC_RIGHTS(READ, ALL)},
	{3, XCORE_SAT_BASE + XCORE_HALF, XRDC_CRASH_1 - 1u, XRDC_RIGHTS(ALL, NONE)},
	{3, XRDC_CRASH_1, XRDC_CRASH_1 + XRDC_RECORD - 1u, XRDC_RIGHTS(ALL, ALL)},
	{3, XRDC_CRASH_1 + XRDC_RECORD, XCORE_BASE + XCORE_SIZE - 1u, XRDC_RIGHTS(ALL, NONE)},
	/* the security core's: its own program and what else we do not know of */
	{0, 0u, 0xFFFFFFFFu, XRDC_RIGHTS(NONE, NONE)},
	{1, 0u, 0xFFFFFFFFu, XRDC_RIGHTS(NONE, NONE)},
	{2, 0u, 0xFFFFFFFFu, XRDC_RIGHTS(NONE, NONE)},
	{3, 0u, 0xFFFFFFFFu, XRDC_RIGHTS(NONE, NONE)},
};

/* The registers: a slot is 16 KB from 0x40000000 on. The slots that this chip has ([RM], the memory map),
 * first and last: CM7_0's alone unless g_xrdc_shared says otherwise. A slot whose word does not count is open
 * to every master, so the rest get CM7_0's word too, and only for these is it read back: what a slot that
 * the chip does not have reads as is not said. */
#define XRDC_SLOT(address) (((address) - 0x40000000u) >> 14)
#define XRDC_SLOTS 384u
static const uint16_t g_xrdc_slots[][2] = {
	{3, 3},     {32, 36},   {38, 42},   {44, 47},   {128, 149}, {151, 171}, {173, 173}, {175, 175},
	{177, 188}, {191, 191}, {193, 209}, {212, 217}, {219, 221}, {223, 225}, {227, 227}, {229, 229},
	{231, 232}, {236, 236}, {257, 258}, {260, 283}, {285, 286}, {289, 289}, {291, 298}, {303, 304},
	{307, 307}, {311, 311}, {313, 315}, {323, 325},
};

/* The chip's own start-up code has locked some slots before any image runs, for the security core. [RM] names
 * four in two places (19.1.7, 32.13.3) that differ on which and on what the word opens, so a word found locked
 * there stays, whatever it opens. It only has to leave the cores what they use of the slot. */
static const struct {
	uint32_t slot, needs;
} g_xrdc_chips[] = {
	{XRDC_SLOT(0x4026C000u), 0u}, /* the flash controller's second set of registers, the security core's */
	{XRDC_SLOT(0x402F0000u), 0u}, /* and the flash's */
	{XRDC_SLOT(0x402EC000u), XRDC_PDAC_W0_D0ACP(XRDC_ALL)}, /* the flash's first, CM7_0's (flash_c40.c) */
	{XRDC_SLOT(0x4039C000u), XRDC_PDAC_W0_D0ACP(XRDC_READ) | XRDC_PDAC_W0_D1ACP(XRDC_READ)}, /* below */
};

/* What CM7_2 has of them, as in mpu_map.h: what it writes is closed to CM7_0. A CAN controller belongs to
 * the core that drives it (BOARD_SAT_CANS). */
#define XRDC_CAN(n) (((BOARD_SAT_CANS >> (n)) & 1) != 0 ? XRDC_RIGHTS(NONE, ALL) : XRDC_RIGHTS(ALL, NONE))
static const struct {
	uint32_t slot, rights;
} g_xrdc_shared[] = {
	{XRDC_SLOT(0x400BC000u), XRDC_RIGHTS(NONE, ALL)}, /* MU_2's side B (mu2.h) */
	{XRDC_SLOT(0x40274000u), XRDC_RIGHTS(ALL, READ)}, /* STM_0, the time base */
	{XRDC_SLOT(IP_XRDC_BASE), XRDC_RIGHTS(ALL, READ)}, /* the controller itself, for its log (xrdc.c) */
	{XRDC_SLOT(0x402D8000u), XRDC_RIGHTS(ALL, READ)}, /* MC_CGM and MC_ME: which clocks run */
	{XRDC_SLOT(0x402DC000u), XRDC_RIGHTS(ALL, READ)},
	{XRDC_SLOT(0x40290000u), XRDC_RIGHTS(ALL, READ)}, /* SIUL2 and DCM: which chip this is and how it is set */
	{XRDC_SLOT(0x402AC000u), XRDC_RIGHTS(ALL, READ)}, /* up, which a debugger on CM7_2's port reads first */
	{XRDC_SLOT(0x4039C000u), XRDC_RIGHTS(ALL, READ)}, /* CONFIGURATION_GPR: FIRC's divider */
	{XRDC_SLOT(0x40304000u), XRDC_CAN(0)},
	{XRDC_SLOT(0x40308000u), XRDC_CAN(1)},
	{XRDC_SLOT(0x4030C000u), XRDC_CAN(2)},
};

static inline uint32_t xrdc_slot_rights(uint32_t slot) {
	for (uint32_t i = 0; i < sizeof g_xrdc_shared / sizeof g_xrdc_shared[0]; i++) {
		if (g_xrdc_shared[i].slot == slot) return g_xrdc_shared[i].rights;
	}
	return XRDC_RIGHTS(ALL, NONE);
}

/* what is to be read back of a slot: nothing, its whole word, or what the cores need of it */
enum xrdc_slot_kind { XRDC_SLOT_UNKNOWN, XRDC_SLOT_OURS, XRDC_SLOT_CHIPS };
static inline enum xrdc_slot_kind xrdc_slot_kind(uint32_t slot, uint32_t *needs) {
	for (uint32_t i = 0; i < sizeof g_xrdc_chips / sizeof g_xrdc_chips[0]; i++) {
		if (g_xrdc_chips[i].slot != slot) continue;
		*needs = g_xrdc_chips[i].needs;
		return XRDC_SLOT_CHIPS;
	}
	for (uint32_t i = 0; i < sizeof g_xrdc_slots / sizeof g_xrdc_slots[0]; i++) {
		if (g_xrdc_slots[i][0] <= slot && slot <= g_xrdc_slots[i][1]) return XRDC_SLOT_OURS;
	}
	return XRDC_SLOT_UNKNOWN;
}

#endif
