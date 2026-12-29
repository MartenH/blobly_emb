/* tools/watch/watch_host.c — what boards/common/watch.c asks of the board and of crash.c, for watch_test.v:
 * a hardware watchdog that counts how often it was started and fed, and the threads a record can name. */
#include <stdint.h>
#include "crash.h"
#include "watch.h"

static uint32_t started_ms, fed, reported;
static int reset_by_it, warned;
static const void *named[4];

void host_reset(int by_watchdog) {
	started_ms = fed = reported = 0;
	reset_by_it = by_watchdog;
	warned = 0;
	for (int i = 0; i < 4; i++) named[i] = 0;
}

void host_name(uint32_t id, const void *tcb) { named[id - 1u] = tcb; }
void host_warn(void) { warned = 1; }
uint32_t host_started_ms(void) { return started_ms; }
uint32_t host_fed(void) { return fed; }
uint32_t host_reported(void) { return reported; }

void board_watchdog_start(uint32_t ms) { started_ms = ms; }
void board_watchdog_feed(void) { fed++; }
int board_watchdog_reset(void) { return reset_by_it; }
int board_watchdog_fired(void) { return warned; }

void crash_watchdog(void) { reported++; }
void crash_second_starts(void) {}

uint32_t crash_thread_id(const void *tcb) {
	for (uint32_t i = 0; i < 4u; i++) {
		if (named[i] == tcb) return i + 1u;
	}
	return 0;
}
