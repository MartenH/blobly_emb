/* mpu_map.h — the memory map each core of the FRDM-A-S32K358 runs under (boards/common/mpu.h says how the table reads,
 * docs/memory-protection.md what it is for). A later region decides over an earlier one. */
#ifndef BLOBLY_S32K358FRDM_MPU_MAP_H
#define BLOBLY_S32K358FRDM_MPU_MAP_H

#ifndef BOARD_SATELLITE
/* the linker scripts' block of code that runs from RAM (flash_c40.c, board.c), 256 bytes. CM7_2's image has none */
extern char __ramfunc_start__[];
#endif

static const struct mpu_region g_mpu_map[] = {
	/* what is not listed below: read only, the data flash too, whose journal is programmed through the
	 * flash controller (flash_c40.c) */
	{0x00000000u, MPU_512MB | MPU_CONST | MPU_WT},
	{0x00000000u, MPU_64KB | MPU_CLOSED | MPU_WT},      /* address 0: a pointer never set (ITCM, unused) */
	{0x00400000u, MPU_2MB | MPU_CODE | MPU_WT},         /* code-flash block 0, where every image lies */
	{0x20000000u, MPU_512MB | MPU_DATA | MPU_WB},       /* every RAM: never executed */
#ifndef BOARD_SATELLITE
	{(uint32_t)__ramfunc_start__, MPU_256B | MPU_CODE | MPU_WB},
#endif
};

#endif
