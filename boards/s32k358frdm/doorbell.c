/* doorbell.c (FRDM-A-S32K358) — the interrupt CM7_2 raises on CM7_0 when it has moved a buffer of a pool
 * they share (docs/xcore.md): message unit 2's flag MU2_DOORBELL (mu2.h). The interrupt it arrives on
 * brings CM7_2's other flag too, so its handler is xcore_release.c's, which is in every owner image and
 * calls board_doorbell_isr() below.
 *
 * board.mk names this file as BOARD_DOORBELL, and loom2v lists it in the images that share a pool
 * (LOOM_GLUE_SRCS). boards/h755zi/doorbell.c is the H755's. */
#include "mu2.h"
#include "xcore.h"

#ifdef BOARD_SATELLITE
volatile uint32_t g_doorbell_rung; /* the rings this core sent */

/* The buffer first, then the ring: bulk_publish's barrier is before its last store, and the write to
 * the message unit is not ordered against that store by itself (mu2_raise's DSB). */
void xcore_doorbell_ring(void) {
	g_doorbell_rung++;
	mu2_raise(MU2_DOORBELL);
}
#else
volatile uint32_t g_doorbell_taken; /* the rings taken (a ring while one is pending is one interrupt) */

/* Nothing to open yet: MU_2's clocks are opened with the rest of what CM7_2 uses, right before it is
 * started (board_core2_open), and nothing rings earlier. */
void xcore_doorbell_open(void) {}

/* The line itself is on already (xcore_release.c), and its handler clears a bit of GIER for good, which an
 * update here that it comes in between would set again. Where MU_2's clock did not open (g_core2_fault),
 * CM7_2 was not started, nothing will ring, and a register of the unit would fault. */
void xcore_doorbell_arm(void) {
	if ((IP_MC_ME->PRTN0_COFB1_STAT & MC_ME_PRTN0_COFB1_STAT_BLOCK46_MASK) == 0u) return;
	IP_MU_2__MUA->GSR = MU_GSR_GIP0_MASK;
	uint32_t masked = __get_PRIMASK();
	__disable_irq();
	IP_MU_2__MUA->GIER |= MU_GIER_GIE0_MASK;
	__set_PRIMASK(masked);
}

/* Reads of SR that the clear below is given to reach the other side: the two sides synchronise in a few
 * of the unit's clocks, and a loop that ends is all this needs. */
#define MU2_CLEAR_READS 1000u

/* The flag is cleared before the look, so a ring from here on interrupts again. But while the clear is
 * on its way to CM7_2's side the flag still stands there, and a ring in that time raises nothing: so the
 * look waits until the clear has arrived (SR.EP reads 0), and finds the buffer such a ring was for. */
void board_doorbell_isr(void) {
	IP_MU_2__MUA->GSR = MU_GSR_GIP0_MASK;
	for (uint32_t i = 0; i < MU2_CLEAR_READS && (IP_MU_2__MUA->SR & MU_SR_EP_MASK) != 0u; i++) {
	}
	__asm__ volatile("dsb" ::: "memory");
	g_doorbell_taken++;
	xcore_doorbell_rung();
}
_Static_assert(MU2_DOORBELL == 0u, "GIP0 and GIE0 are the doorbell's");
#endif
