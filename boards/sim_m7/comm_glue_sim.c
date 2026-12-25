/* comm_glue_sim.c — the simulated board's CAN glue (board.mk BOARD_CAN_GLUE): the interrupt that
 * wakes the comm thread, as comm_glue_fdcan.c is on the STM32 boards. A UART interrupts for each
 * byte; the thread is woken for each whole frame. */
#include "tx_api.h"
#include "mps2_an500.h"

extern void comm_wake(void);           /* boards/common/comm_glue.c */
extern int blob_can_sim_isr(int bus);  /* driver/can/can_sim.c: frames completed */
extern void blob_can_sim_arm(int bus);

extern void _tx_execution_isr_enter(void);
extern void _tx_execution_isr_exit(void);

static void rx_isr(int bus) {
#ifdef TX_ENABLE_EXECUTION_CHANGE_NOTIFY
	_tx_execution_isr_enter();
#endif
	if (blob_can_sim_isr(bus) > 0) comm_wake();
#ifdef TX_ENABLE_EXECUTION_CHANGE_NOTIFY
	_tx_execution_isr_exit();
#endif
}

void UARTRX0_IRQHandler(void) { rx_isr(0); }
void UARTRX1_IRQHandler(void) { rx_isr(1); }
void UARTRX2_IRQHandler(void) { rx_isr(2); }

/* SysTick's priority, 0x40: the two never nest */
void comm_can_rx_arm(int idx) {
	if (idx < 0 || idx >= SIM_UARTS) return;
	uint32_t irq = 2u * (uint32_t)idx; /* UARTRX<idx>_IRQn */
	*(volatile uint8_t *)(0xE000E400u + irq) = 0x40u; /* NVIC IPR */
	blob_can_sim_arm(idx);
	/* a byte that came during the reset holds the line up already, and QEMU's NVIC, which kept that
	 * level through the reset, sees no change to act on: run the handler once for what is waiting */
	*(volatile uint32_t *)0xE000E200u = 1u << irq; /* NVIC ISPR0 */
	*(volatile uint32_t *)0xE000E100u = 1u << irq; /* NVIC ISER0 */
}

/* the interrupt stays enabled */
void comm_can_rx_rearm(void) {
}
