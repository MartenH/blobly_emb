/* board_reset_entry: the S32K358's pre-C reset entry (plan D4). startup.c puts it in the vector
 * table's reset slot (board.mk: -DBOARD_RESET_ENTRY=board_reset_entry); it ends in a branch to the
 * C Reset_Handler, which copies .data and zeroes .bss.
 *
 * WHY IT IS ASSEMBLY. SRAM and the TCMs carry ECC that a destructive reset leaves undefined: each
 * 64-bit word must be written whole by a 64-bit store before anything reads it or writes part of
 * it ([ZS] s32k3xx_startup.S:21-27; RTD does the same). A C function would push to the stack, and
 * the C startup's .data and .bss loops store 32 bits at a time. So nothing here touches the stack,
 * and the only stores to RAM before the ECC init is done are the init's own 64-bit ones.
 *
 * IN ORDER (RTD 3.0.0 startup_cm7.s's order for the steps it shares):
 *  1. Interrupts masked; r0-r12 zeroed (RTD zeroes r0-r7), so a register the C code pushes before
 *     writing it holds a defined value on both cores of the lockstep pair.
 *  2. The MSCM and SWT_0 clock gates opened through MC_ME, skipped where they already run. RTD's
 *     startup opens MSCM's alone, which suggests SWT_0's is open at reset; that is the RM's to
 *     confirm (R5), so its gate is opened here, before SWT_0 is touched.
 *  3. On CM7_0 (MSCM CPXNUM 0): SWT_0's CR captured, then soft-unlocked and disabled as RTD's
 *     startup does. Before the ECC init, as in RTD: a watchdog left enabled by a boot word or DCF
 *     state must not expire while 768 KB of SRAM are written.
 *     Then the chip's own start-up code (SBAF) is told to start this image however many resets come:
 *     after more than eight functional or eight destructive ones it starts no application, unless
 *     DCMRWP1 says otherwise ([RM] 32.12, 32.15.2; issue 570). Only a power-on clears the two bits.
 *     They are set at every start, by an application behind a boot manager too, whose boot manager
 *     may be older than this; and here, before anything in this image can ask for a reset.
 *  4. ITCM and DTCM enabled (ITCMCR/DTCMCR EN set, RETEN cleared, as RTD).
 *  5. MC_RGM DES, FES and FREC captured.
 *  6. The ECC init, 64-bit stores: after a destructive reset (DES != 0), or when neither register
 *     names a cause (DES == FES == 0, [ZS]'s rule), the whole of SRAM_0..2 and both TCMs; after a
 *     functional reset, the image's own RAM, bare.ld's RAM region from .ramfunc to the top of
 *     the stack. SRAM keeps its contents and ECC through a functional reset ([ZS]
 *     s32k3xx_startup.S:24-26, which initialises nothing then), so this is not needed for
 *     correctness; it follows RTD, which re-initialises from .bss up after any reset but a
 *     power-on, and starts lower so that everything Reset_Handler then writes with 32-bit stores
 *     (.ramfunc and .data) lies inside it too.
 *     The full fill assumes SRAM_1 and SRAM_2 are clocked at reset, as RTD does: its startup fills
 *     the same 768 KB at power-on before any clock code runs. PRAMC_2 has no MC_ME gate in RTD's
 *     table; PRAMC_1's (PRTN2 COFB0 bit 25, [HALC] Clock_Ip_Data.c:1593) read open on the bench
 *     with partition 2 never written (PRTN2_COFB0_STAT 0x06000007, SWT_1/2's bits 27/28 closed),
 *     and the first boot after the first flash read a DES of 0x1 left from power-on, took this
 *     path and ran. So did a power-on that no connect preceded (bench item 9, docs/s32k358.md):
 *     it read DES 0x1, so it took this path, and the image ran after it.
 *     Where the chip's protection between the cores is still in force from before the reset (XRDC's
 *     CR.GVLD, xrdc.c), CM7_2's RAM is closed to this core, and the store into it would lock it up: then,
 *     whatever the causes say, only the image's own RAM is filled. A reset that left the protection on
 *     left the ECC too. Whether any does is not known.
 *  7. The captured DES, FES, FREC and SWT_0 CR stored to their .noinit globals (board.c), now
 *     that RAM may be written; then the DES and FES bits read are cleared, so the next functional
 *     reset does not read as destructive (write-1-to-clear assumed, R3). Reset escalation is not
 *     touched here: FREC is recorded as found, and FRET and DRET (the thresholds; [ST0] reads 0xF
 *     and 0xF as the factory program left them) keep their values. board_clock_init() clears both
 *     counts once the clock is up (board.c says how and why), so the FREC recorded here is 0, or 1
 *     after a reset MC_RGM counted (a software functional reset does; J-Link's does not).
 *  8. MSP and VTOR set from the image's own vector table, then a branch to Reset_Handler.
 * Every wait is bounded and carries on when it expires. A gate that never reports running makes
 * the access after it fault. Before step 6 that most likely ends in a lockup, not in the
 * HardFault handler: exception entry stacks 32-bit words below the initial SP the core took from
 * the vector table (_estack, the top of SRAM_0), whose ECC a destructive reset has left
 * uninitialised; the core then stops where a debugger finds it (DHCSR S_LOCKUP). A fault whose
 * frame could be stacked is a crash like any other: recorded, then a functional reset (crash.c).
 *
 * BEHIND A BOOT MANAGER (a [boot] node, boot/boot.mk; bootmap.h). The boot manager's image
 * (BOARD_BOOT_IMAGE) runs all of the above and then leaves the four captured words at
 * board_boot_cause (board.c: bootmap.h's BOOT_CAUSE_ADDR), since it has cleared DES and FES. The
 * application's image (BOARD_BEHIND_BOOT) is entered by the boot manager's jump, not by the boot
 * ROM: it takes the four words from there in place of step 5, fills its own RAM as after a
 * functional reset (the boot manager's entry made the fill the cause asked for, and its own use
 * of that RAM ended at the jump), and clears nothing in step 7.
 *
 * CM7_2 (BOARD_SATELLITE, board.mk BOARD_DEFS_SAT: its own image, started by CM7_0's
 * board_core2_start) takes steps 1, 4 and 8 only, and fills its own two TCMs every time. MC_ME, the
 * watchdog and the reset causes are CM7_0's, which has read and cleared them before CM7_2 runs: read
 * here, DES and FES would both be 0 and name the fill that wipes CM7_0's RAM under it. Its SRAM
 * (threadx_cm7_2.ld) needs no fill of its own: CM7_0's destructive-reset fill covered all of SRAM, and
 * a functional reset keeps it.
 *
 * [RM] NXP S32K3xx Reference Manual, Rev. 11.
 * [HAL] hal_nxp@76ba66a6 s32/drivers/s32k3/BaseNXP/header (BSD-3-Clause): the addresses below,
 * since assembly cannot include its C headers. [HALC] the same pin's Mcu/src/Clock_Ip*.c.
 * [RTD] NXP RTD 3.0.0 startup_cm7.s (proprietary, read for facts). [ZS] Zephyr
 * soc/nxp/s32/s32k3/s32k3xx_startup.S (S32K344 evidence). [ARM] Cortex-M7 TRM / ARMv7-M ARM.
 * [ST0] docs/s32k358.md, "The factory state (step 0)" (as the factory program left it). */

	.syntax unified
	.cpu cortex-m7
	.thumb

	.equ MC_ME_CTL_KEY,           0x402DC000 /* [HAL] S32K358_MC_ME.h:139 (base), :73 */
	.equ MC_ME_PRTN1_PUPD,        0x402DC304 /* [HAL] S32K358_MC_ME.h:108 */
	.equ MC_ME_PRTN1_COFB0_STAT,  0x402DC310 /* [HAL] S32K358_MC_ME.h:111 */
	.equ MC_ME_PRTN1_COFB0_CLKEN, 0x402DC330 /* [HAL] S32K358_MC_ME.h:116 */
	.equ MC_ME_PUPD_PCUD,         0x1        /* [HAL] S32K358_MC_ME.h:577 */
	.equ MC_ME_KEY,               0x5AF0     /* [HALC] Clock_Ip_Specific.c:479 */
	.equ MC_ME_INV_KEY,           0xA50F     /* [HALC] Clock_Ip_Specific.c:481 */
	.equ COFB0_MSCM,              0x01000000 /* REQ24 ([HAL] S32K358_MC_ME.h:1186; [HALC] Clock_Ip_Data.c:1562) */
	.equ COFB0_SWT0,              0x10000000 /* REQ28 ([HAL] S32K358_MC_ME.h:1191; [HALC] Clock_Ip_Data.c:1691) */
	.equ MSCM_CPXNUM,             0x40260004 /* [HAL] S32K358_MSCM.h:150 (base), :77 */
	.equ SWT0_CR,                 0x40270000 /* [HAL] S32K358_SWT.h:88 (base), :73 */
	.equ SWT_SR,                  0x10       /* [HAL] S32K358_SWT.h:77 */
	.equ SWT_UNLOCK1,             0xC520     /* soft-unlock sequence, [RTD] (NuttX's too) */
	.equ SWT_UNLOCK2,             0xD928
	.equ SWT_CR_OFF,              0xFF000040 /* MAP0-7 set, ITR set, WEN clear: [RTD]; [ST0] reads it */
	.equ CPXNUM_CM7_0,            0          /* [RTD] MAIN_CORE */
	.equ ITCMCR,                  0xE000EF90 /* [ARM] Cortex-M7 TRM: EN bit 0, RETEN bit 2, SZ 6:3 */
	.equ DTCMCR,                  0xE000EF94
	.equ TCMCR_EN,                0x1
	.equ TCMCR_RETEN,             0x4
	.equ ITCM_BASE,               0x00000000 /* [RTD] linker: ITCM 0x0, DTCM 0x20000000 */
	.equ DTCM_BASE,               0x20000000
	.equ MC_RGM_BASE,             0x4028C000 /* [HAL] S32K358_MC_RGM.h:91 */
	.equ MC_RGM_DES,              0x0        /* [HAL] S32K358_MC_RGM.h:73 */
	.equ MC_RGM_FES,              0x8        /* [HAL] S32K358_MC_RGM.h:75 */
	.equ MC_RGM_FREC,             0x14       /* [HAL] S32K358_MC_RGM.h:78 */
	.equ DCMRWP1,                 0x402AC400 /* [HAL] S32K358_DCM_GPR.h:141 (base), :105; reset by a power-on alone */
	.equ DCMRWP1_NO_RECOVERY,     0x00C00000 /* bit 22 after functional resets, 23 after destructive ([RM] 38.2.30) */
	.equ XRDC_CR,                 0x40278000 /* [HAL] S32K358_XRDC.h IP_XRDC_BASE; GVLD bit 0 */
	.equ XRDC_CR_GVLD,            0x1
	.equ COFB0_XRDC,              0x40000000 /* BLOCK30 of PRTN1_COFB0_STAT ([HAL] S32K358_MC_ME.h) */
	.equ SCB_VTOR,                0xE000ED08 /* [ARM] */
	.equ WAIT_MAX,                0x100000   /* bound on the gate polls: well under 1 s at FIRC 48 MHz */

	.section .text.board_reset_entry, "ax", %progbits
	.global board_reset_entry
	.type board_reset_entry, %function
	.thumb_func
