/* h755_threadx target extensions: the dual-core handoff (xcore layout, cross-core trace, bulk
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
    xcore_clk_release(xcore_owner_nonce()); /* the release carries this boot's identity */
    __asm__ volatile("dsb");
}

#include "xioc.h"
#include "xcore_gen.h" /* generated: the cross-core slot contract (gen/xcore_gen.h) */
#define XCORE_POOL ((xioc_t *)XCORE_IOC_ADDR)
/* shell_m4sig — the `m4sig` command: the M4 FB's signal off cross-core IOC slot 0.
 * xioc_read is the reader half of the same xioc slot the M4 writes: wait-free,
 * latest-complete-value. n advances 100/s while the M4's 10 ms handler runs. */
static char *xcore_str(char *p, char *end, const char *s2) {
    while (*s2 && p < end) *p++ = *s2++;
    return p;
}
int shell_m4sig(unsigned char *out, int cap) {
    if (!xcore_layout_ok()) {
        /* the slots may belong to a DIFFERENT build's map — reporting them would show
         * another signal's payload as ours (codex #211 r7) */
        return (int)(xcore_str((char *)out, (char *)out + cap,
                             "cross-core layout not established (satellite absent or stale build)\n")
                     - (char *)out);
    }
    char *p = (char *)out, *end = (char *)out + cap;
    static xioc_rd_t rd; /* reader state is reader-private (comm thread only) */
    xioc_read(&XCORE_POOL[XCORE_SLOT_M4_COUNT], &rd);
    p = ps_str(p, end, "M4 FB: n ");
    p = ps_u32(p, end, rd.a);
    p = ps_str(p, end, "  acc ");
    p = ps_u32(p, end, rd.b);
    p = ps_str(p, end, "\n");
    return (int)(p - (char *)out);
}

/* shell_iocx — the `iocx` command: cross-core xioc HEALTH CHECK against the M4Stress
 * signal (the M4Churn FB publishes {k, k*K} at 500 Hz). A bounded burst of reads checks
 * the channel's two invariants across the core boundary: no torn value (b == a*K
 * exactly) and no time travel (a never decreases). The max-rate tear harness that
 * condemned cross-core LDREX/STREX lived here before the emitter (emb#110). */
int shell_iocx(unsigned char *out, int cap) {
    if (!xcore_layout_ok()) {
        return (int)(xcore_str((char *)out, (char *)out + cap,
                             "cross-core layout not established (satellite absent or stale build)\n")
                     - (char *)out);
    }
    char *p = (char *)out, *end = (char *)out + cap;
    uint32_t reads = 200000u, tears = 0u, regress = 0u, advances = 0u;
    uint32_t prev = 0u;
    xioc_rd_t rd = {0u, 0u, 0u};
    for (uint32_t i = 0; i < reads; i++) {
        xioc_read(&XCORE_POOL[XCORE_SLOT_M4_STRESS], &rd); /* slot from xcore_gen.h */
        if (rd.seq != 0u && rd.b != rd.a * XCORE_STRESS_K) tears++;
        if (rd.a < prev) regress++;
        if (rd.a > prev) advances++;
        prev = rd.a;
    }
    p = ps_str(p, end, "iocx: ");
    p = ps_u32(p, end, reads);
    p = ps_str(p, end, " reads  tears ");
    p = ps_u32(p, end, tears);
    p = ps_str(p, end, "  regressions ");
    p = ps_u32(p, end, regress);
    p = ps_str(p, end, "  fresh advances ");
    p = ps_u32(p, end, advances);
    p = ps_str(p, end, "\n");
    return (int)(p - (char *)out);
}

#include "bootcell.h" /* the boot manager <-> app cells (docs/bootloader.md) */

/* shell_boot — the `boot` command: write the SRAM4 request cell and reset into
 * the boot manager (the app->boot rung, REQ-BOOT-003). The response never
 * leaves the board — the reset preempts the ISO-TP exchange, 0x11-style: NO
 * reply to `boot` IS the ack; the tester's next move is a UDS session to the
 * boot ids. SRAM4 (D3) is already clocked — the xcore pool lives there. */
int shell_boot(unsigned char *out, int cap) {
    (void)out;
    (void)cap;
    bootcell_request(BOOTCELL_REQ_SHELL);
    NVIC_SystemReset();
    return 0; /* unreachable */
}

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

void xcore_bulk_consume(void) {
	bulk_t *p = (bulk_t *)XCORE_BULK_ADDR;
	if (!bulk_valid(p, 4u, 256u)) {
		return; /* producer hasn't initialized the pool yet (attach handshake) */
	}
	uint32_t len = 0;
	int idx;
	while ((idx = bulk_take(p, 4u, 256u, &len)) >= 0) { /* drain all published blocks this pass */
		uint8_t *b = bulk_buf(p, 4u, 256u, (uint32_t)idx);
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
		bulk_release(p, 4u, (uint32_t)idx);
	}
}
