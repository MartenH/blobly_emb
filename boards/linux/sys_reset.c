/* boards/linux/sys_reset.c — the restart of the whole chip on the PC (boards/common/sys_reset.c is the
 * STM32H7s'): chip.c stops the other cores and starts them all again. */
#include <unistd.h>
#include "crash.h"

void diag_sys_reset(void) {
	_exit(CHIP_RESET);
	for (;;) {
	}
}