board_reset_entry:
	/* 1. Interrupts off; the general registers defined */
	cpsid i
	movs r0, #0
	movs r1, #0
	movs r2, #0
	movs r3, #0
	movs r4, #0
	movs r5, #0
	movs r6, #0
	movs r7, #0
	mov r8, r0
	mov r9, r0
	mov r10, r0
	mov r11, r0
	mov r12, r0

#ifndef BOARD_SATELLITE
	/* 2. MSCM and SWT_0 gates: CLKEN, PUPD.PCUD, the key, then PCUD self-clears and STAT reports
	 *    the blocks running ([RTD]'s MSCM sequence; [HALC] Clock_Ip_Specific.c:265-285) */
	ldr r0, =MC_ME_PRTN1_COFB0_STAT
	ldr r1, [r0]
	ldr r2, =(COFB0_MSCM | COFB0_SWT0)
	bics r2, r2, r1                 /* r2 = the wanted blocks not yet running */
	beq 2f
	ldr r0, =MC_ME_PRTN1_COFB0_CLKEN
	ldr r1, [r0]
	orrs r1, r1, r2
	str r1, [r0]
	ldr r0, =MC_ME_PRTN1_PUPD
	ldr r1, [r0]
	orrs r1, r1, #MC_ME_PUPD_PCUD
	str r1, [r0]
	ldr r0, =MC_ME_CTL_KEY
	ldr r1, =MC_ME_KEY
	str r1, [r0]
	ldr r1, =MC_ME_INV_KEY
	str r1, [r0]
	ldr r0, =MC_ME_PRTN1_PUPD
	ldr r3, =WAIT_MAX
