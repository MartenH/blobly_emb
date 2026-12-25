/* mpu_map.h — the memory map each core of the NUCLEO-H755ZI-Q runs under (boards/common/mpu.h says how the table reads,
 * docs/memory-protection.md what it is for). A later region decides over an earlier one. */
#ifndef BLOBLY_H755ZI_MPU_MAP_H
#define BLOBLY_H755ZI_MPU_MAP_H

#if defined(CORE_CM4)
/* 8 regions: with the two guards, one is left. This core never writes the flash. */
static const struct mpu_region g_mpu_map[] = {
	{0x00000000u, MPU_512MB | MPU_CONST | MPU_WT},      /* what is not listed below: read only */
	{0x00000000u, MPU_64KB | MPU_CLOSED | MPU_WT},      /* address 0: a pointer never set */
	{0x08000000u, MPU_2MB | MPU_CODE | MPU_WT},         /* the flash, both banks */
	{0x10000000u, MPU_512KB | MPU_DATA | MPU_WT},       /* its own RAM, SRAM1..3 as the Cortex-M4 sees it */
	{0x20000000u, MPU_512MB | MPU_DATA | MPU_WB},       /* every RAM: never executed */
};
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
