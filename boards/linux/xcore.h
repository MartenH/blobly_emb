/* xcore.h — the memory the cores of the Linux board share: one page range that board.c maps at
 * XCORE_BASE in every core's process. The cells have the offsets and names of every two-core board's
 * (docs/xcore.md; boards/h755zi/xcore.h says what each is for), so the code written against another
 * board's map reads this one.
 *
 *   +0x00   the heartbeat, +0x08 the clock release and +0x0C its identity
 *   +0x10   layout REQ, +0x14 layout ACK, +0x18 the satellite's retained boot epoch
 *   +0x20   signals of one or two words, satellite-written
 *   +0x200  the two-core trace handoff cell, its records from +0x220
 *   +0xC10  per-core load, +0xC20 per-core busy share, +0xC40 lifecycle acknowledgements
 *   +0x1000 signal channels, satellite-written: the owner maps this page read-only
 *   +0x2000 buffer pools between the cores
 *   +0xF000 the owner's window: the satellite maps it read-only
 *
 * The window keeps its contents through a reset (chip.c), as a chip's retained RAM does. */
#ifndef BLOBLY_LINUX_XCORE_H
#define BLOBLY_LINUX_XCORE_H

#include <stdint.h>

#define XCORE_BASE 0x40000000u
#define XCORE_SIZE 0x00010000u

#define XCORE_HB_MAGIC   0x4C4E5831u /* "LNX1" */
#define XCORE_CLK_MAGIC  0x434C4B52u /* "CLKR" */

#define XCORE_HB_ADDR    (XCORE_BASE + 0x0000u)
#ifndef XCORE_CLK_ADDR
#define XCORE_CLK_ADDR    (XCORE_BASE + 0x0008u)
#define XCORE_CLK_ID_ADDR (XCORE_BASE + 0x000Cu)
#endif

#define XCORE_DSB() __atomic_thread_fence(__ATOMIC_SEQ_CST)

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
#error "owner-written window runs past the end of the shared memory"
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
