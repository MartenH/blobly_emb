/* comm_glue_linux.c — the PC board's CAN glue (board.mk BOARD_CAN_GLUE): a bus's socket raises an
 * interrupt when a frame has come, and its ISR wakes the comm thread, as comm_glue_fdcan.c's does on
 * the STM32 boards. */
#include "tx_api.h"
#include "tx_linux.h"

#define IRQ_CAN 1 /* bus n on interrupt 1 + n; 0 is the other core's doorbell */

extern void comm_wake(void);           /* boards/common/comm_glue.c */
extern int blob_can_linux_fd(int bus); /* driver/can/can_linux.c */

static void rx_isr(int irq) {
	(void)irq;
	comm_wake();
}

void comm_can_rx_arm(int idx) {
	int fd = blob_can_linux_fd(idx);
	if (fd < 0) return;
	tx_linux_irq_attach(IRQ_CAN + idx, rx_isr);
	(void)tx_linux_irq_fd(IRQ_CAN + idx, fd);
}

/* the interrupt stays enabled */
void comm_can_rx_rearm(void) {}
