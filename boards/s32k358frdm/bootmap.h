/* boards/s32k358frdm/bootmap.h — the flash layout's one statement on this board. So far it names
 * the NvM journal alone (docs/nvm.md; boards/common/nvm_map.c): there is no bootloader yet, and
 * an image is linked where bare.ld and threadx.ld put it, in code-flash block 0.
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

#define NVM_A_ADDR 0x10002000u /* sectors 1..4 */
#define NVM_B_ADDR 0x1000A000u /* sectors 5..8 */
#define NVM_SIZE 0x00008000u   /* 32 KB each */

#endif
