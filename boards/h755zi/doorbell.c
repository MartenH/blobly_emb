/* doorbell.c (NUCLEO-H755ZI) — the interrupt one core raises on the other when it has moved a
 * buffer of a pool they share (docs/xcore.md): HSEM semaphore XCORE_DOORBELL_SEM. Releasing it
 * interrupts whichever core enabled the semaphore's release interrupt: the CM7, on IRQ125 (HSEM1).
 *
 * board.mk names this file as BOARD_DOORBELL, and loom2v lists it in the images that share a pool
 * (LOOM_GLUE_SRCS). boards/s32k358frdm/doorbell.c is the S32K358's. */
#include <stm32h7xx.h>
#include "xcore.h"

volatile uint32_t g_doorbell_rung;  /* the rings this core sent */
volatile uint32_t g_doorbell_taken; /* the ones it took (a ring while one is pending is one interrupt) */

/* The buffer first, then the ring: bulk_publish's barrier is before its last store, and the write
 * to HSEM is not ordered against that store by itself. Without the DSB the other core could be
 * interrupted and find the pool as it was.
 *
 * A one-step take, then the release with the core id the take read back. Only this core takes the
 * semaphore, and it gives it back at once, so the take succeeds unless two threads of this core
 * ring together: then one release interrupts for both. */
void xcore_doorbell_ring(void) {
	__asm__ volatile("dsb" ::: "memory");
	g_doorbell_rung++;
	uint32_t rl = HSEM->RLR[XCORE_DOORBELL_SEM];
	HSEM->R[XCORE_DOORBELL_SEM] = rl & HSEM_R_COREID_Msk;
}

#ifdef CORE_CM7
/* HSEM's clock, for the whole chip: the satellite rings as soon as it runs. */
void xcore_doorbell_open(void) {
	RCC->AHB4ENR |= RCC_AHB4ENR_HSEMEN;
	(void)RCC->AHB4ENR;
	__asm__ volatile("dsb");
}

/* At SysTick's priority, as the CAN interrupt: the trace's hooks see one level, never a nest. */
void xcore_doorbell_arm(void) {
	HSEM->C1ICR = 1u << XCORE_DOORBELL_SEM;
	HSEM->C1IER = 1u << XCORE_DOORBELL_SEM;
	NVIC_SetPriority(HSEM1_IRQn, 4u);
	NVIC_ClearPendingIRQ(HSEM1_IRQn);
	NVIC_EnableIRQ(HSEM1_IRQn);
}

extern void _tx_execution_isr_enter(void); /* boards/common/trace_hooks.c */
extern void _tx_execution_isr_exit(void);

void HSEM1_IRQHandler(void) {
#ifdef TX_ENABLE_EXECUTION_CHANGE_NOTIFY
	_tx_execution_isr_enter();
#endif
	HSEM->C1ICR = 1u << XCORE_DOORBELL_SEM; /* before the look: a ring from here on interrupts again */
	g_doorbell_taken++;
	xcore_doorbell_rung();
#ifdef TX_ENABLE_EXECUTION_CHANGE_NOTIFY
	_tx_execution_isr_exit();
#endif
}
#endif
