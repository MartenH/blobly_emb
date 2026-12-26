/* mpu.c — the MPU, programmed from the board's mpu_map.h (mpu.h). An access the map forbids is a
 * processor fault, which crash.c records before it resets the ECU. */
#include "mpu.h"
#include "bootmap.h"
#include "mpu_map.h"

#define MPU_TYPE (*(volatile uint32_t *)0xE000ED90u)
#define MPU_CTRL (*(volatile uint32_t *)0xE000ED94u)
#define MPU_RNR (*(volatile uint32_t *)0xE000ED98u)
#define MPU_RBAR (*(volatile uint32_t *)0xE000ED9Cu)
#define MPU_RASR (*(volatile uint32_t *)0xE000EDA0u)
#define RBAR_VALID (1u << 4) /* RBAR names the region itself, so one write moves it */

/* the two highest regions, above anything the map says */
#define MAIN_GUARD (MCU_MPU_REGIONS - 2u)
#define THREAD_GUARD (MCU_MPU_REGIONS - 1u)
#define GUARD_RASR (MPU_SIZE(7) | MPU_CONST | MPU_WB)
/* below them, the running thread's application memory. A core with 8 regions has none to spare for it */
#if MCU_MPU_REGIONS >= 16
#define APP_REGION (MCU_MPU_REGIONS - 3u)
#define MAP_MAX APP_REGION
#else
#define MAP_MAX MAIN_GUARD
#endif

#define MAP_LEN (sizeof g_mpu_map / sizeof g_mpu_map[0])
_Static_assert(MAP_LEN <= MAP_MAX, "mpu_map.h has more regions than the part leaves for it");
#ifdef MPU_FENCE
/* in the image's symbols, which scripts/check_fence.sh reads */
__asm__(".global mpu_fence\n.set mpu_fence, 1");
#endif

_Static_assert((1u << 7) == MPU_GUARD, "the guard is one region of MPU_GUARD bytes");

extern char __stack_start__[]; /* the linker script's: the low end of the main stack */

static void region(uint32_t n, uint32_t base, uint32_t rasr) {
	MPU_RNR = n;
	MPU_RASR = 0;
	MPU_RBAR = base;
	MPU_RASR = rasr;
}

void mpu_start(void) {
	/* a processor with fewer regions than its board.mk states would run without some of them */
	if (((MPU_TYPE >> 8) & 0xFFu) < MCU_MPU_REGIONS) __asm__ volatile("udf #0");
	__asm__ volatile("dmb" ::: "memory");
	MPU_CTRL = 0;
#ifdef MPU_FIRST
	MPU_FIRST(); /* what the core sets up once, with registers its map then closes */
#endif
	for (uint32_t i = 0; i < MCU_MPU_REGIONS; i++) region(i, 0, 0);
	for (uint32_t i = 0; i < MAP_LEN; i++) region(i, g_mpu_map[i].base, g_mpu_map[i].rasr);
	/* until the first thread runs, both guards are the main stack's */
	region(MAIN_GUARD, MPU_GUARD_AT(__stack_start__), GUARD_RASR);
	region(THREAD_GUARD, MPU_GUARD_AT(__stack_start__), GUARD_RASR);
	/* on, and off inside a HardFault or an NMI: crash.c writes its record whatever the map says */
#ifdef MPU_FENCE
	MPU_CTRL = 1u; /* where no region is, nothing */
#else
	MPU_CTRL = (1u << 2) | 1u; /* where no region is, the default map */
#endif
	__asm__ volatile("dsb\n\tisb" ::: "memory");
#ifdef MPU_LAST
	MPU_LAST(); /* what the core does before anything else once the map is on */
#endif
}

void mpu_thread(const void *stack_low) {
	/* the bootloader's threads run with the MPU off: a region written then does nothing */
	MPU_RBAR = MPU_GUARD_AT(stack_low) | RBAR_VALID | THREAD_GUARD;
	__asm__ volatile("dsb" ::: "memory"); /* the exception return into the thread does the rest */
}

#if MCU_MPU_REGIONS >= 16
void mpu_area(struct app_area *a, uint32_t base, uint32_t len) {
	uint32_t n = 8; /* 256 bytes: the smallest region with parts that can be left out */
	while ((1u << n) < len) n++;
	uint32_t eighth = 1u << (n - 3u);
	uint32_t used = (len + eighth - 1u) / eighth;
	if (base % (1u << n) != 0) __asm__ volatile("udf #0"); /* not where app_mem.ld puts one */
	a->rbar = base | RBAR_VALID | APP_REGION;
	a->rasr = MPU_SIZE(n) | ((0xFFu << used) & 0xFFu) << 8 | MPU_APP | MPU_WB;
}

void mpu_app(const struct app_area *a) {
	MPU_RNR = APP_REGION;
	MPU_RASR = 0;
	if (a != 0) {
		MPU_RBAR = a->rbar;
		MPU_RASR = a->rasr;
	}
	__asm__ volatile("dsb" ::: "memory"); /* as in mpu_thread */
}
#endif
