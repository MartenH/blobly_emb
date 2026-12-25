/* sys_reset.c — the restart of the whole chip (crash.h): AIRCR's key and SYSRESETREQ, which on the
 * dual-core STM32H755 either core may ask and both follow. A crash ends in it, and so does a
 * tester's 0x11, once its answer has left the controller. Never returns. The S32K358 does not act
 * on SYSRESETREQ and has its own (boards/s32k358frdm/sys_reset.c). */
#include <stdint.h>
#include "crash.h"

void diag_sys_reset(void) {
	__asm__ volatile("cpsid i" ::: "memory");
	__asm__ volatile("dsb" ::: "memory");
	*(volatile uint32_t *)0xE000ED0Cu = (0x5FAu << 16) | (1u << 2);
	__asm__ volatile("dsb" ::: "memory");
	for (;;) {
	}
}
