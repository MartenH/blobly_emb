/* watchdog_iwdg.c — the hardware watchdog of the STM32H7 boards (watch.h): IWDG1, the independent
 * watchdog of the Cortex-M7. It counts on LSI, the chip's own 32 kHz oscillator, which it turns on and keeps
 * on, and its reset restarts the whole chip. It gives no warning first, so a run it ends is reported from
 * the reset cause at the next start. Written against RM0433 / RM0468 / RM0399, as board.c is. */
#include "watch.h"

#define REG(a) (*(volatile uint32_t *)(a))

#define IWDG1_KR  REG(0x58004800u)
#define IWDG1_PR  REG(0x58004804u)
#define IWDG1_RLR REG(0x58004808u)
#define IWDG1_SR  REG(0x5800480Cu)
#define KEY_FEED   0xAAAAu
#define KEY_UNLOCK 0x5555u
#define KEY_START  0xCCCCu

#define RCC_RSR REG(0x580244D0u)
#define RSR_RMVF      (1u << 16) /* forget the causes, which otherwise add up from reset to reset */
#define RSR_IWDG1RSTF (1u << 26)

#define DBGMCU_APB4FZ1 REG(0x5C001054u)
#define FZ_IWDG1 (1u << 18) /* it stands still while the core is halted */

#define LSI_KHZ     32u
#define RELOAD_MAX  4096u /* what RLR counts, less one */
#define PR_DIV256   6u
#define SETTLE_SPIN 4000000u /* PR and RLR take six counts of LSI / 256 at the most, 48 ms */

void board_watchdog_start(uint32_t ms) {
	uint32_t pr = 0, count = ms * LSI_KHZ / 4u; /* PR 0 divides by 4 */
	while (count > RELOAD_MAX && pr < PR_DIV256) {
		count /= 2u;
		pr++;
	}
	if (count > RELOAD_MAX) count = RELOAD_MAX;
	DBGMCU_APB4FZ1 |= FZ_IWDG1;
	IWDG1_KR = KEY_START;
	IWDG1_KR = KEY_UNLOCK;
	IWDG1_PR = pr;
	IWDG1_RLR = count - 1u;
	for (uint32_t i = 0; i < SETTLE_SPIN && IWDG1_SR != 0u; i++) {}
	board_watchdog_feed();
}

WATCH_NO_FPU void board_watchdog_feed(void) {
	IWDG1_KR = KEY_FEED;
}

int board_watchdog_reset(void) {
	uint32_t causes = RCC_RSR;
	RCC_RSR = causes | RSR_RMVF;
	(void)RCC_RSR;
	RCC_RSR = 0;
	return (causes & RSR_IWDG1RSTF) != 0u;
}

WATCH_NO_FPU int board_watchdog_fired(void) {
	return 0;
}
