/* mpu_map.h — the memory map each core of the FRDM-A-S32K358 runs under (boards/common/mpu.h says how the table reads,
 * docs/memory-protection.md what it is for). A later region decides over an earlier one. */
#ifndef BLOBLY_S32K358FRDM_MPU_MAP_H
#define BLOBLY_S32K358FRDM_MPU_MAP_H

#include "s32k358frdm.h"
#include "xcore.h"

#ifdef BOARD_SATELLITE
/* CM7_2, inside a fence: its own flash and RAM, the shared memory, and the registers its image uses. The
 * rest of the chip is CM7_0's, and what CM7_2 wants of it it asks for over the shared memory
 * (docs/memory-protection.md "The second core of the S32K358"). closed.txt names what is closed.
 *
 * The clocks are read, not written: board_timebase_init() checks what CM7_0 set up, and the CAN driver
 * asks whether its controller is clocked. */
#define MPU_FENCE
#if BOARD_PROTECT_CORES
#include "xrdc.h"
#define MPU_LAST xrdc_prove
#endif
/* FlexCAN0..2 (0x40304000, 0x40308000, 0x4030C000) are two eighths each of the 64 KB from 0x40300000. This
 * core gets those it drives (BOARD_SAT_CANS, s32k358frdm.h) */
#define CAN_EIGHTHS(n) (((BOARD_SAT_CANS >> (n)) & 1) ? 3u << (2u * (n) + 2u) : 0u)
#define CAN_CLOSED (0xFFu & ~(CAN_EIGHTHS(0) | CAN_EIGHTHS(1) | CAN_EIGHTHS(2)))

static const struct mpu_region g_mpu_map[] = {
	{BOARD_SAT_VTOR, MPU_512KB | MPU_CODE | MPU_WT},    /* its flash */
	{0x20440000u, MPU_256KB | MPU_DATA | MPU_WB},       /* its RAM, SRAM_1 */
	{XCORE_BASE, MPU_64KB | MPU_CONST | MPU_WB},        /* the shared memory: read only */
	{XCORE_SAT_BASE, MPU_32KB | MPU_DATA | MPU_WB},     /* but for the half this core writes */
	{0x40274000u, MPU_16KB | MPU_CONST | MPU_DEV},      /* STM_0, the time base */
	{0x402D8000u, MPU_32KB | MPU_CONST | MPU_DEV},      /* MC_CGM and MC_ME: which clocks run */
	{0x4039C000u, MPU_16KB | MPU_CONST | MPU_DEV},      /* CONFIGURATION_GPR: FIRC's divider */
	{0x400BC000u, MPU_16KB | MPU_DATA | MPU_DEV},       /* MU_2's side B, which interrupts CM7_0 (mu2.h) */
#if BOARD_SAT_CANS != 0
	{0x40300000u, MPU_64KB | MPU_WITHOUT(CAN_CLOSED) | MPU_DATA | MPU_DEV}, /* its CAN controllers */
#endif
};
#if BOARD_PROTECT_CORES
_Static_assert(sizeof g_mpu_map / sizeof g_mpu_map[0] <= XRDC_LENT, "CM7_2's proof borrows a region of the map's (xrdc.c)");
#endif
#else
/* the linker scripts' block of code that runs from RAM (flash_c40.c, board.c), 256 bytes */
extern char __ramfunc_start__[];
#ifndef RAMFUNC_BASE /* tools/mpumap, which has no linker script, states it */
#define RAMFUNC_BASE ((uint32_t)__ramfunc_start__)
#endif

/* CM7_0. No memory is open here that the chip is to close to this core (xrdc_map.h): a Cortex-M7 reads ahead
 * from memory its map opens, which the chip would take for an attempt. The registers, from 0x40000000 on,
 * have no row, as on every board. */
static const struct mpu_region g_mpu_map[] = {
	/* what is not listed below: closed, address 0 too, where a pointer never set leads */
	{0x00000000u, MPU_4GB | MPU_WITHOUT(0x84) | MPU_CLOSED | MPU_WT},
	{BOOT_BASE, MPU_512KB | MPU_CODE | MPU_WT},       /* the code flash, where this core's images lie */
	{BOARD_SAT_VTOR, MPU_512KB | MPU_CONST | MPU_WT}, /* and CM7_2's, looked into before it is started */
	/* the data flash, whose journal is programmed through the flash controller (flash_c40.c) */
	{0x10000000u, MPU_128KB | MPU_CONST | MPU_WT},
	{0x20000000u, MPU_128KB | MPU_DATA | MPU_WB},     /* this core's own fast RAM, DTCM */
	/* SRAM_0..2, 768 KB, never executed; what CM7_2 writes, its RAM and its half of the shared memory, is read */
	{0x20400000u, MPU_1MB | MPU_WITHOUT(0xC0) | MPU_DATA | MPU_WB},
	{0x20440000u, MPU_256KB | MPU_CONST | MPU_WB},
	{XCORE_SAT_BASE, MPU_32KB | MPU_CONST | MPU_WB},
	{RAMFUNC_BASE, MPU_256B | MPU_CODE | MPU_WB},
};
#endif
_Static_assert(XCORE_HALF == 0x8000u && XCORE_SAT_BASE == XCORE_BASE + 0x8000u, "the shared memory is two halves of 32 KB");

#endif
