/* boards/common/weak_irq.c — weak default(s) for the CAN interrupt vectors that the part's
 * vector table (vectors_h72x.S / vectors_h75x.S, the S32K358's vectors_s32k358.S) references but
 * only a bus-owning image defines.
 *
 * The STM32 tables wire IRQ19/IRQ20 (and IRQ159 on the 3-FDCAN H72x) to FDCANn_IT0_IRQHandler so
 * a bus-owning image can drive them: the board's CAN glue (board.mk BOARD_CAN_GLUE,
 * comm_glue_fdcan.c) provides the STRONG handlers there.
 * A CAN-less image (an eth-only node — SOME/IP, DoIP) never arms any, and a single-bus image
 * never arms FDCAN2/3, so these weak stubs are never entered — they exist only so the link
 * resolves the vectors' symbols. The linker prefers the strong CAN glue definition when
 * present, so a CAN node is unaffected and a CAN-less node needs no per-example stub.
 *
 * Why a separate object and NOT a weak alias inside the table: a same-object `.weak`/`.set`
 * alias captures the vector .word's relocation, the real handler goes unreferenced, and
 * --gc-sections deletes it — every canfd_net frame then ends in __tx_BadHandler
 * (cost a bench day on FDCAN1, then FDCAN2). A weak *function* in its own object is overridden
 * cleanly by the strong definition (verified by objdump of the vector table). */

__attribute__((weak)) void FDCAN1_IT0_IRQHandler(void) { }
__attribute__((weak)) void FDCAN2_IT0_IRQHandler(void) { }
/* referenced by the H72x table only; unreferenced (and collected) on an H75x image */
__attribute__((weak)) void FDCAN3_IT0_IRQHandler(void) { }

/* The S32K358's table names the line each of FlexCAN0..2's Rx FIFO interrupts on (IRQ110, 114,
 * 117); its CAN glue (boards/s32k358frdm/comm_glue_flexcan.c) provides the strong handlers. Each
 * part's image collects the other family's defaults, which nothing references. */
__attribute__((weak)) void FlexCAN0_1_IRQHandler(void) { }
__attribute__((weak)) void FlexCAN1_1_IRQHandler(void) { }
__attribute__((weak)) void FlexCAN2_1_IRQHandler(void) { }

/* The simulated board's table (boards/sim_m7/vectors_sim.S) names the UARTs its CAN buses arrive on
 * (IRQ0/2/4); its CAN glue, comm_glue_sim.c, provides the strong handlers. */
__attribute__((weak)) void UARTRX0_IRQHandler(void) { }
__attribute__((weak)) void UARTRX1_IRQHandler(void) { }
__attribute__((weak)) void UARTRX2_IRQHandler(void) { }

/* What the second core of a two-core board raises on the first: the H755's IRQ125, whose strong handler
 * the board's doorbell.c has where the cores share a pool, and the S32K358's IRQ203 and IRQ204, whose strong
 * handlers (xcore_release.c) are in every image that starts the other core. In every other image, a satellite's
 * included, the line is never enabled. Beside it the S32K358's IRQ216, an access the chip refused (its
 * xrdc.c). */
__attribute__((weak)) void HSEM1_IRQHandler(void) { }
__attribute__((weak)) void MU_A_1_IRQHandler(void) { }
__attribute__((weak)) void MU_A_2_IRQHandler(void) { }
__attribute__((weak)) void XRDC_IRQHandler(void) { }

/* IRQ55 = TIM7 on the H72x/H73x table: the [display] CPU profiler's sampler (boards/h735dk/cpuprof.c).
 * Never enabled in an image without it, so the default is never entered. */
__attribute__((weak)) void TIM7_IRQHandler(void) { }

/* Cross-core CpuLoad (xcore_map.h XCORE_LOAD_ADDR): a satellite image publishes its per-mille load and the
 * owner reads it, so the CpuLoad frame reports every core. Weak no-op/zero defaults so an image
 * that does neither — a single-core node, or the retiring standalone dual-core examples — links
 * without them; a two-core node's shared halves (xcore_sat.c, xcore_owner.c) override them strongly. Same weak-in-a-shared-object
 * pattern as the IRQ stubs above (this object is on every image's BSP). */
#include <stdint.h>
__attribute__((weak)) void xcore_load_pub(int core, uint16_t pm) { (void)core; (void)pm; }
__attribute__((weak)) uint16_t xcore_load_get(int core) { (void)core; return 0u; }

/* Total core load (trace_hooks.c, xcore_map.h XCORE_BUSY_ADDR): an image without the execution-change
 * hooks, or without a satellite, reports -1 — "not measurable here", never a misleading 0. */
__attribute__((weak)) void core_load_tick(void) { }
__attribute__((weak)) int core_busy_bp(void) { return -1; }
__attribute__((weak)) int core_isr_bp(void) { return -1; }
__attribute__((weak)) int core_load_window_ms(void) { return -1; }
__attribute__((weak)) int core_thread_bp(void *tcb) { (void)tcb; return -1; }
__attribute__((weak)) void xcore_busy_pub(int core, int bp) { (void)core; (void)bp; }
__attribute__((weak)) int xcore_busy_get(int core) { (void)core; return -1; }
__attribute__((weak)) void xcore_busy_watch(void) { }
