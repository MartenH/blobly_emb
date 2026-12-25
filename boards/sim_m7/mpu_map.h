/* mpu_map.h — the memory map the simulated board runs under (boards/common/mpu.h says how the table reads,
 * docs/memory-protection.md what it is for). A later region decides over an earlier one. */
#ifndef BLOBLY_SIM_M7_MPU_MAP_H
#define BLOBLY_SIM_M7_MPU_MAP_H

static const struct mpu_region g_mpu_map[] = {
	{0x00000000u, MPU_512MB | MPU_CONST | MPU_WT},      /* what is not listed below: read only */
	{0x00000000u, MPU_1MB | MPU_CODE | MPU_WT},         /* the code RAM that stands in for flash */
#ifdef BOARD_BEHIND_BOOT
	/* address 0: a pointer never set. The boot manager's image lies there; a lone image is there itself */
	{0x00000000u, MPU_64KB | MPU_CLOSED | MPU_WT},
#endif
	{NVM_A_ADDR, MPU_256KB | MPU_DATA | MPU_WT},        /* the journal, programmed by storing to it (flash_sim.c) */
	{0x20000000u, MPU_512MB | MPU_DATA | MPU_WB},       /* every RAM: never executed */
};

_Static_assert(NVM_B_ADDR == NVM_A_ADDR + NVM_SIZE && 2u * NVM_SIZE == 0x40000u && NVM_A_ADDR % 0x40000u == 0u,
               "the journal's two sectors are one region of 256 KB");

#endif