1:	subs r3, r3, #1
	beq 7f                          /* PCUD never cleared: still wait on STAT, on a count of its own */
	ldr r1, [r0]
	tst r1, #MC_ME_PUPD_PCUD
	bne 1b
7:	ldr r0, =MC_ME_PRTN1_COFB0_STAT
	ldr r2, =(COFB0_MSCM | COFB0_SWT0)
	ldr r3, =WAIT_MAX
1:	subs r3, r3, #1
	beq 2f
	ldr r1, [r0]
	bics r1, r2, r1
	bne 1b
2:

	/* 3. On CM7_0 only. SWT_0: CR into r7, then unlock and disable. r7 stays 0xFFFFFFFF on
	 *    another core, whose watchdog is its own image's. SBAF: no recovery mode after resets. */
	mvn r7, #0
	ldr r0, =MSCM_CPXNUM
	ldr r1, [r0]
	cmp r1, #CPXNUM_CM7_0
	bne 3f
	ldr r0, =SWT0_CR
	ldr r7, [r0]
	ldr r1, =SWT_UNLOCK1
	str r1, [r0, #SWT_SR]
	ldr r1, =SWT_UNLOCK2
	str r1, [r0, #SWT_SR]
	ldr r1, =SWT_CR_OFF
	str r1, [r0]
	ldr r0, =DCMRWP1
	ldr r1, [r0]
	orr r1, r1, #DCMRWP1_NO_RECOVERY
	str r1, [r0]
3:
#endif

	/* 4. TCMs on ([RTD]: EN set, RETEN cleared) */
	ldr r0, =ITCMCR
	ldr r1, [r0]
	bic r1, r1, #TCMCR_RETEN
	orr r1, r1, #TCMCR_EN
	str r1, [r0]
	ldr r0, =DTCMCR
	ldr r1, [r0]
	bic r1, r1, #TCMCR_RETEN
	orr r1, r1, #TCMCR_EN
	str r1, [r0]
	dsb
	isb

#ifdef BOARD_SATELLITE
	/* CM7_2: its own TCMs, nothing else (the header says why) */
	ldr r0, =ITCMCR
	ldr r1, =ITCM_BASE
	bl tcm_fill64
	ldr r0, =DTCMCR
	ldr r1, =DTCM_BASE
	bl tcm_fill64
#elif defined(BOARD_BEHIND_BOOT)
	/* 5-7. The causes as the boot manager's entry read them (r4 DES, r5 FES, r6 FREC, r7 SWT_0's
	 *      CR), then this image's own RAM, then the snapshot */
	ldr r0, =board_boot_cause
	ldr r0, [r0]
	ldr r4, [r0]
	ldr r5, [r0, #4]
	ldr r6, [r0, #8]
	ldr r7, [r0, #12]
	ldr r0, =__ecc_partial_start
	ldr r1, =__ecc_partial_end
	bl ecc_fill64
	ldr r0, =g_boot_des
	str r4, [r0]
	ldr r0, =g_boot_fes
	str r5, [r0]
	ldr r0, =g_boot_frec
	str r6, [r0]
	ldr r0, =g_boot_swt0_cr
	str r7, [r0]
#else
	/* 5. Reset causes: r4 DES, r5 FES, r6 FREC */
	ldr r0, =MC_RGM_BASE
	ldr r4, [r0, #MC_RGM_DES]
	ldr r5, [r0, #MC_RGM_FES]
	ldr r6, [r0, #MC_RGM_FREC]

	/* 6. ECC init. A functional reset (DES == 0, FES != 0) initialises only the image's own RAM
	 *    (.ramfunc, .data, .bss, the snapshot and the stack); anything else the whole of SRAM
	 *    and the TCMs. */
	cmp r4, #0
	bne 4f
	cmp r5, #0
	bne 5f
4:	ldr r0, =MC_ME_PRTN1_COFB0_STAT
	ldr r1, [r0]
	tst r1, #COFB0_XRDC             /* not clocked: its registers would fault, and it holds nobody */
	beq 8f
	ldr r0, =XRDC_CR
	ldr r1, [r0]
	tst r1, #XRDC_CR_GVLD
	bne 5f
8:	ldr r0, =__ecc_sram_start
	ldr r1, =__ecc_sram_end
	bl ecc_fill64
	ldr r0, =ITCMCR
	ldr r1, =ITCM_BASE
	bl tcm_fill64
	ldr r0, =DTCMCR
	ldr r1, =DTCM_BASE
	bl tcm_fill64
	b 6f
5:	ldr r0, =__ecc_partial_start
	ldr r1, =__ecc_partial_end
	bl ecc_fill64
6:

	/* 7. The snapshot, then the reset causes cleared (the bits read, written back) */
	ldr r0, =g_boot_des
	str r4, [r0]
	ldr r0, =g_boot_fes
	str r5, [r0]
	ldr r0, =g_boot_frec
	str r6, [r0]
	ldr r0, =g_boot_swt0_cr
	str r7, [r0]
	ldr r0, =MC_RGM_BASE
	str r4, [r0, #MC_RGM_DES]
	str r5, [r0, #MC_RGM_FES]
#ifdef BOARD_BOOT_IMAGE
	/* the boot manager: the same four words left for the application's entry */
	ldr r0, =board_boot_cause
	ldr r0, [r0]
	str r4, [r0]
	str r5, [r0, #4]
	str r6, [r0, #8]
	str r7, [r0, #12]
#endif
#endif

	/* 8. Stack and vectors from this image, whatever the boot ROM or a debugger left */
	ldr r0, =_estack
	msr msp, r0
	ldr r0, =SCB_VTOR
	ldr r1, =__vector_table
	str r1, [r0]
	dsb
	isb
	b Reset_Handler
	.size board_reset_entry, . - board_reset_entry

/* ecc_fill64: zero [r0, r1) with 64-bit stores. Both ends 8-byte aligned (bare.ld asserts it).
 * Clobbers r0, r2, r3; returns through lr, no stack. */
	.type ecc_fill64, %function
	.thumb_func
ecc_fill64:
	movs r2, #0
	movs r3, #0
1:	cmp r0, r1
	bhs 2f
	strd r2, r3, [r0], #8
	b 1b
2:	bx lr
	.size ecc_fill64, . - ecc_fill64

/* tcm_fill64: zero the TCM whose control register is at r0 and whose base is r1, its size read
 * from the register's SZ field: 0x200 << SZ bytes, SZ 3 (4 KB) to 15 ([ARM] Cortex-M7 TRM,
 * ITCMCR/DTCMCR). [ST0] reads ITCMCR 0x3B (SZ 7, 64 KB) and DTCMCR 0x43 (SZ 8, 128 KB), the
 * lockstep sizes RTD derives from MSCM CPXCFG2 0x09080000. Nothing when SZ < 3 (no TCM).
 * Clobbers r0-r3, r12; returns through lr, no stack. */
	.type tcm_fill64, %function
	.thumb_func
tcm_fill64:
	ldr r2, [r0]
	ubfx r2, r2, #3, #4             /* SZ */
	cmp r2, #3
	blo 2f
	movs r3, #0x200
	lsl r3, r3, r2                  /* size in bytes */
	mov r0, r1
	add r1, r1, r3
	mov r12, lr
	bl ecc_fill64
	mov lr, r12
2:	bx lr
	.size tcm_fill64, . - tcm_fill64

	.ltorg
