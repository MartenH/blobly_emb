/* system_full domain (H755 CM7) target extensions: the dual-core handoff (xcore layout, cross-core trace, bulk
 * consumer and its HSEM doorbell) and the shell's own target commands (the built-in ps/bmc are
 * boards/common/shell_glue.c).
 *
 * The generic glue every generated image links — the IOC pool, the load cells and the
 * comm-thread wake semaphore — is boards/common/comm_glue.c, and the FDCAN Rx ISR the board's
 * CAN glue (boards/common/comm_glue_fdcan.c), both listed by gen/loom_build.mk (LOOM_GLUE_SRCS). This file adds only what is this image's own, and
 * defines nothing that one does: its one extra wake source arms in comm_wake_sources_arm and
 * posts through comm_wake.
 */
#include "tx_api.h"
#include <stm32h7xx.h>
#include <stddef.h>
#include "ioc.h"
#include "board.h" /* board_now_us for the cm4 rate window */
#include "xcore.h"  /* the dual-core shared-SRAM map (heartbeat, clocks-ready, IOC pool) */
#include "bulk.h" /* the portable SPSC pool (boards/common) — cross-core bulk consumer side */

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
/* shell_bulkperf — the `bulkperf` command: measure the cross-core [[bulk]] "model" pool's RAW
 * throughput, unpaced by the M4 service loop. Raises the CM4 burst flag (m4_glue.c produces
 * flat-out, word-wise, no doorbell), spin-drains take+release for a fixed window counting blocks,
 * then lowers the flag. blocks*256 B / window = the pool's cross-core bandwidth. No payload verify
 * (integrity is the paced path's job); this isolates the transport+copy rate, bounded by the CM4's
 * uncached D2->D3 SRAM4 writes. The comm thread is busy for the window (~0.2 s) — operator probe. */
