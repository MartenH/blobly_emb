/* boards/s32k358frdm/comm_glue_flexcan.c — the S32K358's CAN glue (board.mk BOARD_CAN_GLUE):
 * FlexCAN0's enhanced Rx FIFO interrupt, which wakes the comm thread.
 *
 * loom2v lists it in gen/loom_build.mk (LOOM_GLUE_SRCS) beside boards/common/comm_glue.c, which
 * owns the wake semaphore and calls comm_can_rx_arm once per bus the node owns and
 * comm_can_rx_rearm before every wait. One bus: FlexCAN0, the controller on J15.
 *
 * THE INTERRUPT IS MASKED BY ITS OWN HANDLER. The driver stays polled (driver/can/can_flexcan.c:
 * the comm thread drains the FIFO through blob_can_recv), and the FIFO's data-available flag
 * cannot be acknowledged without taking the frame: writing ERFSR.ERFDA is the pop. So the
 * handler clears the interrupt's enable instead and wakes the comm thread, which drains the FIFO
 * and enables it again before it next blocks. A frame that arrived in between has the flag set,
 * so the interrupt is taken at once and the wait returns.
 *
 * WHICH LINE. hal_nxp names FlexCAN0's four interrupts as bus off (109) and message buffers 0-31,
 * 32-63 and 64-95 (110-112), and none as the enhanced Rx FIFO's. It is FlexCAN0_1 (IRQ 110), the
 * 0-31 line, as RTD serves it: measured on the bench with all four enabled, where every frame
 * received interrupted on that line and none on the others (docs/s32k358.md). Nothing else in
 * FlexCAN0 has an interrupt enabled (can_flexcan.c leaves IMASK and CTRL1's masks 0). */
#include "tx_api.h"
#include "board_mcu.h"

extern void comm_wake(void); /* comm_glue.c: post the comm thread's wake semaphore */

/* A C ISR isn't wrapped by the port's asm __tx_IntHandler; bracket it with the exec-change hooks
 * (trace_hooks.c) so it is traced, as boards/common/comm_glue_fdcan.c does. Single-level: the
 * Rx IRQ shares SysTick's priority (0x40), so the two never nest. */
extern void _tx_execution_isr_enter(void);
extern void _tx_execution_isr_exit(void);

/* Rx interrupts taken, for a bench to read */
volatile uint32_t g_comm_can_irqs;
static volatile unsigned char g_comm_can_armed;

void FlexCAN0_1_IRQHandler(void)
{
#ifdef TX_ENABLE_EXECUTION_CHANGE_NOTIFY
    _tx_execution_isr_enter();
#endif
    g_comm_can_irqs++;
    IP_CAN_0->ERFIER = 0u;      /* the frame stays in the FIFO for the comm thread */
    comm_wake();                    /* reschedule deferred to PendSV on exit */
#ifdef TX_ENABLE_EXECUTION_CHANGE_NOTIFY
    _tx_execution_isr_exit();
#endif
}

/* Route the line to CM7_0 (MSCM IRSPRC) and enable it at SysTick's priority (no nesting). The
 * FIFO's own enable is comm_can_rx_rearm's. Bus 0 only: the board wires no other. */
void comm_can_rx_arm(int idx)
{
    if (idx != 0) return;
    IP_MSCM->IRSPRC[FlexCAN0_1_IRQn] = MSCM_IRSPRC_M7_0_MASK;
    NVIC_SetPriority(FlexCAN0_1_IRQn, 4u); /* 4<<4 = 0x40 == SysTick */
    NVIC_EnableIRQ(FlexCAN0_1_IRQn);
    g_comm_can_armed = 1u;
}

/* The comm thread, about to block: the FIFO's data-available interrupt on again. */
void comm_can_rx_rearm(void)
{
    if (g_comm_can_armed) IP_CAN_0->ERFIER = FLEXCAN_ERFIER_ERFDAIE_MASK;
}
