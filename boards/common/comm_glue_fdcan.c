/* boards/common/comm_glue_fdcan.c — the STM32 boards' CAN glue (board.mk BOARD_CAN_GLUE): the
 * FDCAN Rx-FIFO0 interrupts that wake the comm thread.
 *
 * loom2v lists it in gen/loom_build.mk (LOOM_GLUE_SRCS) beside comm_glue.c, which owns the wake
 * semaphore and calls comm_can_rx_arm once per bus the node owns. A single-bus leaf arms FDCAN1
 * only; a multi-bus gateway (system_full sysnode) arms FDCAN1/2 — and FDCAN3 on a 3-FDCAN part,
 * once loom2v can route a third bus (it refuses can2 today: it does not know the part).
 * FDCAN3 exists only on 3-FDCAN parts (H72x/H73x, e.g. the H735-DK); it is #ifdef-guarded so
 * this one file still links on H74x/H75x (2 FDCAN). The part's vector table (vectors_h72x.S /
 * vectors_h75x.S) references each handler unconditionally — never weak-aliased, see the note
 * there — and only the H72x table has the IRQ159 slot FDCAN3's needs (#360). */
#include "tx_api.h"
#include <stm32h7xx.h> /* CMSIS family dispatcher (build sets -DSTM32H72x/H75x); no HAL */

extern void comm_wake(void); /* comm_glue.c: post the comm thread's wake semaphore */

/* A C ISR isn't wrapped by the port's asm __tx_IntHandler; bracket it with the exec-change
 * hooks (trace_hooks.c) so it is traced — the same calls the asm SysTick handler makes —
 * on an image whose ThreadX records the trace. Single-level: the Rx IRQ shares SysTick's
 * priority (0x40) so the two never nest. Guarded: a trace-less image builds without them. */
extern void _tx_execution_isr_enter(void);
extern void _tx_execution_isr_exit(void);

/* Rx-FIFO0 new-message ISR body: clear THIS instance's flag, wake the comm thread. No decode. */
static inline void comm_rx_isr(FDCAN_GlobalTypeDef *c)
{
#ifdef TX_ENABLE_EXECUTION_CHANGE_NOTIFY
    _tx_execution_isr_enter();      /* trace: ISR vector id from IPSR (FDCAN1 = 35) */
#endif
    c->IR = FDCAN_IR_RF0N;          /* acknowledge the new-message interrupt (write-1-clear) */
    comm_wake();                    /* reschedule deferred to PendSV on exit */
#ifdef TX_ENABLE_EXECUTION_CHANGE_NOTIFY
    _tx_execution_isr_exit();
#endif
}

void FDCAN1_IT0_IRQHandler(void) { comm_rx_isr(FDCAN1); }
void FDCAN2_IT0_IRQHandler(void) { comm_rx_isr(FDCAN2); }
#ifdef FDCAN3
void FDCAN3_IT0_IRQHandler(void) { comm_rx_isr(FDCAN3); }
#endif

/* Map a bus index (0..2) to its instance + IRQ number. Returns 0 if the part lacks it. */
static FDCAN_GlobalTypeDef *comm_inst(int idx, IRQn_Type *irq)
{
    switch (idx) {
    case 0: *irq = FDCAN1_IT0_IRQn; return FDCAN1;
    case 1: *irq = FDCAN2_IT0_IRQn; return FDCAN2;
#ifdef FDCAN3
    case 2: *irq = FDCAN3_IT0_IRQn; return FDCAN3;
#endif
    default: return 0;
    }
}

/* Enable the Rx-FIFO0 new-message interrupt for FDCAN instance `idx` (0..2) on line 0, at
 * SysTick's priority (no nesting). */
void comm_can_rx_arm(int idx)
{
    IRQn_Type irq;
    FDCAN_GlobalTypeDef *c = comm_inst(idx, &irq);
    if (!c) return;                         /* instance absent on this part — nothing to arm */
    c->IE  |= FDCAN_IE_RF0NE;               /* Rx FIFO0 new message -> interrupt */
    c->ILE |= FDCAN_ILE_EINT0;              /* route the group to interrupt line 0 */
    NVIC_SetPriority(irq, 4u);              /* 4<<4 = 0x40 == SysTick: no nesting */
    NVIC_EnableIRQ(irq);
}

/* The handler above clears its flag and leaves the interrupt enabled: nothing to arm again. */
void comm_can_rx_rearm(void) { }
