/* watchdog.c — the watchdog on the PC's board (boards/common/watch.h). Its hardware part is chip.c, a process that no
 * core can stop. The tick's judge is called by the port (tx_linux_tick_notify) and only for ticks that came
 * in time, so a PC that gives a core no time for a while has not made its threads late. */
#include <stdio.h>
#include <ucontext.h>
#include "bootmap.h"
#include "crash.h"
#include "tx_linux.h"
#include "watch.h"

#define WATCHDOG ((struct chip_watchdog *)(uintptr_t)(CRASH_ADDR + CHIP_WATCHDOG_OFF))

void board_watchdog_start(uint32_t ms) {
	WATCHDOG->fed++;
	WATCHDOG->ms = ms;
}

void board_watchdog_feed(void) {
	WATCHDOG->fed++;
}

int board_watchdog_reset(void) {
	uint32_t was = WATCHDOG->reset;
	WATCHDOG->reset = 0;
	return was != 0u;
}

int board_watchdog_fired(void) {
	return 0;
}

void tx_linux_tick_notify(int interrupted, const void *context) {
	uint32_t late = watch_tick();
	if (late == 0) return;
	struct crash_regs f = {.psr = (uint32_t)interrupted};
	if (context != NULL) {
		const greg_t *reg = ((const ucontext_t *)context)->uc_mcontext.gregs;
		f.sp = (uint32_t)reg[REG_ESP];
		f.pc = (uint32_t)reg[REG_EIP];
	}
	dprintf(2, "board: threads late, a bit each: 0x%x; instruction 0x%x\n", (unsigned)late, (unsigned)f.pc);
	crash_record(&f);
}
