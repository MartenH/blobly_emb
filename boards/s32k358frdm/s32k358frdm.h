#ifndef BLOBLY_S32K358FRDM_H
#define BLOBLY_S32K358FRDM_H

/* What the FRDM-A-S32K358 board offers beyond boards/common/board.h. board.mk force-includes it
 * into every translation unit, assembly too: hence the guard, since the declarations are C. Kept
 * free of the NXP register headers, which only board.c includes. */
#ifndef __ASSEMBLER__

#include <stdint.h>

/* Set one of the two RGB LEDs: led 0 is D16 (PTG29 red, PTG30 green, PTG31 blue), led 1 is D22
 * (PTF21, PTF22, PTF23) ([UM] §12.1 Table 17). rgb bit 0 lights red, bit 1 green, bit 2 blue; the
 * LEDs are active high. Any other led number does nothing. CM7_0's image only. */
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

/* For an image whose timing is compiled in, called after board_clock_init() and
 * board_timebase_init(): a ThreadX image's tick is SysTick at board.mk's SYSTEM_CLOCK
 * (boards/common/tx_initialize_low_level.S) and its trace clock is STM_0 (trace_hooks.c,
 * TRACE_CLOCK_ADDR), which faults when read with its gate closed. Returns when the core is at
 * SYSTEM_CLOCK and STM_0 counts; otherwise lights D16 red and stops, where a debugger finds
 * g_clock_fault and g_timebase_fault. CM7_0's image only. */
void board_clock_require(void);

/* Which step of board_can_clock_pins_init() did not complete (board.c's CAN_FAULT_*), 0 when every
 * step did; g_can_fault_reg holds the register that stopped it. Any fault leaves
 * FlexCAN0..2's gates closed, so blob_can_open() then fails rather than run at a wrong bit time. */
extern volatile uint32_t g_can_fault;
extern volatile uint32_t g_can_fault_reg;

/* The second core (board.c, THE SECOND CORE), once per boot, after board_clock_init() and
 * board_timebase_init(), since CM7_2 takes both as it finds them. board_core2_open: opens what CM7_2 uses
 * and cannot open itself. board_core2_start: CM7_0 starts CM7_2 at the vector table at `vtor`, in CM7_2's
 * own image, unless it runs already. xcore_release.c calls both, and between them sets up what CM7_2 must
 * find in place. 1 when done; else 0: g_core2_fault names the step that did not complete and
 * g_core2_fault_reg holds the register it stopped on, or, from CORE2_FAULT_TABLE on, that register's
 * address. */
int board_core2_running(void);
int board_core2_open(void);
int board_core2_start(uint32_t vtor);
extern volatile uint32_t g_core2_fault;
extern volatile uint32_t g_core2_fault_reg;
enum {
	CORE2_FAULT_RUNNING = 1, /* CM7_2 was running already: left alone (reg: CORE4 STAT) */
	CORE2_FAULT_MU2 = 2,     /* a gate of MU_2 did not open (reg: PRTN0_COFB1_STAT) */
	CORE2_FAULT_UPDATE = 3,  /* PUPD.CCUPD never cleared (reg: CORE4 PUPD) */
	CORE2_FAULT_START = 4,   /* STAT.CCS never set (reg: CORE4 STAT) */
	/* the protection between the cores (xrdc.c), without which CM7_2 is not started: */
	CORE2_FAULT_CLOCK = 5,   /* its controller is not clocked (reg: PRTN1_COFB0_STAT) */
	CORE2_FAULT_TABLE = 6,   /* a word of its table, or its switch, does not hold what was written there */
	CORE2_FAULT_ROUTE = 7,   /* nor does the route of an interrupt */
	/* with CM7_2 started: */
	CORE2_FAULT_UNPROVEN = 8, /* it has not said yet that a read it may not do was refused */
	CORE2_FAULT_LOG = 9,      /* the controller's log does not name that read, or cannot be cleared: the
	                             protection stands, but a refused access no longer restarts the ECU */
};
/* 0, for the caller to return */
int board_core2_fault(uint32_t code, uint32_t reg);
/* 1 = the chip holds CM7_2 and DMA to their table (xrdc.c). board.mk: on, unless the node's
 * [target] core_protection says otherwise */
#ifndef BOARD_PROTECT_CORES
#define BOARD_PROTECT_CORES 0
#endif
/* What an image before this one locked, until the next reset, is not what this one needs: a restart of the
 * chip that leaves nothing as it was, RAM included (sys_reset.c). It returns where such a restart is what
 * started this image, which did not help then. CM7_0's. */
void board_unlock(void);
/* BOARD_SAT_CANS (board.mk): the CAN controllers CM7_2 drives, bit n for FlexCANn, 0 where it drives none.
 * CM7_0 clocks them, sets their pins and routes their interrupts, and each image's driver and glue serve
 * its own core's alone. */
#ifndef BOARD_SAT_CANS
#define BOARD_SAT_CANS 0
#endif
#if (BOARD_SAT_CANS & ~7) != 0
#error "BOARD_SAT_CANS: CM7_2 drives FlexCAN0..2 at most, the controllers the driver serves"
#endif
#ifdef BOARD_SATELLITE
#define BLOB_FLEXCAN_MINE BOARD_SAT_CANS
#else
#define BLOB_FLEXCAN_MINE (7 & ~BOARD_SAT_CANS)
#endif
/* where CM7_2's image puts its vector table: the start of its flash (threadx_cm7_2.ld asserts it) */
#define BOARD_SAT_VTOR 0x00480000u

/* In CM7_2's image (BOARD_SATELLITE, board.mk BOARD_DEFS_SAT) board_timebase_init() is this core's
 * whole board init, since the clocks and the time base are CM7_0's: its I-cache on, CM7_0's time
 * base taken as it runs (board_now_us() then reads it, on CM7_0's epoch) and g_cpu_mhz and
 * g_core_khz set for this core. A time base CM7_0 did not start reads as
 * TIMEBASE_FAULT_NOT_STARTED in g_timebase_fault. */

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
