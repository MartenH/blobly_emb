#ifndef BLOBLY_S32K358_CAN_CHECK_H
#define BLOBLY_S32K358_CAN_CHECK_H

/* The reads main.v makes that V cannot write as volatile: a C volatile global is not a V global,
 * and a V pointer read may be cached across the loop. Static inline, so app.c holds them; the
 * board's s32k358frdm.h, forced into every translation unit (board.mk BOARD_INCS), declares
 * g_clock_fault and g_can_fault. */
#include <stdint.h>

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

#endif
