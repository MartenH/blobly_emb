/* doorbell.c (FRDM-A-S32K358) — the interrupt one core raises on the other when it has moved a
 * buffer of a pool they share (docs/xcore.md): MSCM's core-to-core interrupt 0.
 *
 * MSCM's interrupt router raises it on processor n when IRCPnIGR0.INT_EN is written, and IRCPnISR0
 * says which processors raised it, a bit each, write 1 to clear ([HAL] S32K358_MSCM.h:113-136,
 * :602-624). It arrives as NVIC interrupt 0 (INT0_IRQn) and needs no route in IRSPRC. MSCM numbers
 * CM7_0 as processor 0 and CM7_2 as processor 2 (board.c, THE SECOND CORE).
 *
 * board.mk names this file as BOARD_DOORBELL, and loom2v lists it in the images that share a pool
 * (LOOM_GLUE_SRCS). boards/h755zi/doorbell.c is the H755's. */
#include <stddef.h>
#include "board_mcu.h"
#include "xcore.h"

#ifdef BOARD_SATELLITE
#define CP_SELF 2u /* CM7_2 */
#define CP_PEER 0u /* CM7_0 */
#else
#define CP_SELF 0u
#define CP_PEER 2u
#endif
_Static_assert(offsetof(MSCM_Type, IRCP1ISR0) - offsetof(MSCM_Type, IRCP0ISR0) == 8u * sizeof(uint32_t), "IRCPn stride");

volatile uint32_t g_doorbell_rung;  /* the rings this core sent */
volatile uint32_t g_doorbell_taken; /* the ones it took (a ring while one is pending is one interrupt) */

/* The buffer first, then the ring: bulk_publish's barrier is before its last store, and the write
 * to MSCM is not ordered against that store by itself. */
void xcore_doorbell_ring(void) {
	__asm__ volatile("dsb" ::: "memory");
	g_doorbell_rung++;
	*((volatile uint32_t *)&IP_MSCM->IRCP0IGR0 + CP_PEER * 8u) = MSCM_IRCP0IGR0_INT_EN_MASK;
}

#ifndef BOARD_SATELLITE
static volatile uint32_t *doorbell_isr(void) {
	return (volatile uint32_t *)&IP_MSCM->IRCP0ISR0 + CP_SELF * 8u;
}

/* Nothing to open: reset.S has MSCM's clock on. */
void xcore_doorbell_open(void) {}

/* At SysTick's priority, as the CAN interrupt: the trace's hooks see one level, never a nest. */
void xcore_doorbell_arm(void) {
	*doorbell_isr() = *doorbell_isr();
	NVIC_SetPriority(INT0_IRQn, 4u);
	NVIC_ClearPendingIRQ(INT0_IRQn);
	NVIC_EnableIRQ(INT0_IRQn);
}

extern void _tx_execution_isr_enter(void); /* boards/common/trace_hooks.c */
extern void _tx_execution_isr_exit(void);

/* An entry that finds no source raised is not a ring: the write that clears the request can reach
 * the NVIC after the handler has returned, which enters it once more. */
void INT0_IRQHandler(void) {
#ifdef TX_ENABLE_EXECUTION_CHANGE_NOTIFY
	_tx_execution_isr_enter();
#endif
	uint32_t src = *doorbell_isr();
	if (src != 0u) {
		*doorbell_isr() = src; /* before the look: a ring from here on interrupts again */
		g_doorbell_taken++;
		xcore_doorbell_rung();
	}
#ifdef TX_ENABLE_EXECUTION_CHANGE_NOTIFY
	_tx_execution_isr_exit();
#endif
}
#endif
