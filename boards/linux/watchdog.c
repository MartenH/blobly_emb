/* watchdog.c — the watchdog on the PC's board (boards/common/watch.h). Its hardware part is chip.c, a process that no
 * core can stop. tick.c calls the judge. */
#include "bootmap.h"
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
