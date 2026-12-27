/* tools/crash/crash_host.c — what boards/common/crash.c asks of the board, for crash_test.v: memory for the two
 * records, a watchdog that finds the second core silent when told, and a reset that comes back to the test. */
#include <setjmp.h>
#include "bootmap.h"
#include "crash.h"

uint32_t host_records[CRASH_CORES * CRASH_WORDS];
static int silent;
static jmp_buf reset;

int watch_core_silent(void) { return silent; }

void diag_sys_reset(void) { longjmp(reset, 1); }

/* this core ends its run: at the instruction `pc`, or as it finds the second core silent */
void host_ends(uint32_t pc, int second_silent) {
	struct crash_regs f = {.pc = pc};
	silent = second_silent;
	if (setjmp(reset) == 0) crash_record(&f);
}
