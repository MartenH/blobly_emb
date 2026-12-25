/* mpu_map.h — the memory map the STM32H735G-DK runs under (boards/common/mpu.h says how the table reads,
 * docs/memory-protection.md what it is for). A later region decides over an earlier one. */
#ifndef BLOBLY_H735DK_MPU_MAP_H
#define BLOBLY_H735DK_MPU_MAP_H

static const struct mpu_region g_mpu_map[] = {
	{0x00000000u, MPU_512MB | MPU_CONST | MPU_WT},      /* what is not listed below: read only */
	{0x00000000u, MPU_64KB | MPU_CLOSED | MPU_WT},      /* address 0: a pointer never set (ITCM, unused) */
	{0x08000000u, MPU_1MB | MPU_CODE | MPU_WT},         /* the flash */
	{NVM_A_ADDR, MPU_256KB | MPU_DATA | MPU_WT},        /* the journal, programmed by storing to it */
	{0x20000000u, MPU_512MB | MPU_DATA | MPU_WB},       /* every RAM: never executed */
	{0x60000000u, MPU_512MB | MPU_DATA | MPU_WB},       /* the HyperRAM, at 0x70000000 */
	{0x80000000u, MPU_512MB | MPU_DATA | MPU_WT},       /* the NOR flash, at 0x90000000 */
};

_Static_assert(NVM_B_ADDR == NVM_A_ADDR + NVM_SIZE && 2u * NVM_SIZE == 0x40000u && NVM_A_ADDR % 0x40000u == 0u,
               "the journal's two sectors are one region of 256 KB");

#endif
