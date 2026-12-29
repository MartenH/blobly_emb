/* target_ext.c — two shell commands that hang core 0, for test/bus_test.py to see the watchdog end it
 * (docs/watchdog.md). Neither returns, so neither answers. */
#include "tx_api.h"

static volatile int g_hanging = 1;

/* `hang`: the comm thread, which runs the shell's commands, loops. Nothing below it runs again; the tick does. */
int shell_hang(unsigned char *out, int cap) {
	(void)out;
	(void)cap;
	while (g_hanging) {
	}
	return 0;
}

/* `hang_off`: the same with the interrupts off, so the tick does not run either and only the hardware sees it. */
int shell_hang_off(unsigned char *out, int cap) {
	tx_interrupt_control(TX_INT_DISABLE);
	return shell_hang(out, cap);
}
