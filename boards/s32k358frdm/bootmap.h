/* boards/s32k358frdm/bootmap.h — the boot manager <-> application contract on this board
 * (docs/bootloader.md, docs/s32k358.md "PR 8") and the NvM journal's place: the flash layout's one
 * statement. The generator, the boot image and the app glue all include THIS.
 *
 * CODE FLASH, block 0 (0x00400000-0x005FFFFF, 8 KB sectors), the one block scripts/jlink.sh loads:
 *
 *   0x00400000  128 KB  the boot manager, with the IVT the boot ROM reads (never field-updated)
 *   0x00420000  384 KB  the application slot: its 64-byte image header at APP_BASE, its vector
 *                       table 1 KB in (VTOR wants the table's size rounded up to a power of two:
 *                       256 words here, tools/vectab/vectab_test.v)
 *   0x00480000          CM7_2's image (threadx_cm7_2.ld), outside the slot: the boot manager
 *                       neither checks nor replaces it
 *
 * A node without [boot] ignores the first two lines: its image is linked at 0x00400000 with the
 * IVT in it (bare.ld, threadx.ld).
 *
 * The journal lives in DATA FLASH (0x10000000-0x1001FFFF, sixteen 8 KB sectors), apart from the
 * code the cores fetch, so `make flash` never erases it and a program or erase there stalls no
 * instruction fetch (docs/s32k358.md, the PR 6 results). Each half is four sectors, 1024 records:
 *
 *   sector 0        never written: the boot ROM looks for a boot header at 0x10000000, and a
 *                   journal that started there could one day put the header's marker at offset 0
 *   sectors 1..4    NVM_A
 *   sectors 5..8    NVM_B
 *   sectors 9..15   free
 *
 * An erase of one half is four sector erases, lowest first (boards/s32k358frdm/flash_c40.c). A
 * reset between them leaves erased sectors below ones still written, which the journal's mount
 * reads as an erase to finish (nvm/journal.v: dirt past the frontier). */
#ifndef BLOBLY_S32K358FRDM_BOOTMAP_H
#define BLOBLY_S32K358FRDM_BOOTMAP_H

#define BOOT_BASE 0x00400000u
#define BOOT_SIZE 0x00020000u /* 128 KB */
#define APP_BASE 0x00420000u
#define APP_SIZE 0x00060000u /* 384 KB, up to CM7_2's image */
#define APP_VECTORS (APP_BASE + 0x400u)
#define FLASH_SECTOR 0x00002000u /* the erase unit: 8 KB */

#define NVM_A_ADDR 0x10002000u /* sectors 1..4 */
#define NVM_B_ADDR 0x1000A000u /* sectors 5..8 */
#define NVM_SIZE 0x00008000u   /* 32 KB each */

/* The handshake cells: the last words of SRAM_2, past everything xcore_map.h lays out in it and in
 * neither image's RAM region, so the reset entry's fill after a functional reset (reset.S: the
 * image's own RAM) leaves them. A destructive reset's fill zeroes them, so a power-on reads as no
 * request. Layout: [magic, arg] each. */
#define BOOTCELL_REQ_ADDR 0x204BFFE0u  /* app -> boot: enter programming mode */
#define BOOTCELL_REQ_MAGIC 0x544F4F42u /* 'BOOT' */
#define BOOTCELL_INFO_ADDR 0x204BFFF0u /* boot -> app: reason */
#define BOOTCELL_INFO_MAGIC 0x46495442u /* 'BTIF' */
#define BOOTCELL_START_ADDR 0x204BFFD0u /* the failed starts in a row (bootcell.h) */
/* boot -> app: what the boot manager's reset entry read and then cleared, four words: MC_RGM DES,
 * FES, FREC and SWT_0's CR (reset.S, which the application's entry takes them from) */
#define BOOT_CAUSE_ADDR 0x204BFFC0u

/* The crash records (boards/common/crash.h), 64 bytes per core, in the same RAM and below the
 * handshake cells: what a processor fault leaves for the next start. */
#define CRASH_ADDR 0x204BFF40u /* to 0x204BFFC0 */

/* boot_info reasons */
#define BOOT_REASON_NORMAL 0u
#define BOOT_REASON_PROGRAMMED 1u /* app was (re)flashed this cycle */
#define BOOT_REASON_NO_APP 2u     /* stayed in boot: no valid image */

#endif
