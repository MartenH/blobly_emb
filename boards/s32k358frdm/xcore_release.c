/* CM7_0, the owner, starts CM7_2 and takes the interrupt it raises (boards/common/xcore_api.h
 * xcore_clocks_ready). In every image that has CM7_2 beside it: board.mk BOARD_XCORE_OWNER. */
#include "crash.h"
#include "mu2.h"
#include "xcore.h"

/* The interrupts CM7_2 takes: the Rx FIFO's line of each controller it drives (comm_glue_flexcan.c says
 * which line that is). MSCM routes the interrupts of the whole chip, so CM7_2 does not reach it. */
static void route_to_core2(void) {
	static const uint8_t can_line[3] = {FlexCAN0_1_IRQn, FlexCAN1_1_IRQn, FlexCAN2_1_IRQn};
	for (uint32_t n = 0; n < 3u; n++) {
		if (((BOARD_SAT_CANS >> n) & 1) != 0) IP_MSCM->IRSPRC[can_line[n]] = MSCM_IRSPRC_M7_2_MASK;
	}
}

/* CM7_2's flags, at SysTick's priority as the CAN interrupts: the trace's hooks see one level, never a
 * nest. What an earlier start left is cleared: a restart asked for before this start must not ask for
 * another one. A CM7_2 that runs already (a debugger restarted CM7_0 alone) may be waiting for that very
 * restart, and gets it. */
static void take_core2_flags(void) {
	if (!board_core2_running()) IP_MU_2__MUA->GSR = MU_GSR_GIP0_MASK | MU_GSR_GIP1_MASK;
	IP_MU_2__MUA->GIER = MU_GIER_GIE1_MASK;
	IP_MSCM->IRSPRC[MU_A_2_IRQn] = MSCM_IRSPRC_M7_0_MASK;
	NVIC_SetPriority(MU_A_2_IRQn, 4u);
	NVIC_ClearPendingIRQ(MU_A_2_IRQn);
	NVIC_EnableIRQ(MU_A_2_IRQn);
}
_Static_assert(MU2_RESTART == 1u, "GIP1 and GIE1 are the restart's");

/* The generated owner boot calls it once, after board_clock_init() and board_timebase_init() and after
 * it has initialised its window. CM7_2 does not run until MC_ME starts it, so the release is written
 * first: its entry takes it (xcore_clk_take) and reads this boot's identity from it. */
void xcore_clocks_ready(void) {
	xcore_layout_request();
	xcore_clk_release(xcore_owner_nonce());
	if (!board_core2_open()) return; /* g_core2_fault says why */
	route_to_core2();
	take_core2_flags();
	board_core2_start(BOARD_SAT_VTOR);
}

extern void _tx_execution_isr_enter(void); /* boards/common/trace_hooks.c */
extern void _tx_execution_isr_exit(void);
extern void board_doorbell_isr(void) __attribute__((weak)); /* doorbell.c, where the cores share a pool */

/* The restart first, and before anything else: CM7_2 has crashed or was asked to restart, and waits for it.
 * An entry that finds neither flag is not one: the write that clears a flag can reach the NVIC after the
 * handler has returned, which enters it once more. */
void MU_A_2_IRQHandler(void) {
	uint32_t raised = IP_MU_2__MUA->GSR;
	if ((raised & MU_GSR_GIP1_MASK) != 0u) diag_sys_reset();
#ifdef TRACE_SWITCHES
	_tx_execution_isr_enter();
#endif
	if ((raised & IP_MU_2__MUA->GIER & MU_GSR_GIP0_MASK) != 0u && board_doorbell_isr != 0) board_doorbell_isr();
#ifdef TRACE_SWITCHES
	_tx_execution_isr_exit();
#endif
}
