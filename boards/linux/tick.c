/* tick.c — what the kernel tick does on the PC's board besides the kernel's own work: the watchdog's judge
 * (boards/common/watch.c), in an image that has one, as tx_initialize_low_level.S calls it on a Cortex-M. The
 * port calls this only for ticks that came in time, so a PC that gives a core no time for a while has not
 * made its threads late. */
#include <stdio.h>
#include <ucontext.h>
#include "crash.h"
#include "tx_linux.h"
#include "watch.h"

void tx_linux_tick_notify(int interrupted, const void *context) {
	uint32_t late = watch_tick != 0 ? watch_tick() : 0u;
	if (late == 0) return;
	struct crash_regs f = {.psr = (uint32_t)interrupted};
	if (context != NULL) {
		const greg_t *reg = ((const ucontext_t *)context)->uc_mcontext.gregs;
		f.sp = (uint32_t)reg[REG_ESP];
		f.pc = (uint32_t)reg[REG_EIP];
	}
	if (late == WATCH_SECOND_CORE) {
		dprintf(2, "board: core 1 is silent\n");
	} else {
		dprintf(2, "board: threads late, a bit each: 0x%x; instruction 0x%x\n", (unsigned)late, (unsigned)f.pc);
	}
	crash_record(&f);
}
