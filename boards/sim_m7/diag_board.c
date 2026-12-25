/* diag_board.c — the simulated board's diagnostic seam (boards/common/diag_board.c is the STM32H7s').
 *
 * The seeds are NOT random: a generator started at the same value gives each run the same ones, so a
 * test can be repeated. That is a simulation's business only; this file is linked for no chip. */
#include <stdint.h>
#include "diag_io_ok.h"

static uint32_t g_state = 0x5EED1234u;

int diag_sa_init(void) {
	return 1;
}

__attribute__((weak)) int diag_sa_seed(uint8_t *out, int n) {
	for (int i = 0; i < n; i++) {
		g_state ^= g_state << 13;
		g_state ^= g_state >> 17;
		g_state ^= g_state << 5;
		out[i] = (uint8_t)(g_state >> 8);
	}
	return 1;
}

void diag_sys_reset(void) {
	__asm__ volatile("dsb");
	*(volatile uint32_t *)0xE000ED0Cu = (0x5FAu << 16) | (1u << 2);
	for (;;) {
	}
}
