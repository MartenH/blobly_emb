/* watchdog_sat.c — what stands in the hardware watchdog's place on the second core of a board (watch.h): the word
 * that shows the main core it is alive (xcore_map.h). It moves at every tick that finds this core's threads
 * well, so it stops with a thread that hangs, whose record this core writes itself, and with the core. The
 * main core then resets the chip (watch.c), and what watches the main core is the hardware watchdog. */
#include "watch.h"
#include "xcore.h"

void board_watchdog_start(uint32_t ms) {
	(void)ms;
}

void board_watchdog_feed(void) {
	xcore_alive();
}

int board_watchdog_reset(void) {
	return 0;
}

WATCH_NO_FPU int board_watchdog_fired(void) {
	return 0;
}
