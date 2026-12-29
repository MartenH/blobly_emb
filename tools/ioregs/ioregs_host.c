/* tools/ioregs/ioregs_host.c — the STM32H7's IO driver (driver/io/io_stm32.c) on the PC (ioregs_test.v builds it):
 * the source the boards run, its peripherals' addresses mapped as plain memory. What a pad does with a register
 * and what a converter or a timer makes of one are the hardware's, so the analog input is not run here. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <stm32h7xx.h>
#include "io_port.h"

enum { GPIO, ADC_IN, PWM };
#define ANALOG 0xFFFFFFFFu /* MODER out of reset */

static int fails;

static void check(int ok, const char *what) {
	if (!ok) {
		printf("FAIL: %s\n", what);
		fails++;
	}
}

static const struct {
	uintptr_t at;
	size_t len;
} map[] = {{0x40000000u, 0x30000u}, {0x58020000u, 0x10000u}}; /* APB1, APB2 and AHB1; AHB4 */

/* a board out of reset, with no point declared */
static void reset(void) {
	blob_io_close();
	for (unsigned i = 0; i < sizeof(map) / sizeof(map[0]); i++) memset((void *)map[i].at, 0, map[i].len);
	GPIOA->MODER = GPIOB->MODER = GPIOC->MODER = GPIOE->MODER = ANALOG;
}

static unsigned mode_of(const GPIO_TypeDef *g, unsigned pin) { return (g->MODER >> (pin * 2u)) & 3u; }

/* PB0 as an output: what the last write asked of the pad, 1 high, 0 low, -1 nothing */
static int pb0(void) {
	uint32_t w = GPIOB->BSRR;
	GPIOB->BSRR = 0;
	return w == 1u ? 1 : w == 1u << 16 ? 0 : -1;
}

static void polarity(int active_low) {
	for (unsigned init = 0; init <= 1; init++) {
		reset();
		check(blob_io_cfg(0, "Lamp", "PB0", 1, init, active_low, GPIO, 0) == 0 && blob_io_init() == 0, "an output is set up");
		check(pb0() == ((int)init ^ active_low), "the init level is the logical one, turned for an active-low pad");
		check(mode_of(GPIOB, 0) == 1u, "the pad is an output");
		for (int level = 1; level >= 0; level--) {
			blob_io_gpio_write(0, level);
			check(pb0() == (level ^ active_low), "a write is the logical level, turned for an active-low pad");
		}
	}
	reset();
	check(blob_io_cfg(0, "Button", "PC13", 0, 0, active_low, GPIO, 0) == 0 && blob_io_init() == 0, "an input is set up");
	check(mode_of(GPIOC, 13) == 0u, "the pad is an input");
	for (int pad = 0; pad <= 1; pad++) {
		int32_t v = -1;
		*(volatile uint32_t *)&GPIOC->IDR = pad ? 1u << 13 : ~(1u << 13);
		check(blob_io_gpio_read(0) == (pad ^ active_low), "a read is the logical level");
		check(blob_io_gpio_read_checked(0, &v) == 0 && v == (pad ^ active_low), "a checked read is the logical level");
	}
}

/* the board's part, as boards/<board>/board.c has it: PE9 and PE11 are two channels of one timer */
#define CLK 200000000u
#ifndef NO_PWM_MAP
int board_io_pwm_map(int port, int pin, void **tim_base, int *chan, int *af, unsigned int *clk_hz) {
	*af = 1;
	*clk_hz = CLK;
	*chan = pin == 11 ? 2 : 1;
	if (port == 4 && (pin == 9 || pin == 11)) *tim_base = TIM1;
	else if (port == 0 && pin == 0) *tim_base = TIM2;
	else if (port == 0 && pin == 1) {
		*tim_base = TIM3;
		*clk_hz = 15000000u; /* too slow for 10 MHz */
	} else return -1;
	return 0;
}
#endif

/* PB0 at its init level, with one or two PWM points beside it: whether the start succeeds */
static int start(const char *pin, unsigned hz, const char *pin2, unsigned hz2) {
	reset();
	check(blob_io_cfg(0, "Fan", pin, 1, 250, 0, PWM, hz) == 0, "a PWM point is declared");
	if (pin2) check(blob_io_cfg(1, "Pump", pin2, 1, 250, 0, PWM, hz2) == 0, "a second PWM point is declared");
	check(blob_io_cfg(2, "Lamp", "PB0", 1, 1, 0, GPIO, 0) == 0, "an output is declared");
	int ok = blob_io_init() == 0;
	check(pb0() == 1 && mode_of(GPIOB, 0) == 1u, "the output is at its init level, whatever the PWM points came to");
	return ok;
}

static void carriers(void) {
#ifdef NO_PWM_MAP
	check(!start("PE9", 20000, 0, 0), "a board with no map refuses every PWM point");
	check(mode_of(GPIOE, 9) == 3u, "its pad is left as it was");
#else
	static const unsigned can[] = {1, 50, 20000, 1000000, 10000000};
	for (unsigned i = 0; i < sizeof(can) / sizeof(can[0]); i++) {
		check(start("PE9", can[i], 0, 0), "a carrier the timer makes is accepted");
		uint64_t period = (uint64_t)(TIM1->PSC + 1u) * (TIM1->ARR + 1u);
		check(TIM1->ARR <= 65535u && CLK / period == can[i], "the timer runs at the carrier asked for");
		check((TIM1->CR1 & TIM_CR1_CEN) != 0u && mode_of(GPIOE, 9) == 2u, "the timer runs, on the pad");
		check(TIM1->CCR1 == 250u * (TIM1->ARR + 1u) / 1000u, "at the init duty");
	}
	check(start("PE9", 20000, "PE11", 20000), "two channels of a timer share a carrier");
	check(start("PE9", 20000, "PA0", 1000), "two timers have a carrier each");

	check(!start("PC6", 20000, 0, 0), "a pad with no timer is refused");
	check(mode_of(GPIOC, 6) == 3u, "and left as it was");
	check(!start("PA1", 10000000, 0, 0), "a carrier the timer cannot make is refused");
	check(mode_of(GPIOA, 1) == 3u, "and its pad left as it was");
	check(!start("PE9", CLK, 0, 0), "a carrier as fast as the clock is refused");
	check(!start("PE9", 20000, "PE11", 1000), "one timer cannot have two carriers");
	check(!start("PC6", 20000, "PE9", 20000), "one refused point fails the start");
	check(mode_of(GPIOE, 9) == 2u && TIM1->ARR != 0u, "with the other running");
	reset();
	check(blob_io_cfg(0, "Fan", "PK3", 1, 0, 0, PWM, 20000) != 0, "a pad the package does not have is refused where it is declared");
#endif
}

int board_io_pin_exists(int port, int pin) {
	(void)pin;
	return port < 8;
}

int main(void) {
	for (unsigned i = 0; i < sizeof(map) / sizeof(map[0]); i++) {
		void *at = (void *)map[i].at;
		if (mmap(at, map[i].len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED_NOREPLACE, -1, 0) != at) {
			perror("the peripherals' addresses");
			return 1;
		}
	}
	polarity(0);
	polarity(1);
	carriers();
	if (fails == 0) printf("ioregs_host: ok\n");
	return fails != 0;
}
