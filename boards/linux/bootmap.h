/* boards/linux/bootmap.h — the data flash of the Linux board, a file that board.c maps here, and the
 * NvM journal's halves in it (docs/nvm.md). There is no boot manager, so no application slot. */
#ifndef BLOBLY_LINUX_BOOTMAP_H
#define BLOBLY_LINUX_BOOTMAP_H

#define FLASH_SECTOR 0x00002000u /* the erase unit: 8 KB */

#define NVM_A_ADDR 0x50000000u
#define NVM_B_ADDR 0x50008000u
#define NVM_SIZE 0x00008000u /* 32 KB each */

#endif
