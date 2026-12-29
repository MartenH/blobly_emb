/* mpu_map.h — the memory map each core of the NUCLEO-H755ZI-Q runs under (boards/common/mpu.h says how the table reads,
 * docs/memory-protection.md what it is for). A later region decides over an earlier one. */
#ifndef BLOBLY_H755ZI_MPU_MAP_H
#define BLOBLY_H755ZI_MPU_MAP_H

#if defined(CORE_CM4)
/* The helper core, inside one fence. Its 8 regions are too few to keep its threads apart, so they keep the
 * whole core in: the Cortex-M7's flash and RAM, the journal, clocks, DMA and every other peripheral are
 * closed to it, and what it wants of them it asks the Cortex-M7 for over the shared memory
 * (docs/memory-protection.md "The helper core").
 *
 * With the two guards one region is left, for one block of registers that the Cortex-M7 leaves to it. */
#include "xcore.h"
#define MPU_FENCE
#define MPU_FIRST xcore_sat_art_on /* the cache in front of its flash */
static const struct mpu_region g_mpu_map[] = {
	/* its flash, the upper bank: the last two parts are the journal */
	{0x08100000u, MPU_1MB | MPU_WITHOUT(0xC0) | MPU_CODE | MPU_WT},
	{0x10000000u, MPU_256KB | MPU_DATA | MPU_WT},       /* its RAM, SRAM1 and 2 */
	{XCORE_BASE, MPU_64KB | MPU_CONST | MPU_WB},        /* the shared memory: read only */
	{XCORE_SAT_BASE, MPU_32KB | MPU_DATA | MPU_WB},     /* but for the half this core writes */
	{0x58026400u, MPU_256B | MPU_DATA | MPU_DEV},       /* HSEM, the semaphore that interrupts the Cortex-M7 (doorbell.c) */
};
_Static_assert(XCORE_SIZE == 0x10000u && XCORE_SAT_BASE == XCORE_BASE + 0x8000u, "the shared memory is two halves of 32 KB");
_Static_assert(NVM_A_ADDR == 0x08100000u + 6u * 0x20000u, "the journal is the last two parts of the bank");
#else
static const struct mpu_region g_mpu_map[] = {
	{0x00000000u, MPU_512MB | MPU_CONST | MPU_WT},      /* what is not listed below: read only */
	{0x00000000u, MPU_64KB | MPU_CLOSED | MPU_WT},      /* address 0: a pointer never set (ITCM, unused) */
	{0x08000000u, MPU_2MB | MPU_CODE | MPU_WT},         /* the flash, both banks */
	{NVM_A_ADDR, MPU_256KB | MPU_DATA | MPU_WT},        /* the journal, programmed by storing to it */
	{0x20000000u, MPU_512MB | MPU_DATA | MPU_WB},       /* every RAM: never executed */
};
#endif

_Static_assert(NVM_B_ADDR == NVM_A_ADDR + NVM_SIZE && 2u * NVM_SIZE == 0x40000u && NVM_A_ADDR % 0x40000u == 0u,
               "the journal's two sectors are one region of 256 KB");

#endif
