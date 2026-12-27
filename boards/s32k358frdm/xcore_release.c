/* CM7_0, the owner, starts CM7_2 and takes the interrupt it raises (boards/common/xcore_api.h
 * xcore_clocks_ready). In every image that has CM7_2 beside it: board.mk BOARD_XCORE_OWNER. */
#include "crash.h"
#include "mu2.h"
#include "xcore.h"
#include "xrdc.h"

/* The interrupt goes to that core. MSCM routes the interrupts of the whole chip, so CM7_2 does not reach
 * it. Where the chip holds the cores apart, the route is locked too, until the next reset: 0 = the register
 * did not take it (g_core2_fault), or another image locked it, which a restart in full undoes. */
static int route(IRQn_Type irq, uint16_t core) {
	volatile uint16_t *reg = &IP_MSCM->IRSPRC[irq];
#if BOARD_PROTECT_CORES
	core |= MSCM_IRSPRC_LOCK_MASK;
#endif
	if (*reg == core) return 1;
	if ((*reg & MSCM_IRSPRC_LOCK_MASK) != 0u) board_unlock();
	else *reg = core;
	return *reg == core || board_core2_fault(CORE2_FAULT_ROUTE, (uint32_t)reg);
}

/* The interrupts CM7_2 takes: the Rx FIFO's line of each controller it drives (comm_glue_flexcan.c says
 * which line that is). */
static int route_to_core2(void) {
	static const uint8_t can_line[3] = {FlexCAN0_1_IRQn, FlexCAN1_1_IRQn, FlexCAN2_1_IRQn};
	for (uint32_t n = 0; n < 3u; n++) {
		if (((BOARD_SAT_CANS >> n) & 1) != 0 && !route((IRQn_Type)can_line[n], MSCM_IRSPRC_M7_2_MASK)) return 0;
	}
	return 1;
}

/* one of message unit 2's lines, this core's, at SysTick's priority as the CAN interrupts: the trace's hooks
 * see one level, never a nest */
static int take(IRQn_Type irq) {
	if (!route(irq, MSCM_IRSPRC_M7_0_MASK)) return 0;
	NVIC_SetPriority(irq, 4u);
	NVIC_ClearPendingIRQ(irq);
	NVIC_EnableIRQ(irq);
	return 1;
}

/* What CM7_2 raises (mu2.h). What an earlier start left is cleared: a restart asked for before this start
 * must not ask for another one. A CM7_2 that runs already (a debugger restarted CM7_0 alone) may be waiting
 * for that very restart, and gets it. */
static int take_core2_flags(void) {
	if (!board_core2_running()) {
		IP_MU_2__MUA->GSR = MU_GSR_GIP0_MASK;
		(void)IP_MU_2__MUA->RR[MU2_RESTART];
		(void)IP_MU_2__MUA->RR[MU2_GUARDED];
	}
	IP_MU_2__MUA->GIER = 0u; /* the doorbell's is doorbell.c's to set */
	IP_MU_2__MUA->RCR = MU_RCR_RIE1_MASK | (BOARD_PROTECT_CORES ? MU_RCR_RIE2_MASK : 0u);
	return take(MU_A_1_IRQn) && take(MU_A_2_IRQn);
}
_Static_assert(MU2_RESTART == 1u && MU2_GUARDED == 2u, "RF1 and RIE1 are the restart's, RF2 and RIE2 the proof's");

/* The chip's own protection in force (xrdc.c), and its interrupt this core's, before CM7_2 runs. Until CM7_2
 * has said that it is held, g_core2_fault says that it has not. A node that runs without it does not run
 * under what an image before this one may have left in force either: this image does not know that table. */
static int hold_core2(void) {
#if BOARD_PROTECT_CORES
	if (!route(XRDC_IRQn, MSCM_IRSPRC_M7_0_MASK) || !xrdc_start()) return 0;
	(void)board_core2_fault(CORE2_FAULT_UNPROVEN, 0u);
#else
	if ((IP_MC_ME->PRTN1_COFB0_STAT & MC_ME_PRTN1_COFB0_STAT_BLOCK30_MASK) != 0u && (IP_XRDC->CR & XRDC_CR_GVLD_MASK) != 0u) {
		board_unlock();
		return board_core2_fault(CORE2_FAULT_TABLE, (uint32_t)&IP_XRDC->CR);
	}
#endif
	return 1;
}

/* The generated owner boot calls it once, after board_clock_init() and board_timebase_init() and after
 * it has initialised its window. CM7_2 does not run until MC_ME starts it, so the release is written
 * first: its entry takes it (xcore_clk_take) and reads this boot's identity from it. */
void xcore_clocks_ready(void) {
	xcore_layout_request();
	xcore_clk_release(xcore_owner_nonce());
	if (!board_core2_open()) return; /* g_core2_fault says why */
	if (!route_to_core2() || !take_core2_flags()) return;
	if (!board_core2_running() && !hold_core2()) return;
	board_core2_start(BOARD_SAT_VTOR);
}

extern void _tx_execution_isr_enter(void); /* boards/common/trace_hooks.c */
extern void _tx_execution_isr_exit(void);
extern void board_doorbell_isr(void) __attribute__((weak)); /* doorbell.c, where the cores share a pool */

/* What CM7_2 asked. The restart first, and before anything else: CM7_2 has crashed or was asked to restart, and
 * waits for it. An entry that finds nothing is not one: what empties a register can reach the NVIC after the
 * handler has returned, which enters it once more. */
void MU_A_1_IRQHandler(void) {
	uint32_t asked = IP_MU_2__MUA->RSR;
	if ((asked & MU_RSR_RF1_MASK) != 0u) {
#if BOARD_PROTECT_CORES
		xrdc_name_crash();
#endif
		diag_sys_reset();
	}
#ifdef TRACE_SWITCHES
	_tx_execution_isr_enter();
#endif
#if BOARD_PROTECT_CORES
	if ((asked & IP_MU_2__MUA->RCR & MU_RSR_RF2_MASK) != 0u) {
		/* taken once: it clears the controller's log, which CM7_2 shall not have done when it likes */
		IP_MU_2__MUA->RCR = MU_RCR_RIE1_MASK;
		(void)IP_MU_2__MUA->RR[MU2_GUARDED];
		xrdc_proven();
	}
#endif
#ifdef TRACE_SWITCHES
	_tx_execution_isr_exit();
#endif
}

/* The doorbell. As above, an entry that finds no request is not one. */
void MU_A_2_IRQHandler(void) {
#ifdef TRACE_SWITCHES
	_tx_execution_isr_enter();
#endif
	if ((IP_MU_2__MUA->GSR & MU_GSR_GIP0_MASK) != 0u && board_doorbell_isr != 0) board_doorbell_isr();
#ifdef TRACE_SWITCHES
	_tx_execution_isr_exit();
#endif
}