void xcore_bulk_resync(void); /* re-baseline the paced-demo integrity state (defined by xcore_bulk_consume) */
int shell_bulkperf(unsigned char *out, int cap) {
    char *p = (char *)out, *end = (char *)out + cap;
    bulk_t *bp = (bulk_t *)XCORE_BULK_ADDR;
    if (!bulk_valid(bp))
        return (int)(ps_str(p, end, "bulkperf: pool not up (CM4 producer idle)\n") - (char *)out);

    volatile uint32_t *burst = (volatile uint32_t *)XCORE_BULK_BURST_ADDR;
    *burst = 1u; /* ask the CM4 to burst */
    __asm__ volatile("dmb" ::: "memory");
    uint32_t blocks = 0u, blen = 0u;
    int idx;
    uint64_t t0 = board_now_us();
    do { /* clock checked every iteration so a never-empty pool can't wedge the loop */
        idx = bulk_take(bp, &blen);
        if (idx >= 0) {
            bulk_release(bp, (uint32_t)idx);
            blocks++;
        }
    } while (board_now_us() - t0 < 200000u); /* 0.2 s window */
    uint64_t us = board_now_us() - t0;
    __asm__ volatile("dmb" ::: "memory");
    *burst = 0u; /* stop the CM4 burst */

    /* Resync the shared integrity state before the paced demo resumes. bulkperf shares the pool +
     * counters with xcore_bulk_consume: the CM4 can publish one residual WORD-pattern block after it
     * passes its while(*burst) check (xcore_bulk_consume would count it rx_bad), and g_bulk_tx_seq
     * jumped ~blocks during the burst (which would show as one huge rx_gap on the next paced block).
     * Let the CM4 land its last block, drain the pool, and re-baseline the consumer (codex #235). */
    uint64_t tq = board_now_us();
    while (board_now_us() - tq < 2000u) { /* > one CM4 produce */ }
    {
        uint32_t rl = 0u;
        int ri;
        while ((ri = bulk_take(bp, &rl)) >= 0) {
            bulk_release(bp, (uint32_t)ri);
        }
    }
    xcore_bulk_resync(); /* the next paced block re-baselines s_rx_last: no phantom gap or bad */

    uint32_t blk_s  = us ? (uint32_t)((uint64_t)blocks * 1000000u / us) : 0u;
    uint32_t kb_s   = us ? (uint32_t)((uint64_t)blocks * 256u * 1000u / us) : 0u;
    uint32_t mib_s  = us ? (uint32_t)((uint64_t)blocks * 256u * 1000000u / us / 1048576u) : 0u;
    uint32_t ns_blk = blocks ? (uint32_t)((uint64_t)us * 1000u / blocks) : 0u;

    p = ps_str(p, end, "bulkperf: 256B cross-core CM4->CM7, burst\n");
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
 * the load slots are the shared owner half's (boards/common/xcore_owner.c); what is this board's
 * is the doorbell's clock. */
void xcore_clocks_ready(void) {
    xcore_layout_request();
    /* Clock HSEM before releasing the CM4: the cross-core bulk doorbell (IRQ125) rides it, and
     * the CM4 rings it the moment it starts publishing. Enabling the peripheral clock here — from
     * the CM7's RCC, which clocks it chip-wide (there is no separate C2 enable on this part) —
     * guarantees it is live before the satellite ever touches an HSEM register. CM7-side C1IER +
     * NVIC arming happens later in comm_rx_irq_enable; rings before that just don't wake anyone. */
    RCC->AHB4ENR |= RCC_AHB4ENR_HSEMEN;
    (void)RCC->AHB4ENR;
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

/* The exec-change trace hooks (trace_hooks.c), bracketing the doorbell ISR as comm_glue_fdcan.c
 * brackets the FDCAN Rx one — guarded the same way. */
extern void _tx_execution_isr_enter(void);
extern void _tx_execution_isr_exit(void);
extern void comm_wake(void); /* comm_glue.c: post the comm thread's wake semaphore */

/* IRQ125 = HSEM1: the cross-core bulk DOORBELL. The CM4 releases the doorbell semaphore after
 * each bulk publish (m4_glue.c), which raises this interrupt on the CM7, so the comm thread wakes
 * and drains the shared pool immediately instead of waiting out the comm_rx_wait timeout. Same
 * tiny-ISR shape as the FDCAN Rx one: clear the flag, post the wake semaphore, defer the work. */
volatile uint32_t g_bulk_doorbell_irqs = 0u; /* SWD-observable: proves the cross-core IRQ fires */
void HSEM1_IRQHandler(void)
{
#ifdef TX_ENABLE_EXECUTION_CHANGE_NOTIFY
    _tx_execution_isr_enter();
#endif
    HSEM->C1ICR = 1u << XCORE_BULK_DOORBELL_SEM;  /* clear THIS core's pending flag for the semaphore */
    g_bulk_doorbell_irqs++;
    comm_wake();                            /* wake comm -> xcore_bulk_consume drains the block(s) */
#ifdef TX_ENABLE_EXECUTION_CHANGE_NOTIFY
    _tx_execution_isr_exit();
#endif
}

/* comm_glue.c calls this once, right after it creates the wake semaphore and FDCAN1 is armed, so
 * the doorbell ISR can post it. Enable CM7 notification on the doorbell semaphore and route
 * IRQ125 at the comm priority (single trace level — never nests SysTick/the Rx ISR). The HSEM
 * clock is already on (enabled in xcore_clocks_ready, before the CM4 was released). */
void comm_wake_sources_arm(void)
{
    HSEM->C1IER = 1u << XCORE_BULK_DOORBELL_SEM;
    NVIC_SetPriority(HSEM1_IRQn, 4u);
    NVIC_ClearPendingIRQ(HSEM1_IRQn); /* pristine start: drop any ring latched before arming */
    NVIC_EnableIRQ(HSEM1_IRQn);
}

/* --- [nvm]: the journal's sectors are the board's (boards/h755zi/bootmap.h NVM_*), linked
 * by the generator with the board's flash driver (boards/common/nvm_map.c, BOARD_FLASH). */

/* --- cross-core bulk CONSUMER (docs/bulk-transport.md, ecu.toml [[bulk]] "xfer") -----------
 * The CM7 half of the platform-owned bulk pool: the generated comm loop calls xcore_bulk_consume()
 * each service pass. The M4 produces seq-tagged 256 B blocks into the shared window; here we
 * drain every published block, recompute the seq-derived pattern, and count. No FB touches the
 * pool. Counters are SWD-observable (find them in build/app.map):
 *   g_bulk_rx_ok  — blocks taken AND byte-exact (the shared-window ring works cross-core)
 *   g_bulk_rx_bad — length/pattern mismatch (a torn or corrupt transfer — must stay 0)
 *   g_bulk_rx_gap — seq jumped (blocks dropped under backpressure; pairs with M4 g_bulk_tx_full)
 * A climbing g_bulk_rx_ok with g_bulk_rx_bad == 0 is the pass condition (REQ-BULK-003 on silicon). */
size_t xcore_bulk_base(void) { return (size_t)XCORE_BULK_ADDR; }

uint32_t g_bulk_rx_ok  = 0;
uint32_t g_bulk_rx_bad = 0;
uint32_t g_bulk_rx_gap = 0;
static uint32_t s_rx_last = 0;
static int s_rx_started = 0;

/* bulkperf calls this after its burst to re-baseline the paced-demo integrity check: clearing
 * s_rx_started makes the next taken block set s_rx_last afresh (no phantom rx_gap from the burst's
 * ~N-block seq jump). bulkperf also drains the pool first, so no residual word-pattern block
 * reaches the byte-pattern verify below (codex #235). */
void xcore_bulk_resync(void) { s_rx_started = 0; }

void xcore_bulk_consume(void) {
	bulk_t *p = (bulk_t *)XCORE_BULK_ADDR;
	if (!bulk_valid(p)) {
		return; /* producer hasn't initialized the pool yet (attach handshake) */
	}
	uint32_t len = 0;
	int idx;
	while ((idx = bulk_take(p, &len)) >= 0) { /* drain all published blocks this pass */
		uint8_t *b = bulk_buf(p, (uint32_t)idx);
		uint32_t seq = (uint32_t)b[0] | ((uint32_t)b[1] << 8) | ((uint32_t)b[2] << 16) |
		               ((uint32_t)b[3] << 24);
		int ok = (len == 256u);
		for (uint32_t i = 4; ok && i < 256u; i++) {
			if (b[i] != (uint8_t)(seq * XCORE_STRESS_K + i)) {
				ok = 0;
			}
		}
		if (ok) {
			/* count the NUMBER of skipped sequence numbers (blocks the M4 dropped on a full
			 * pool), not just the fact of a discontinuity — so g_bulk_rx_gap tracks the M4's
			 * g_bulk_tx_full. Blocks arrive in publish order (FIFO ring), so seq is monotonic. */
			if (s_rx_started && seq > s_rx_last + 1u) {
				g_bulk_rx_gap += seq - s_rx_last - 1u;
			}
			s_rx_last = seq;
			s_rx_started = 1;
			g_bulk_rx_ok++;
		} else {
			g_bulk_rx_bad++;
		}
		bulk_release(p, (uint32_t)idx);
	}
}
