/* xcore.h — the S32K358 two-core shared-memory map (SRAM_2, 0x20480000, 256 KB; plan D3, D16).
 *
 * SRAM_2 is reachable from CM7_0 (the owner) and CM7_2 (the satellite) and UNCACHED on both by
 * policy (D-caches off, plan D11), so plain volatile accesses are coherent. Neither image's linker
 * script claims it (threadx.ld, threadx_cm7_2.ld): the layout is this header, included by both images.
 * The cells keep the offsets boards/h755zi/xcore.h gives them in its window, and the names, so the
 * code written against that header reads this one; what each cell is for, and why each handshake
 * has the shape it has, is stated there and in docs/xcore.md, once. The first 64 KB are laid out;
 * the rest of the window is unused.
 *
 *   +0x00   heartbeat: XCORE_HB_MAGIC + a free-running counter; reserved, no current image writes it
 *   +0x08   the clock release (magic) and +0x0C its identity, owner-written, satellite-consumed
 *   +0x10   layout REQ, +0x14 layout ACK, +0x18 the satellite's retained boot epoch
 *   +0x20   cross-core IOC pool: xioc_t[XCORE_IOC_N], satellite-written
 *   +0x200  the two-core trace handoff cell, its records from +0x220
 *   +0xC10  per-core load, +0xC20 per-core busy share, +0xC40 lifecycle acknowledgements
 *   +0x1000 signal channels, satellite-written: word cells, then xioc_n rings
 *   +0x2000 cross-core bulk pools
 *   +0xF000 the owner-written window: layout ack, boot nonce, the lifecycle command channel, then
 *           the owner -> satellite channels, laid out the same way
 *
 * What differs from the H755:
 *  - CM7_2 does not run until CM7_0 starts it (board_core2_start), and a reset stops it again, so
 *    the clock release is never waited on for long. It is kept, consumed and carrying its identity
 *    as there: SRAM_2 keeps its contents through a functional reset, and the identity is what a
 *    satellite binds to.
 *  - No exclusive (LDREX/STREX) may be used on this part at all, between the cores or within one
 *    (plan D18, scripts/check_exclusives.sh); xioc.h never used one.
 *  - The doorbell is MSCM's core-to-core interrupt 0 (board.c, board_doorbell_ring), not a
 *    semaphore. No current image rings it.
 *  - After a destructive reset CM7_0's reset.S has zeroed the window with the rest of SRAM (its
 *    ECC init) before either core reads it. */
#ifndef BLOBLY_S32K358_XCORE_H
#define BLOBLY_S32K358_XCORE_H

#include <stdint.h>

#define XCORE_BASE 0x20480000u
#define XCORE_SIZE 0x00040000u

#define XCORE_HB_MAGIC   0x434D3732u /* "CM72" */
#define XCORE_CLK_MAGIC  0x434C4B52u /* "CLKR" */

#define XCORE_HB_ADDR    (XCORE_BASE + 0x0000u)
#ifndef XCORE_CLK_ADDR
#define XCORE_CLK_ADDR    (XCORE_BASE + 0x0008u)
#define XCORE_CLK_ID_ADDR (XCORE_BASE + 0x000Cu)
#endif

#if defined(__arm__) || defined(__ARM_ARCH)
#define XCORE_DSB() __asm__ volatile("dsb" ::: "memory")
#else
#define XCORE_DSB() __atomic_thread_fence(__ATOMIC_SEQ_CST)
#endif

/* owner: release the satellite under this boot's identity, written before the magic */
static inline void xcore_clk_release(uint32_t id) {
	*(volatile uint32_t *)XCORE_CLK_ID_ADDR = id;
	XCORE_DSB();
	*(volatile uint32_t *)XCORE_CLK_ADDR = XCORE_CLK_MAGIC;
	XCORE_DSB();
}

/* owner, or a boot manager parking the satellite: no release stands */
static inline void xcore_clk_retract(void) {
	*(volatile uint32_t *)XCORE_CLK_ADDR = 0u;
	*(volatile uint32_t *)XCORE_CLK_ID_ADDR = 0u;
	XCORE_DSB();
}

/* owner: a new boot — no earlier release's identity stands */
static inline void xcore_clk_forget(void) {
	*(volatile uint32_t *)XCORE_CLK_ID_ADDR = 0u;
	XCORE_DSB();
}

/* satellite, after xcore_clk_take: the identity of the release it consumed, 0 when there is none
 * or the cell already holds a later release whose magic is still waiting to be taken */
static inline uint32_t xcore_clk_released_id(void) {
	uint32_t id = *(volatile uint32_t *)XCORE_CLK_ID_ADDR;
	XCORE_DSB();
	if (*(volatile uint32_t *)XCORE_CLK_ADDR == XCORE_CLK_MAGIC) {
		return 0u;
	}
	return id;
}

/* satellite: park until released, then consume the release */
static inline void xcore_clk_take(void) {
	volatile uint32_t *clk = (volatile uint32_t *)XCORE_CLK_ADDR;
	while (*clk != XCORE_CLK_MAGIC) {
	}
	*clk = 0u;
	XCORE_DSB();
}

