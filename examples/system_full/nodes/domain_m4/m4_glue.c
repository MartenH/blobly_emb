/* h755_m4_app board/platform glue for the Cortex-M4 — the second core owns NO clocks,
 * NO pins, NO peripherals (the CM7 brings those up); it gets a timebase, the shared-SRAM
 * IOC pool, and the boot handshake. */
#include <stdint.h>
#include <stddef.h>
#include <stm32h7xx.h> /* HSEM registers for the cross-core bulk doorbell (CORE_CM4 build) */
#include "xcore.h"
#include "xioc.h"
#include "bulk.h" /* the portable SPSC pool (boards/common) — cross-core bulk lives in the window */
#include "xcore_gen.h" /* the GENERATED slot contract (../h755_threadx/gen — one generator run
                      * owns the cross-core map; this satellite image consumes it) */

/* --- timebase (same contract as board_now_us on the CM7) ------------------------------ */
static volatile uint32_t g_cpu_mhz = 200; /* only ever started after clocks-ready */

void board_timebase_init(void) {
	*(volatile uint32_t *)0xE000EDFCu |= (1u << 24); /* DEMCR.TRCENA */
	*(volatile uint32_t *)0xE0001004u = 0u;          /* DWT.CYCCNT = 0 */
	*(volatile uint32_t *)0xE0001000u |= 1u;         /* DWT.CTRL.CYCCNTENA */
}

uint64_t board_now_us(void) {
	static uint32_t last = 0u;
	static uint64_t acc_cycles = 0u;
	uint32_t prim;
	__asm__ volatile("mrs %0, primask; cpsid i" : "=r"(prim) : : "memory");
	uint32_t now = *(volatile uint32_t *)0xE0001004u;
	acc_cycles += (uint32_t)(now - last);
	last = now;
	uint64_t r = acc_cycles / g_cpu_mhz;
	__asm__ volatile("msr primask, %0" : : "r"(prim) : "memory");
	return r;
}

/* The shared vector table (boards/common/vectors_h75x.S) names the FDCAN1 and ETH ISRs
 * unconditionally; the M7 board.c weak defaults don't apply here (this image links
 * without board.c). This core never enables either IRQ in its NVIC — the CM7 owns
 * the bus and the MAC — so parked stubs satisfy the link and would trap loudly if
 * they ever fired. */
void FDCAN1_IT0_IRQHandler(void) {
	for (;;) {
	}
}

void ETH_IRQHandler(void) {
	for (;;) {
	}
}

/* --- cross-core bulk PRODUCER (docs/bulk-transport.md, nodes/domain/ecu.toml [[bulk]] "model") ------
 * The pool lives in the H755 shared window; the generated code externs xcore_bulk_base() and this
 * file is the pool's producer: once per service pass it fills a block and rings the doorbell. A
 * service on the CM7 (nodes/domain/app/model_detail.v) takes the blocks and checks every word. */
size_t xcore_bulk_base(void) { return (size_t)XCORE_BULK_ADDR; }

uint32_t g_bulk_tx_seq  = 0; /* the next block's number */
uint32_t g_bulk_tx_full = 0; /* loans refused, every buffer in use (REQ-BULK-002) */
static int s_model_inited = 0;

/* One block of 64 words: its number, then number + i. 0 when every buffer is in use. */
static int model_block(bulk_t *p, uint32_t seq) {
	int idx = bulk_loan(p, 32u);
	if (idx < 0) {
		return 0;
	}
	uint32_t *w = (uint32_t *)bulk_buf(p, 32u, 256u, (uint32_t)idx);
	for (uint32_t i = 0; i < 64u; i++) {
		w[i] = seq + i;
	}
	bulk_publish(p, 32u, (uint32_t)idx, 256u);

	/* Order the publication before the doorbell: bulk_publish()'s DMB sits BEFORE its ready-head
	 * store, and the HSEM release below is a Device write with no implicit ordering against that
	 * Normal-memory store. Without this barrier the release could raise IRQ125 before the new head
	 * is visible to the CM7 — the woken service would see an empty ring and wait again. */
	__asm__ volatile("dmb" ::: "memory");

	/* Ring the cross-core doorbell: a 1-step fast-take then release of HSEM semaphore 0 raises
	 * IRQ125 on the CM7 (which enabled C1IER for this semaphore), waking the service. Uncontended
	 * (only this core touches sem 0's lock, and we release it immediately), so the take always
	 * succeeds; the release value carries our COREID from the lock read-back, so we don't hardcode
	 * which core we are. */
	uint32_t rl = HSEM->RLR[XCORE_BULK_DOORBELL_SEM];          /* fast-take: lock for this core */
	HSEM->R[XCORE_BULK_DOORBELL_SEM] = rl & HSEM_R_COREID_Msk; /* release -> HSEM1 interrupt on the CM7 */
	return 1;
}

void xcore_bulk_produce(void) {
	/* "model" is the only cross-core pool, so it sits at offset 0 = XCORE_BULK_ADDR, and its
	 * geometry here is ecu.toml's (nbuf 32, bufsz 256). A second pool would move the offset. */
	bulk_t *p = (bulk_t *)XCORE_BULK_ADDR;
	/* the producer owns bring-up: init once, the consumer polls bulk_valid() before first use */
	if (!s_model_inited) {
		bulk_init(p, 32u, 256u);
		s_model_inited = 1;
	}

	/* While the CM7 raises the burst flag (the shell's bulkperf): block after block, and a full
	 * pool is waited for, so no number is skipped. */
	volatile uint32_t *burst = (volatile uint32_t *)XCORE_BULK_BURST_ADDR;
	if (*burst) {
		while (*burst) {
			if (model_block(p, g_bulk_tx_seq)) {
				g_bulk_tx_seq++;
			}
		}
		return;
	}

	/* A refused loan uses its number up all the same: the hole is how the service sees the drop. */
	if (!model_block(p, g_bulk_tx_seq++)) {
		g_bulk_tx_full++;
	}
}
