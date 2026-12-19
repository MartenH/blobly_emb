#ifndef BLOBLY_S32K358_DUAL_H
#define BLOBLY_S32K358_DUAL_H

/* What the two images of examples/s32k358_dual share: where each of their cells sits in the
 * board's shared window (boards/s32k358frdm/xcore.h), and the accesses to them, which V cannot
 * write as volatile. Static inline, so each image's app.c holds its own copies. One writer per
 * cell:
 *
 *   CM7_2 writes  the heartbeat (XCORE_HB_ADDR: the magic once its channels are initialised, then
 *                 a counter), the pattern (a 4-word xioc_n channel, the first in the wide window:
 *                 {n, n * K, ~n, n ^ DUAL_PAT_X} for n counting up, as fast as it can), and the
 *                 bell cell (IOC pool slot 0: the doorbells it took and the ones it rang)
 *   CM7_0 writes  the command (a 2-word xioc_n channel, the first in the owner-written window:
 *                 CM7_2's blink half-period in microseconds, and the doorbells CM7_0 took)
 */
#include <stdint.h>
#include "xcore.h"
#include "xioc.h"

#define DUAL_PAT_WORDS 4u
#define DUAL_CMD_WORDS 2u
#define DUAL_PAT_X 0xA5A55A5Au
#define DUAL_MSCM_CPXNUM 0x40260004u /* MSCM CPXNUM: the number of the core that reads it */
#define DUAL_ITCMCR 0xE000EF90u
#define DUAL_DTCMCR 0xE000EF94u

static inline xioc_n_t *dual_pat(void) {
	return (xioc_n_t *)(uintptr_t)XCORE_XW_ADDR;
}

static inline xioc_n_t *dual_cmd(void) {
	return (xioc_n_t *)(uintptr_t)XCORE_OW_CH_ADDR;
}

static inline xioc_t *dual_bell(void) {
	return (xioc_t *)(uintptr_t)XCORE_IOC_ADDR;
}

static inline volatile uint32_t *dual_hb(void) {
	return (volatile uint32_t *)(uintptr_t)XCORE_HB_ADDR;
}

/* ---- both ---- */

static inline uint32_t dual_cpxnum(void) {
	return *(volatile uint32_t *)(uintptr_t)DUAL_MSCM_CPXNUM;
}

static inline uint32_t dual_bells_taken(void) {
	return g_doorbell_taken;
}

static inline uint32_t dual_bells_rung(void) {
	return g_doorbell_rung;
}

static inline uint32_t dual_timebase_fault(void) {
	return g_timebase_fault;
}

/* ---- CM7_0 ---- */

/* before CM7_2 is started: a heartbeat left from an earlier boot retracted, and the command
 * channel initialised */
static inline void dual_owner_init(uint32_t seed) {
	dual_hb()[0] = 0u;
	dual_hb()[1] = 0u;
	xioc_n_init(dual_cmd(), DUAL_CMD_WORDS, seed);
}

/* CM7_2 released under this boot's identity and started at its image's vector table */
static inline void dual_sat_start(uint32_t id) {
	xcore_clk_release(id);
	board_core2_start(BOARD_SAT_VTOR);
}

static inline void dual_cmd_pub(uint32_t half_us, uint32_t taken) {
	uint32_t w[DUAL_CMD_WORDS] = {half_us, taken};
	xioc_n_write(dual_cmd(), w);
}

/* 1 once CM7_2 has initialised its channels in this boot */
static inline int32_t dual_sat_up(void) {
	return dual_hb()[0] == XCORE_HB_MAGIC;
}

static inline uint32_t dual_hb_count(void) {
	return dual_hb()[1];
}

/* st = {rd_seq, w[4]}: 1 when w holds a newer pattern than before the call */
static inline int32_t dual_pat_read(uint32_t *st) {
	return xioc_n_read(dual_pat(), &st[0], &st[1], DUAL_PAT_WORDS);
}

/* 1 when the four words are one pattern */
static inline int32_t dual_pat_whole(const uint32_t *w) {
	return w[1] == w[0] * XCORE_STRESS_K && w[2] == ~w[0] && w[3] == (w[0] ^ DUAL_PAT_X);
}

/* st = {seq, taken, rung}: CM7_2's bell counts, the latest read */
static inline void dual_bell_read(uint32_t *st) {
	xioc_read(dual_bell(), (xioc_rd_t *)st);
}

static inline uint32_t dual_core2_fault(void) {
	return g_core2_fault;
}

static inline int32_t dual_clock_ok(void) {
	return g_clock_fault == 0u;
}

/* Opens clock gates in MC_ME partition `prtn`'s COFB set 0 by MC_ME's sequence (CLKEN, PCONF.PCE,
 * PUPD.PCUD, the key pair, then STAT) and returns the set's status register after it. Partition n's
 * registers sit at 0x100 + 0x200 * n: PCONF +0x0, PUPD +0x4, COFB0_STAT +0x10, COFB0_CLKEN +0x30
 * ([HAL] S32K358_MC_ME.h). These are gates of blocks this bench image only READS (below); the
 * gates the board runs on are board.c's. */
#define DUAL_MC_ME 0x402DC000u

static inline volatile uint32_t *dual_reg(uint32_t base, uint32_t off) {
	return (volatile uint32_t *)(uintptr_t)(base + off);
}

