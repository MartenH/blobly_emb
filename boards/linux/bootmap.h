/* boards/linux/bootmap.h — the data flash of the Linux board, a file that board.c maps here, and the
 * NvM journal's halves in it (docs/nvm.md), and the crash records. There is no boot manager, so no application slot. */
#ifndef BLOBLY_LINUX_BOOTMAP_H
#define BLOBLY_LINUX_BOOTMAP_H

#define FLASH_SECTOR 0x00002000u /* the erase unit: 8 KB */

#define NVM_A_ADDR 0x50000000u
#define NVM_B_ADDR 0x50020000u
#define NVM_SIZE 0x00020000u /* 128 KB each, as an STM32H7's sectors */

/* The crash records (boards/common/crash.h), 64 bytes per core: a page of the RAM the cores share, past
 * the window, that a reset leaves alone (chip.c). */
#define CRASH_ADDR 0x40010000u
#define CRASH_SIZE 0x00001000u

#endif
