/* doorbell.c (the PC's board) — the interrupt core 1 raises on core 0 when it has moved a buffer of a pool
 * they share, or a frame of the bus it drives (docs/xcore.md "The doorbell"): line IRQ_DOORBELL of core 0
 * (tx_linux.h). board.mk names this file as BOARD_DOORBELL. */
#include "tx_linux.h"
#include "xcore.h"

#ifdef BOARD_SATELLITE
volatile uint32_t g_doorbell_rung; /* the rings this core sent */

/* the buffer is there first: raising the line is a full barrier */
void xcore_doorbell_ring(void) {
	g_doorbell_rung++;
	tx_linux_irq_raise(0, IRQ_DOORBELL);
}
#else
volatile uint32_t g_doorbell_taken; /* the rings taken (a ring while one is pending is one interrupt) */

static void doorbell_isr(int irq) {
	(void)irq;
	g_doorbell_taken++;
	xcore_doorbell_rung();
}

/* nothing to open: a ring before the arm is dropped, and what waits looks once before it waits */
void xcore_doorbell_open(void) {}

void xcore_doorbell_arm(void) {
	tx_linux_irq_attach(IRQ_DOORBELL, doorbell_isr);
}
#endif
