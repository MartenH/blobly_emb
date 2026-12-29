/* watchdog.c — the hardware watchdog of the S32K358 (boards/common/watch.h): SWT_0, CM7_0's. It counts on SIRC, the
 * chip's own 32 kHz oscillator. The first time it runs out it raises an interrupt, which no handler
 * takes, so crash.c records what ran; the second time it resets the chip, for a core that takes no
 * interrupt. Each is half of the time the node states. Written against [RM] chapter 66 and [HAL]
 * S32K358_SWT.h. reset.S has opened its clock gate and left it stopped. */
#include "board_mcu.h"
#include "bootmap.h"
#include "watch.h"

#define SIRC_KHZ   32u
#define UNLOCK_1   0xC520u
#define UNLOCK_2   0xD928u
#define FEED_1     0xA602u
#define FEED_2     0xB480u
/* every master the chip lets this far, which is CM7_0 (xrdc_map.h) */
#define MASTERS    0xFF000000u
#define CR_LOCKED  SWT_CR_SLK_MASK /* its registers are read-only until the unlock keys */
#define CR_STOPPED (MASTERS | SWT_CR_ITR_MASK | SWT_CR_FRZ_MASK) /* FRZ: it stands still while the core is halted */

#define EXCEPTION_SWT0 (16u + (uint32_t)SWT0_IRQn)

void board_watchdog_start(uint32_t ms) {
	IP_SWT_0->SR = UNLOCK_1;
	IP_SWT_0->SR = UNLOCK_2;
	IP_SWT_0->CR = CR_STOPPED;
	IP_SWT_0->TO = ms / 2u * SIRC_KHZ;
	IP_SWT_0->IR = SWT_IR_TIF_MASK;
	NVIC_ClearPendingIRQ(SWT0_IRQn);
	NVIC_SetPriority(SWT0_IRQn, 0u);
	NVIC_EnableIRQ(SWT0_IRQn);
	IP_SWT_0->CR = CR_STOPPED | SWT_CR_WEN_MASK | CR_LOCKED;
}

WATCH_NO_FPU void board_watchdog_feed(void) {
	IP_SWT_0->SR = FEED_1;
	IP_SWT_0->SR = FEED_2;
}

/* The causes reset.S took, in the boot manager's entry where there is one. The boot manager, which asks first, takes
 * this one out of what it hands on, or the application would record the run a second time. */
int board_watchdog_reset(void) {
#ifdef BOARD_BOOT_IMAGE
	((volatile uint32_t *)BOOT_CAUSE_ADDR)[1] = g_boot_fes & ~MC_RGM_FES_SWT0_RST_MASK;
#endif
	return (g_boot_fes & MC_RGM_FES_SWT0_RST_MASK) != 0u;
}

WATCH_NO_FPU int board_watchdog_fired(void) {
	uint32_t ipsr;
	__asm__ volatile("mrs %0, ipsr" : "=r"(ipsr));
	return (ipsr & 0x1FFu) == EXCEPTION_SWT0;
}
