/* boards/h755zi/bootmap.h — the boot manager <-> application contract on this
 * board (docs/bootloader.md): flash layout + the no-init handshake cells. The
 * generator, the boot image, and the app glue all include THIS — the numbers
 * appear nowhere else.
 *
 * Flash (bank 1): boot = sector 0 (128 KB, never field-updated); app region =
 * sectors 1..7. The app's 64-byte image header sits at APP_BASE; its vector
 * table at APP_BASE + 0x400 (VTOR wants the table's size rounded up to a power of two — 166
 * words, so 1 KiB; checked by tools/vectab/vectab_test.v — mkimage pads header->vectors, the CRC covers the pad). */
#ifndef BLOBLY_H755_BOOTMAP_H
#define BLOBLY_H755_BOOTMAP_H

#define BOOT_BASE 0x08000000u
#define BOOT_SIZE 0x00020000u /* sector 0 */
#define APP_BASE 0x08020000u
#define APP_SIZE 0x000E0000u /* sectors 1..7 */
#define APP_VECTORS (APP_BASE + 0x400u)
#define FLASH_SECTOR 0x00020000u /* the erase unit: the boot erases the app a sector per step */

/* The NvM journal's sector pair (docs/nvm.md; boards/common/nvm_map.c) = the BANK-2 TAIL,
 * sectors 6 + 7, carved OUT of the CM4 link regions in cm4_*.ld. Bank-2 programs and erases never
 * stall the CM7, which executes from bank 1 (true read-while-write); the CM4 executes from the
 * bank-2 HEAD, and an intra-bank erase stalls its fetches for the erase's duration. That is
 * accepted because erases run only at a quiet point (the append path never erases; the generated
 * flush runs erase_pending at the NM sleep edges): a CM4 workload that must run through a sleep
 * window copies its image to RAM at boot, or is parked by an xcore-cell handshake first. Appends
 * (32-byte programs, microseconds) stall it negligibly. */
#define NVM_A_ADDR 0x081C0000u /* bank 2, sector 6 */
#define NVM_B_ADDR 0x081E0000u /* bank 2, sector 7 */
#define NVM_SIZE 0x00020000u   /* 128 KB each */

/* Handshake cells in D3 SRAM4 — survive NVIC_SystemReset, garbage after POR
 * (that's what the magics are for). In the part of the shared window that
 * xcore_map.h leaves to a board (+0x0F00). Layout: [magic, arg] each. */
#define BOOTCELL_REQ_ADDR 0x38000FE0u /* app -> boot: enter programming mode */
#define BOOTCELL_REQ_MAGIC 0x544F4F42u /* 'BOOT' */
#define BOOTCELL_INFO_ADDR 0x38000FF0u /* boot -> app: reason, bl version */
#define BOOTCELL_INFO_MAGIC 0x46495442u /* 'BTIF' */
#define BOOTCELL_START_ADDR 0x38000FD0u /* the failed starts in a row (bootcell.h) */

/* The crash records (boards/common/crash.h), 64 bytes per core, in the same RAM, before
 * the handshake cells: what a processor fault leaves for the next start. */
#define CRASH_ADDR 0x38000F00u /* to 0x38000F80 */

/* boot_info reasons */
#define BOOT_REASON_NORMAL 0u
#define BOOT_REASON_PROGRAMMED 1u /* app was (re)flashed this cycle */
#define BOOT_REASON_NO_APP 2u     /* stayed in boot: no valid image */

#endif
