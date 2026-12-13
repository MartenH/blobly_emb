#ifndef BLOBLY_S32K358FRDM_H
#define BLOBLY_S32K358FRDM_H

/* What the FRDM-A-S32K358 board offers beyond boards/common/board.h. board.mk force-includes it
 * into every translation unit, assembly too: hence the guard, since the declarations are C. Kept
 * free of the NXP register headers, which only board.c includes. */
#ifndef __ASSEMBLER__

#include <stdint.h>

/* Set one of the two RGB LEDs: led 0 is D16 (PTG29 red, PTG30 green, PTG31 blue), led 1 is D22
 * (PTF21, PTF22, PTF23) ([UM] §12.1 Table 17). rgb bit 0 lights red, bit 1 green, bit 2 blue; the
 * LEDs are active high. Any other led number does nothing. */
void board_led_set(int led, int rgb);

/* Where MUX_0 reports the core is, in MHz: 48 (FIRC) until board_clock_init() has found MUX_0 on
 * the PLL PHI0 it set up, then 240; left on FIRC, FIRC's rate as its post-divider sets it (48, 24
 * or 3). */
extern volatile uint32_t g_cpu_mhz;

/* Which step of board_clock_init() did not complete (one of board.c's CLOCK_FAULT_* codes), 0 when
 * every step did; g_clock_fault_reg holds the register that stopped it, as last read. A fault
 * leaves the core on FIRC, with two exceptions board.c describes: a switch to PLL PHI0 that
 * reported failure but landed (g_cpu_mhz then 240), and MUX_0 failing to come back to FIRC. */
extern volatile uint32_t g_clock_fault;
extern volatile uint32_t g_clock_fault_reg;

/* The time base (board.c, THE TIME BASE): STM_0 on MC_CGM MUX_1. g_timebase_src is MUX_1's
 * SELSTAT once STM_0 counts (2 FXOSC, the 16 MHz crystal; 0 FIRC, when FXOSC did not come up),
 * 0xFFFFFFFF until then; g_timebase_fault names the step of board_timebase_init() that did not
 * complete (board.c's TIMEBASE_FAULT_*), 0 when none, and g_timebase_fault_reg the register it
 * stopped on. g_core_khz is the core clock measured against STM_0 by board_timebase_init(): SysTick's
 * core cycles in 1 ms, 0 when STM_0 did not count. */
extern volatile uint32_t g_timebase_src;
extern volatile uint32_t g_timebase_fault;
extern volatile uint32_t g_timebase_fault_reg;
extern volatile uint32_t g_core_khz;

/* Which step of board_can_clock_pins_init() did not complete (board.c's CAN_FAULT_*), 0 when every
 * step did; g_can_fault_reg holds the register that stopped it. Any fault leaves FlexCAN0's gate
 * closed, so blob_can_open() then fails rather than run at a wrong bit time. */
extern volatile uint32_t g_can_fault;
extern volatile uint32_t g_can_fault_reg;

/* The boot snapshot, read over SWD (scripts/jlink.sh read <elf> <symbol>). reset.S writes the
 * first four before the C runtime starts; board_clock_init() writes the rest before it changes
 * anything they describe. 0xFFFFFFFF marks a register left unread: its block's clock gate was
 * closed, or (SWT_0's CR) the image ran on a core other than CM7_0. */
extern volatile uint32_t g_boot_des;        /* MC_RGM DES: destructive reset causes */
extern volatile uint32_t g_boot_fes;        /* MC_RGM FES: functional reset causes */
extern volatile uint32_t g_boot_frec;       /* MC_RGM FREC: functional reset escalation count */
extern volatile uint32_t g_boot_swt0_cr;    /* SWT_0 CR before reset.S disabled it */
extern volatile uint32_t g_boot_swt1_cr;    /* SWT_1 CR, if partition 2 left its gate open */
extern volatile uint32_t g_boot_swt2_cr;    /* SWT_2 CR, likewise */
extern volatile uint32_t g_boot_ncf_s0;     /* FCCU NCF_S0: latched non-critical faults */
extern volatile uint32_t g_boot_dcmrod4;    /* DCM_GPR DCMROD4 */
extern volatile uint32_t g_boot_dcmrof19;   /* DCM_GPR DCMROF19: bit 29 LOCKSTEP_EN */
extern volatile uint32_t g_boot_dcmrof20;   /* DCM_GPR DCMROF20: bit 0 POR_WDG_EN */
extern volatile uint32_t g_boot_mvfr0;      /* FPU MVFR0: 0x10110021, single precision */
extern volatile uint32_t g_boot_rwsc_before; /* FMU CTL.RWSC as found, before the clock switch */

#endif /* __ASSEMBLER__ */

#endif
