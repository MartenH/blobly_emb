#ifndef BLOBLY_S32K358_BRINGUP_H
#define BLOBLY_S32K358_BRINGUP_H

/* The read main.v makes that V cannot write as volatile: a C volatile global is not a V global,
 * and a V pointer read may be cached across the loop. Static inline, so app.c holds it; the
 * board's s32k358frdm.h, forced into every translation unit (board.mk BOARD_INCS), declares
 * g_clock_fault. */
#include <stdint.h>

/* 1 when board_clock_init() reached PLL PHI0, 0 when a step of it faulted (boards/s32k358frdm/board.c:
 * g_clock_fault names the step, and the header says where the core then runs). */
static inline int32_t bringup_clock_ok(void) {
	return g_clock_fault == 0u;
}

#endif