#ifndef XCORE_LAYOUT_REQ_ADDR /* the three together, overridable for the host test */
#define XCORE_LAYOUT_REQ_ADDR (XCORE_BASE + 0x0010u)
#define XCORE_LAYOUT_ACK_ADDR (XCORE_BASE + 0x0014u)
#define XCORE_EPOCH_ADDR      (XCORE_BASE + 0x0018u)
#endif
#define XCORE_IOC_ADDR        (XCORE_BASE + 0x0020u)
#define XCORE_IOC_N           4

#define XCORE_TRC_ADDR     (XCORE_BASE + 0x0200u)
#define XCORE_TRC_SVC_IDX  4u
#define XCORE_TRC_BUF_ADDR (XCORE_BASE + 0x0220u)
#define XCORE_TRC_MAX_REC  256u
#define XCORE_TRC_OP_ARM   1u
#define XCORE_TRC_OP_SNAP  2u

#ifndef XCORE_LOAD_ADDR /* overridable for the host test */
#define XCORE_LOAD_ADDR (XCORE_BASE + 0x0C10u)
#endif
#ifndef XCORE_BUSY_ADDR
#define XCORE_BUSY_ADDR (XCORE_BASE + 0x0C20u)
#endif

#ifndef XCORE_XW_ADDR /* overridable for the host test */
#define XCORE_XW_ADDR (XCORE_BASE + 0x1000u)
#endif
#define XCORE_XW_MAX  0x1000u

#define XCORE_BULK_ADDR (XCORE_BASE + 0x2000u)
#define XCORE_BULK_MAX  0xD000u

#ifndef XCORE_OW_BASE
#define XCORE_OW_BASE (XCORE_BASE + 0xF000u)
#if XCORE_BULK_ADDR + XCORE_BULK_MAX > XCORE_OW_BASE
#error "cross-core bulk window overlaps the owner-written window"
#endif
#if XCORE_OW_BASE + 0x1000u > XCORE_BASE + XCORE_SIZE
#error "owner-written window runs past the end of SRAM_2"
#endif
#endif
#define XCORE_OW_ACK_ADDR   (XCORE_OW_BASE + 0x00u) /* owner: xcore_ow_ack(nonce ^ LAYOUT_ID), 0 = retracted */
#define XCORE_OW_NONCE_ADDR (XCORE_OW_BASE + 0x04u) /* owner: retained boot nonce, odd, new per boot */
#define XCORE_OW_LIFE_OFF   0x20u
#define XCORE_OW_CH_OFF     0xA0u
#define XCORE_OW_LIFE_ADDR  (XCORE_OW_BASE + XCORE_OW_LIFE_OFF)
#define XCORE_OW_CH_ADDR    (XCORE_OW_BASE + XCORE_OW_CH_OFF)
#define XCORE_OW_MAX        0x0F60u
#if XCORE_OW_CH_OFF + XCORE_OW_MAX > 0x1000u
#error "the owner window's channels run past the window"
#endif

#define XCORE_LIFE_CMD_WORDS  4u
#define XCORE_LIFE_ACK_WORDS  3u
#define XCORE_LIFE_CMD_BYTES  0x80u /* XIOC_N_BYTES(XCORE_LIFE_CMD_WORDS) */
#define XCORE_LIFE_ACK_STRIDE 0x60u /* XIOC_N_BYTES(XCORE_LIFE_ACK_WORDS) */
#define XCORE_LIFE_CORES      8u
#if XCORE_OW_LIFE_OFF + XCORE_LIFE_CMD_BYTES > XCORE_OW_CH_OFF
#error "the lifecycle command channel overlaps the owner window's channels"
#endif

/* the ack value for nonce ^ layout id: never 0, which is the retraction */
static inline uint32_t xcore_ow_ack(uint32_t v) {
	return v != 0u ? v : 0x4C594F31u; /* 'LYO1' */
}

#ifndef XCORE_LIFE_ACK_ADDR
#define XCORE_LIFE_ACK_ADDR (XCORE_BASE + 0x0C40u)
#if XCORE_LIFE_ACK_ADDR < XCORE_BUSY_ADDR + 8u * 4u || \
    XCORE_LIFE_ACK_ADDR + (XCORE_LIFE_CORES - 1u) * XCORE_LIFE_ACK_STRIDE > XCORE_BASE + 0x0F00u || \
    XCORE_LIFE_ACK_ADDR + (XCORE_LIFE_CORES - 1u) * XCORE_LIFE_ACK_STRIDE > XCORE_XW_ADDR
#error "lifecycle acknowledgements overlap the busy slots, the boot cells (from +0xF00) or the wide-signal window"
#endif
#endif

/* the functions over this map, shared by every two-core board: boards/common/xcore_owner.c and
 * xcore_sat.c (board.mk BOARD_XCORE_OWNER / BOARD_XCORE_SAT) */
#include "xcore_api.h"

#endif
