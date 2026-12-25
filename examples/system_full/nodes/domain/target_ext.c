/* system_full domain (H755 CM7) target extensions: the dual-core handoff (xcore layout, cross-core
 * trace) and the shell's own target commands (the built-in ps/bmc are
 * boards/common/shell_glue.c).
 *
 * The generic glue every generated image links — the IOC pool, the load cells and the
 * comm-thread wake semaphore — is boards/common/comm_glue.c, and the FDCAN Rx ISR the board's
 * CAN glue (boards/common/comm_glue_fdcan.c), both listed by gen/loom_build.mk (LOOM_GLUE_SRCS). This file adds only what is
 * this image's own.
 */
#include "tx_api.h"
#include <stddef.h>
#include "ioc.h"
#include "board.h" /* board_now_us for the cm4 rate window */
#include "xcore.h"  /* the dual-core shared-SRAM map (heartbeat, clocks-ready, IOC pool) */
#include "bulk.h" /* the portable SPSC pool (boards/common): bulkperf reads its cursors */

/* output helpers for this node's own shell commands (the built-ins are boards/common/shell_glue.c) */
static char *ps_str(char *p, char *end, const char *s) {
    while (*s && p < end) *p++ = *s++;
    return p;
}
static char *ps_u32(char *p, char *end, unsigned v) {
    char d[10]; int n = 0;
    if (!v) { if (p < end) *p++ = '0'; return p; }
    while (v) { d[n++] = (char)('0' + v % 10u); v /= 10u; }
    while (n && p < end) *p++ = d[--n];
    return p;
}
/* shell_bulkperf — the `bulkperf` command: what the cross-core [[bulk]] "model" pool gets through when
 * the CM4 does not pace itself. Raises the CM4's burst flag (m4_glue.c then fills blocks one after
 * another) for a fixed time and counts the blocks the service (app/model_detail.v) gave back in it:
 * filled, handed over, copied out and checked. The pool has one consumer and this is not it, so the
 * comm thread only sleeps here (~0.2 s: an operator's probe) and the FBs keep the core. */
int shell_bulkperf(unsigned char *out, int cap) {
    char *p = (char *)out, *end = (char *)out + cap;
    bulk_t *bp = (bulk_t *)XCORE_BULK_ADDR;
    if (!bulk_valid(bp, 32u, 256u))
        return (int)(ps_str(p, end, "bulkperf: pool not up (CM4 producer idle)\n") - (char *)out);

    volatile uint32_t *burst = (volatile uint32_t *)XCORE_BULK_BURST_ADDR;
    uint32_t from = XIOC_LD(&bp->f_head); /* the buffers given back so far */
    uint64_t t0 = board_now_us();
    *burst = 1u;
    tx_thread_sleep(200u);
    uint32_t blocks = XIOC_LD(&bp->f_head) - from;
    uint64_t us = board_now_us() - t0;
    *burst = 0u;

    uint32_t blk_s  = us ? (uint32_t)((uint64_t)blocks * 1000000u / us) : 0u;
    uint32_t kb_s   = us ? (uint32_t)((uint64_t)blocks * 256u * 1000u / us) : 0u;
    uint32_t mib_s  = us ? (uint32_t)((uint64_t)blocks * 256u * 1000000u / us / 1048576u) : 0u;
    uint32_t ns_blk = blocks ? (uint32_t)((uint64_t)us * 1000u / blocks) : 0u;

    p = ps_str(p, end, "bulkperf: 256B cross-core CM4->CM7, burst, checked\n");
    p = ps_u32(p, end, blocks);       p = ps_str(p, end, " blk in ");
    p = ps_u32(p, end, (uint32_t)us); p = ps_str(p, end, " us\n");
    p = ps_u32(p, end, blk_s);        p = ps_str(p, end, " blk/s  ");
    p = ps_u32(p, end, kb_s);         p = ps_str(p, end, " KB/s  ");
    p = ps_u32(p, end, mib_s);        p = ps_str(p, end, " MiB/s\n");
    p = ps_u32(p, end, ns_blk);       p = ps_str(p, end, " ns/blk\n");
    return (int)(p - (char *)out);
}

/* xcore_clocks_ready — the boot handshake's CM7 half: called once after board_clock_init, it
 * releases the parked CM4 (its SysTick assumes the final 200 MHz HCLK). The layout request and
 * the load slots are the shared owner half's (boards/common/xcore_owner.c). */
void xcore_clocks_ready(void) {
    xcore_layout_request();
    /* Clear a retained bulkperf burst request: if the CM7 reset while a burst was in flight,
     * the CM4 would otherwise stay in its while(*burst) loop forever after this boot (no FB, no
     * paced producer). SRAM4 is retained, so clear it before releasing the CM4 (codex #235 r3). */
    *(volatile uint32_t *)XCORE_BULK_BURST_ADDR = 0u;
    xcore_clk_release(xcore_owner_nonce()); /* the release carries this boot's identity */
    __asm__ volatile("dsb");
}

#include "xioc.h"
#include "xcore_gen.h" /* generated: the cross-core slot contract (gen/xcore_gen.h) */
/* NOTE: m4sig / iocx / boot shell commands are h755_threadx-specific (M4 signal slots, the
 * boot request cell) and are NOT part of this node's [shell] (commands = ["bulkperf"]). They
 * were trimmed from this per-node copy — the domain shell is bulkperf + the built-in ps/bmc. */

/* --- [nvm]: the journal's sectors are the board's (boards/h755zi/bootmap.h NVM_*), linked
 * by the generator with the board's flash driver (boards/common/nvm_map.c, BOARD_FLASH). */

/* where the shared window's [[bulk]] pools start; this core's end of `model` is a service's
 * (app/model_detail.v) */
size_t xcore_bulk_base(void) { return (size_t)XCORE_BULK_ADDR; }
