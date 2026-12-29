/* boards/sim_m7/bootmap.h — the boot manager <-> application contract on the simulated board: the
 * H723's map (boards/h723/bootmap.h) moved to the machine's code RAM at 0, which stands in for
 * flash (flash_sim.c). */
#ifndef BLOBLY_SIM_M7_BOOTMAP_H
#define BLOBLY_SIM_M7_BOOTMAP_H

#define BOOT_BASE 0x00000000u
#define BOOT_SIZE 0x00020000u
#define APP_BASE 0x00020000u
#define APP_SIZE 0x000A0000u
#define APP_VECTORS (APP_BASE + 0x400u)
#define FLASH_SECTOR 0x00020000u

/* the NvM journal's sector pair (docs/nvm.md; boards/common/nvm_map.c) */
#define NVM_A_ADDR 0x000C0000u
#define NVM_B_ADDR 0x000E0000u
#define NVM_SIZE 0x00020000u

/* The end of the machine's data RAM, past what threadx.ld and bare.ld give an image. QEMU's reset
 * writes only what it loaded from a file, so these outlive a system reset, as SRAM4 does on the
 * STM32H7. */
/* flash_sim.c: a bit per flash word, set once it is programmed; 4 KB for 1 MB of flash */
#define SIM_FLASH_DONE_ADDR 0x203FE000u
#define SIM_FLASH_MADE_ADDR 0x203FFFD0u /* flash_sim.c: the flash has its first content */

/* The crash records (boards/common/crash.h), 64 bytes per core: what a processor fault leaves for the
 * next start. */
#define CRASH_ADDR 0x203FFF40u /* to 0x203FFFC0 */

/* Where the harness loads the application slot's first content (sim_m7.py), in the machine's PSRAM.
 * Not in the slot itself: QEMU writes a loaded file back at every reset, over what was flashed since. */
#define SIM_STAGE_ADDR 0x60000000u
#define BOOTCELL_REQ_ADDR 0x203FFFE0u
#define BOOTCELL_REQ_MAGIC 0x544F4F42u /* 'BOOT' */
#define BOOTCELL_INFO_ADDR 0x203FFFF0u
#define BOOTCELL_INFO_MAGIC 0x46495442u /* 'BTIF' */
#define BOOTCELL_START_ADDR 0x203FFFC0u /* the failed starts in a row (bootcell.h) */

#define BOOT_REASON_NORMAL 0u
#define BOOT_REASON_PROGRAMMED 1u /* app was (re)flashed this cycle */
#define BOOT_REASON_NO_APP 2u     /* stayed in boot: no valid image */

#endif
