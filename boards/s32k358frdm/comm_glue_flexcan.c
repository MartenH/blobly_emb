/* boards/s32k358frdm/comm_glue_flexcan.c — the S32K358's CAN glue (board.mk BOARD_CAN_GLUE):
 * the enhanced Rx FIFO interrupts of FlexCAN0..2, which wake the comm thread.
 *
 * loom2v lists it in gen/loom_build.mk (LOOM_GLUE_SRCS) beside boards/common/comm_glue.c, which
 * owns the wake semaphore and calls comm_can_rx_arm once per bus the node owns and
 * comm_can_rx_rearm before every wait. A bus index is a controller's number, as it is the driver's
 * name for it.
 *
 * THE INTERRUPT IS MASKED BY ITS OWN HANDLER. The driver stays polled (driver/can/can_flexcan.c:
 * the comm thread drains the FIFO through blob_can_recv), and the FIFO's data-available flag
 * cannot be acknowledged without taking the frame: writing ERFSR.ERFDA is the pop. So the
 * handler clears the interrupt's enable instead and wakes the comm thread, which drains the FIFO
 * and enables it again before it next blocks. A frame that arrived in between has the flag set,
 * so the interrupt is taken at once and the wait returns.
 *
 * WHICH LINE. hal_nxp names each controller's four interrupts as bus off and message buffers 0-31,
 * 32-63 and 64-95 (FlexCAN0: 109 and 110-112), and none as the enhanced Rx FIFO's. On FlexCAN0 it is
 * the 0-31 line, FlexCAN0_1 (IRQ 110), as RTD serves it: measured on the bench with all four
 * enabled, where every frame received interrupted on that line and none on the others
 * (docs/s32k358.md). FlexCAN1_1 (114) and FlexCAN2_1 (117) are the same line of the other two, not
 * measured yet: examples/s32k358_can asks the silicon (g_can_rx_irq1, g_can_rx_irq2). Nothing else
 * in a controller has an interrupt enabled (can_flexcan.c leaves IMASK and CTRL1's masks 0). */
#include "tx_api.h"
#include "board_mcu.h"

extern void comm_wake(void); /* comm_glue.c: post the comm thread's wake semaphore */

/* A C ISR isn't wrapped by the port's asm __tx_IntHandler; bracket it with the exec-change hooks
 * (trace_hooks.c) so it is traced, as boards/common/comm_glue_fdcan.c does. Single-level: the
 * Rx IRQ shares SysTick's priority (0x40), so the two never nest. */
extern void _tx_execution_isr_enter(void);
extern void _tx_execution_isr_exit(void);

/* Rx interrupts taken on every controller together, for a bench to read */
volatile uint32_t g_comm_can_irqs;
/* the controllers this node owns, bit n for FlexCANn: written by the comm thread alone */
static uint32_t g_comm_can_armed;

/* Map a bus index (0..2) to its controller and the line its Rx FIFO interrupts on; 0 for an index
 * the driver does not serve, or serves on the other core (BLOB_FLEXCAN_MINE, s32k358frdm.h). */
static FLEXCAN_Type *comm_inst(int idx, IRQn_Type *irq)
{
    switch (idx) {
#if BLOB_FLEXCAN_MINE & 1
    case 0: *irq = FlexCAN0_1_IRQn; return IP_CAN_0;
#endif
#if BLOB_FLEXCAN_MINE & 2
    case 1: *irq = FlexCAN1_1_IRQn; return IP_CAN_1;
#endif
#if BLOB_FLEXCAN_MINE & 4
    case 2: *irq = FlexCAN2_1_IRQn; return IP_CAN_2;
#endif
    default: return 0;
    }
}

static inline void comm_rx_isr(FLEXCAN_Type *c)
{
#ifdef TRACE_SWITCHES
    _tx_execution_isr_enter();
#endif
    g_comm_can_irqs++;
    c->ERFIER = 0u;                 /* the frame stays in the FIFO for the comm thread */
    comm_wake();                    /* reschedule deferred to PendSV on exit */
#ifdef TRACE_SWITCHES
    _tx_execution_isr_exit();
#endif
}

#if BLOB_FLEXCAN_MINE & 1
void FlexCAN0_1_IRQHandler(void) { comm_rx_isr(IP_CAN_0); }
#endif
#if BLOB_FLEXCAN_MINE & 2
void FlexCAN1_1_IRQHandler(void) { comm_rx_isr(IP_CAN_1); }
#endif
#if BLOB_FLEXCAN_MINE & 4
void FlexCAN2_1_IRQHandler(void) { comm_rx_isr(IP_CAN_2); }
#endif

/* Route the controller's line to this core, whose image drives it, and to no other (MSCM IRSPRC),
 * and enable it at SysTick's priority (no nesting). The FIFO's own enable is comm_can_rx_rearm's.
 * CM7_2 does not reach MSCM: CM7_0 routed its lines before it started it (xcore_release.c). */
void comm_can_rx_arm(int idx)
{
    IRQn_Type irq;
    if (!comm_inst(idx, &irq)) return;
#ifndef BOARD_SATELLITE
    IP_MSCM->IRSPRC[irq] = MSCM_IRSPRC_M7_0_MASK;
#endif
    NVIC_SetPriority(irq, 4u); /* 4<<4 = 0x40 == SysTick */
    NVIC_EnableIRQ(irq);
    g_comm_can_armed |= 1u << idx;
}

/* The comm thread, about to block: the data-available interrupt of every controller it owns on
 * again. */
void comm_can_rx_rearm(void)
{
    IRQn_Type irq;
    for (int idx = 0; idx < 3; idx++) {
        FLEXCAN_Type *c = comm_inst(idx, &irq);
        if (c && ((g_comm_can_armed >> idx) & 1u) != 0u) c->ERFIER = FLEXCAN_ERFIER_ERFDAIE_MASK;
    }
}
