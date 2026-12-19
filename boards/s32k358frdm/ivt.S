/* The S32K358's image vector table (IVT): the 256-byte boot header the boot ROM (SBAF) reads at
 * the base of code flash before any core runs. bare.ld places it at 0x00400000, the first address
 * SBAF searches.
 *
 * The layout is RTD's and the factory image's: step 0 read the factory IVT as 5AA55AA5 00000001
 * FFFFFFFF 00402000 FFFFFFFF 00402000 FFFFFFFF 00402000 FFFFFFFF 00000000 00402000 ([ST0]), the
 * words RTD's startup_cm7.s writes at the same offsets ([RTD]), and Zephyr and NuttX write the
 * same boot word and LC pointer on the S32K344 ([ZS] soc.c:24-55, [NX] s32k3xx_flashboot.c:42-62).
 *
 * The boot configuration word is exactly 0x00000001: CM7_0 (the lockstep pair) boots alone, and
 * every other bit stays clear: BOOT_SEQ (secure boot, which does not boot without HSE firmware),
 * APP_SWT_INIT and bit 8 (plan D10). The other cores' start addresses are 0: CM7_2 is started
 * later by CM7_0 through MC_ME, never by SBAF. Reserved words are 0xFFFFFFFF, as RTD and the
 * factory image write them.
 *
 * [ST0] docs/s32k358.md, "The factory state (step 0)" (the bench, 2026-12-08); [RTD] NXP RTD
 * 3.0.0 startup_cm7.s (proprietary, read for facts); [ZS] Zephyr soc/nxp/s32/s32k3; [NX] NuttX
 * arch/arm/src/s32k3xx. */

#ifndef BOARD_BEHIND_BOOT /* behind a boot manager the IVT is its image's (bootmap.h) */
	.syntax unified

	.section .ivt, "a"
	.p2align 2
	.global g_ivt
	.type g_ivt, %object
g_ivt:
	.word 0x5AA55AA5        /* +0x00 IVT marker */
	.word 0x00000001        /* +0x04 boot configuration: bit 0 CM7_0, nothing else */
	.word 0xFFFFFFFF        /* +0x08 reserved */
	.word __vector_table    /* +0x0C CM7_0 vector table (bare.ld: .isr_vector, 1 KB aligned) */
	.word 0xFFFFFFFF        /* +0x10 reserved */
	.word 0                 /* +0x14 CM7_1 start address: the lockstep checker, never booted alone */
	.word 0xFFFFFFFF        /* +0x18 reserved */
	.word 0                 /* +0x1C CM7_2 start address: started by CM7_0 (plan D10) */
	.word 0xFFFFFFFF        /* +0x20 reserved */
	.word 0                 /* +0x24 LC configuration word pointer: none */
	.word 0                 /* +0x28 CM7_3 start address in RTD's layout (the factory wrote */
	                        /*       0x00402000; its meaning on the S32K358 is R1's to confirm) */
	.fill 53, 4, 0xFFFFFFFF /* +0x2C..+0xFF reserved */
	.size g_ivt, . - g_ivt
#endif
