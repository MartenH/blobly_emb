/* watchdog.c — the hardware watchdog of the simulated board (boards/common/watch.h): the machine's CMSDK APB watchdog.
 * The first time it runs out it raises the NMI, which crash.c records as any exception nobody handles;
 * the second time QEMU resets the machine. Each is half of the time the node states. Written against
 * ARM's Cortex-M System Design Kit (DDI 0479) and QEMU's hw/watchdog/cmsdk-apb-watchdog.c. */
#include "watch.h"

#define REG(a) (*(volatile uint32_t *)(a))
#define WDOG_LOAD   REG(0x40008000u)
#define WDOG_CTRL   REG(0x40008008u)
#define WDOG_INTCLR REG(0x4000800Cu)
#define WDOG_LOCK   REG(0x40008C00u)
#define CTRL_INTEN  (1u << 0)
#define CTRL_RESEN  (1u << 1)
#define UNLOCK      0x1ACCE551u
#define CLOCK_KHZ   25000u
#define EXCEPTION_NMI 2u

void board_watchdog_start(uint32_t ms) {
	WDOG_LOCK = UNLOCK;
	WDOG_LOAD = ms / 2u * CLOCK_KHZ;
	WDOG_CTRL = CTRL_INTEN | CTRL_RESEN;
}

/* it counts from LOAD again */
WATCH_NO_FPU void board_watchdog_feed(void) {
	WDOG_INTCLR = 1u;
}

/* The machine notes no reset cause. It needs none: nothing masks the NMI, whose record comes first. */
int board_watchdog_reset(void) {
	return 0;
}

/* nothing else in the machine raises the NMI */
WATCH_NO_FPU int board_watchdog_fired(void) {
	uint32_t ipsr;
	__asm__ volatile("mrs %0, ipsr" : "=r"(ipsr));
	return (ipsr & 0x1FFu) == EXCEPTION_NMI;
}
