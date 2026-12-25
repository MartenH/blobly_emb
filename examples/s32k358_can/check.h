#ifndef BLOBLY_S32K358_CAN_CHECK_H
#define BLOBLY_S32K358_CAN_CHECK_H

/* The reads main.v makes that V cannot write as volatile: a C volatile global is not a V global,
 * and a V pointer read may be cached across the loop; and the one question it asks of registers the
 * driver does not touch, which interrupt line a controller's Rx FIFO raises. Static inline, so app.c
 * holds them; the board's s32k358frdm.h, forced into every translation unit (board.mk BOARD_INCS),
 * declares g_clock_fault and g_can_fault. */
#include <stdint.h>
#include "board_mcu.h"

/* 1 when board_clock_init() reached PLL PHI0, 0 when a step of it faulted (boards/s32k358frdm/board.c:
 * g_clock_fault names the step, and the header says where the core then runs). */
static inline int32_t check_clock_ok(void) {
	return g_clock_fault == 0u;
}

/* Which step of board_can_clock_pins_init() did not complete (board.c's CAN_FAULT_*), 0 when every
 * step did. */
static inline uint32_t check_can_fault(void) {
	return g_can_fault;
}

/* Which of FlexCAN1's or FlexCAN2's (n 1 or 2) four interrupt lines the enhanced Rx FIFO's
 * data-available interrupt pends, a frame being in the FIFO or about to be: their IRQ numbers a byte
 * each, the lowest line in the lowest byte, 0 when none within 10 ms. The lines are routed to this
 * core (MSCM IRSPRC) but never enabled, so no handler runs; everything is left as it was, but the
 * routes. comm_glue_flexcan.c serves the line this names (it assumes 114 and 117, by FlexCAN0's
 * measured 110). */
static inline uint32_t check_rx_lines(int32_t n) {
	static const uint8_t lines[2][4] = {
		{FlexCAN1_0_IRQn, FlexCAN1_1_IRQn, FlexCAN1_2_IRQn, FlexCAN1_3_IRQn},
		{FlexCAN2_0_IRQn, FlexCAN2_1_IRQn, FlexCAN2_2_IRQn, FlexCAN2_3_IRQn},
	};
	const uint8_t *const l = lines[n == 2];
	FLEXCAN_Type *const c = n == 2 ? IP_CAN_2 : IP_CAN_1;
	uint32_t found = 0u;
	for (uint32_t i = 0u; i < 4u; i++) {
		IP_MSCM->IRSPRC[l[i]] = MSCM_IRSPRC_M7_0_MASK;
		NVIC_ClearPendingIRQ((IRQn_Type)l[i]);
	}
	c->ERFIER = FLEXCAN_ERFIER_ERFDAIE_MASK;
	const uint64_t end = board_now_us() + 10000u;
	while (found == 0u && board_now_us() < end) {
		for (uint32_t i = 4u; i-- > 0u;) {
			if (NVIC_GetPendingIRQ((IRQn_Type)l[i]) != 0u) found = (found << 8) | l[i];
		}
	}
	c->ERFIER = 0u;
	__DSB();
	for (uint32_t i = 0u; i < 4u; i++) NVIC_ClearPendingIRQ((IRQn_Type)l[i]);
	return found;
}

#endif
