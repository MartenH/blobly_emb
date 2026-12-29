/* The simulated board's bring-up (boards/common/board.h): QEMU's machine has its clocks running. */
#include "mps2_an500.h"

void sim_flash_init(void); /* flash_sim.c */
/* an image that links no flash driver keeps nothing in flash */
__attribute__((weak)) void sim_flash_init(void) {
}

void board_clock_init(void) {
	sim_flash_init();
}

/* The counter runs from power-on; what is read is the time since here. */
static uint32_t g_last;
static uint32_t g_rem; /* ticks short of a microsecond */
static uint64_t g_us;

void board_timebase_init(void) {
	g_last = SIM_COUNTER;
}

uint64_t board_now_us(void) {
	uint32_t prim;
	__asm__ volatile("mrs %0, primask; cpsid i" : "=r"(prim) : : "memory");
	uint32_t now = SIM_COUNTER;
	uint64_t t = (uint64_t)(uint32_t)(now - g_last) + g_rem;
	g_last = now;
	g_us += t / SIM_COUNTER_MHZ;
	g_rem = (uint32_t)(t % SIM_COUNTER_MHZ);
	uint64_t r = g_us;
	__asm__ volatile("msr primask, %0" : : "r"(prim) : "memory");
	return r;
}

/* no controller, no pads: can_sim.c sets its UART up when the bus is opened */
void board_can_clock_pins_init(void) {
}