static inline uint32_t dual_cofb0_open(uint32_t prtn, uint32_t mask) {
	uint32_t p = 0x100u + 0x200u * prtn;
	volatile uint32_t *stat = dual_reg(DUAL_MC_ME, p + 0x10u);
	if ((*stat & mask) != mask) {
		*dual_reg(DUAL_MC_ME, p + 0x30u) |= mask;
		*dual_reg(DUAL_MC_ME, p + 0x0u) |= 1u;
		*dual_reg(DUAL_MC_ME, p + 0x4u) |= 1u;
		*dual_reg(DUAL_MC_ME, 0x0u) = 0x5AF0u;
		*dual_reg(DUAL_MC_ME, 0x0u) = 0xA50Fu;
		for (uint32_t t = 0u; t < 1000000u && (*stat & mask) != mask; t++) {
		}
	}
	return *stat;
}

/* The record of plan D17: what XRDC (the domain controller) and SEMA42 (the hardware semaphores)
 * hold before either is configured, as CM7_0 reads them at boot, before CM7_2 runs. Nothing is
 * written but one clock gate: XRDC's is open at reset (partition 1 REQ30), SEMA42's is closed
 * (partition 2 REQ24) and a gated read faults, so it is opened first. out[DUAL_DOM_WORDS]:
 *   [0] XRDC CR   [1..3] HWCFG0..2   [4..11] MDA_W0_0..7
 *   [12] PRTN2_COFB0_STAT as found   [13] the same after the gate was asked for
 *   [14..17] SEMA42 GATE0..15, four gates a word   [18] RSTGT
 * [14..18] stay 0xFFFFFFFF when the gate did not open. Addresses: [HAL] S32K358_XRDC.h and
 * S32K358_SEMA42.h; the gates' numbers RTD's Clock_Ip_Data.c (SEMA42_CLK, XRDC_CLK). */
#define DUAL_DOM_WORDS 19u
#define DUAL_XRDC 0x40278000u
#define DUAL_SEMA42 0x40460000u
#define DUAL_SEMA42_GATE (1u << 24)

static inline void dual_domains_read(uint32_t *out) {
	out[0] = *dual_reg(DUAL_XRDC, 0x000u);
	for (uint32_t i = 0u; i < 3u; i++) out[1u + i] = *dual_reg(DUAL_XRDC, 0x0F0u + 4u * i);
	for (uint32_t i = 0u; i < 8u; i++) out[4u + i] = *dual_reg(DUAL_XRDC, 0x800u + 0x20u * i);
	out[12] = *dual_reg(DUAL_MC_ME, 0x510u);
	out[13] = dual_cofb0_open(2u, DUAL_SEMA42_GATE);
	for (uint32_t i = 14u; i < DUAL_DOM_WORDS; i++) out[i] = 0xFFFFFFFFu;
	if ((out[13] & DUAL_SEMA42_GATE) != 0u) {
		for (uint32_t i = 0u; i < 4u; i++) out[14u + i] = *dual_reg(DUAL_SEMA42, 4u * i);
		out[18] = *(volatile uint16_t *)(uintptr_t)(DUAL_SEMA42 + 0x42u);
	}
}

/* Opens the gates of the two error-reporting modules, closed at reset, so that a memory error
 * during the run is on record and the bench can read their status registers at the end: ERM_0
 * (partition 1 REQ23) and ERM_1 (partition 0 REQ3; RTD's Clock_Ip_Data.c ERM0_CLK, ERM1_CLK).
 * Nothing in either module is written. Returns bit 0 = ERM_0's gate open, bit 1 = ERM_1's. */
static inline uint32_t dual_erm_open(void) {
	uint32_t r = 0u;
	if ((dual_cofb0_open(1u, 1u << 23) & (1u << 23)) != 0u) r |= 1u;
	if ((dual_cofb0_open(0u, 1u << 3) & (1u << 3)) != 0u) r |= 2u;
	return r;
}

/* ---- CM7_2 ---- */

static inline uint32_t dual_itcmcr(void) {
	return *(volatile uint32_t *)(uintptr_t)DUAL_ITCMCR;
}

static inline uint32_t dual_dtcmcr(void) {
	return *(volatile uint32_t *)(uintptr_t)DUAL_DTCMCR;
}

/* the release consumed (parked until it is there), and the identity it carried */
static inline uint32_t dual_sat_take(void) {
	xcore_clk_take();
	return xcore_clk_released_id();
}

/* its channels initialised, then the heartbeat's magic: CM7_0 reads nothing of CM7_2's before it */
static inline void dual_sat_init(uint32_t seed) {
	xioc_n_init(dual_pat(), DUAL_PAT_WORDS, seed);
	xioc_init(dual_bell());
	dual_hb()[1] = 0u;
	XCORE_DSB();
	dual_hb()[0] = XCORE_HB_MAGIC;
}

static inline void dual_pat_pub(uint32_t n) {
	uint32_t w[DUAL_PAT_WORDS] = {n, n * XCORE_STRESS_K, ~n, n ^ DUAL_PAT_X};
	xioc_n_write(dual_pat(), w);
}

static inline void dual_hb_pub(uint32_t n) {
	dual_hb()[1] = n;
}

static inline void dual_bell_pub(uint32_t taken, uint32_t rung) {
	xioc_write(dual_bell(), taken, rung);
}

/* st = {rd_seq, half_us, taken}: 1 when it holds a newer command than before the call */
static inline int32_t dual_cmd_read(uint32_t *st) {
	return xioc_n_read(dual_cmd(), &st[0], &st[1], DUAL_CMD_WORDS);
}

#endif
