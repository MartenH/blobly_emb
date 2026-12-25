/* FRDM-A-S32K358 board bring-up, CM7_0 (the lockstep pair checked by CM7_1): register-level, no
 * RTD. reset.S has already run: interrupts masked, SWT_0 disabled, SRAM and TCM ECC initialised,
 * VTOR set. This file raises the core from FIRC 48 MHz to 240 MHz, starts the STM_0 time base, drives
 * the two RGB LEDs, keeps the boot snapshot the bench reads over SWD and starts the second core.
 *
 * TWO CORES, ONE FILE. CM7_0 is the owner: it alone writes MC_ME, MC_CGM, the PLL and STM_0's
 * control register. CM7_2's image compiles this file with BOARD_SATELLITE (board.mk BOARD_DEFS_SAT),
 * which leaves out every function that does (the clock, the time base's start, CAN, the core start)
 * and gives it a board_timebase_init of its own, which takes the time base as it runs; the time
 * base's read, the LEDs and the doorbell are the same code on both (THE SECOND CORE, below).
 *
 * THE CLOCK (plan D5 (a)). FXOSC 16 MHz ([ACH] uart.mex:153) / RDIV 2 * MFI 120 = 960 MHz VCO, / ODIV2
 * 2 = 480 MHz, / PHI0 2 = 240 MHz: NXP's FRDM PLL settings with PHI0 /2 for their /3 ([ACH]
 * uart.mex:305-345), the VCO inside RTD's 1280 MHz ceiling ([HALC] Clock_Ip_Frequency.c:3987
 * CLOCK_IP_PLL_VCO_MAX_FREQ). In RTD's order: the gates; MUX_0 on FIRC; FXOSC; the PLL, programmed
 * while it is powered down and waited on until it locks; MUX_0's dividers under one DIV_TRIG; the
 * RAM wait states (PRAMC); the flash wait states, written from RAM; and only then the switch of
 * MUX_0 to PLL PHI0 ([HALC] Clock_Ip.c:740-870 and Clock_Ip_DistributePll; plan D5).
 *
 * A FAULT IS REPORTED, NOT HUNG ON. Unlike boards/h723, which hangs, a clock that does not come up
 * leaves the core running, the LED still blinks at its rate (the time base runs off the crystal,
 * not the core clock: THE TIME BASE below) and SWD reads why: g_clock_fault names the step
 * (CLOCK_FAULT_*) and g_clock_fault_reg holds the register it stopped on. Every wait is bounded.
 * g_cpu_mhz is set from where MUX_0 reports the core is (board_clock_init): FIRC's rate (firc_mhz(),
 * 48 as the board was found) on FIRC, where every fault but two leaves the core; 240 if the last switch faulted after landing on PLL PHI0 all the
 * same (CLOCK_FAULT_SWITCH). After CLOCK_FAULT_MUX_FIRC the core stays on a source a previous run
 * set up, at a rate this image does not know: g_cpu_mhz says 48, and g_clock_fault_reg holds
 * MUX_0_CSS, whose SELSTAT names the source. g_core_khz, measured against the time base, says what
 * the core runs at in every case. What a failed step had
 * already written is left: the dividers, FT_DIS and the higher RWSC are each safe on FIRC
 * (CORE_CLK still runs above AIPS_PLAT_CLK there, and more flash wait states than needed only slow
 * the fetch).
 *
 * Sources. [HAL] hal_nxp@76ba66a6 s32/drivers/s32k3/BaseNXP/header (BSD-3-Clause): every register
 * and field below comes from its names. [HALC] the same pin's s32/drivers/s32k3/Mcu/src/Clock_Ip*.c
 * (RTD 3.0.0's clock driver, BSD-3 there). [NX] NuttX arch/arm/src/s32k3xx (s32k3xx_clockconfig.c,
 * hardware/s32k3xx_fxosc.h). [ACH] NXP's FRDM-A-S32K358 examples (.mex clock exports). [UM] the
 * FRDM-A-S32K358 user manual. [ST0] docs/s32k358.md, "The factory state (step 0)" (the factory
 * program's register values). [Z] Zephyr's drivers/counter/counter_nxp_s32_sys_timer.c (the STM
 * driver, Apache-2.0, read for its sequence). [RTD] NXP RTD clock configurations in third-party copies
 * (proprietary, read for facts only). [HSE] NXP's S32K3 HSE training slides. [ARM] Cortex-M7 TRM /
 * ARMv7-M ARM. */
#include "S32K358.h"
/* hal_nxp's S32K358_COMMON.h states the core's features (:357-363) but not its revision: the part
 * reads CPUID 0x411FC272, r1p2 ([ST0]). */
#define __CM7_REV 0x0102U
#include "core_cm7.h"
#include <stddef.h>

/* Where MUX_0 reports the core is: 48 (FIRC at reset) until board_clock_init() has read MUX_0; then
 * 240 on the PLL PHI0 it set up, FIRC's rate (firc_mhz()) on FIRC, and 48 still elsewhere. */
volatile uint32_t g_cpu_mhz = 48u;
volatile uint32_t g_clock_fault;
volatile uint32_t g_clock_fault_reg;

/* FIRC's rate in MHz, from CONFIGURATION_GPR's FIRC_DIV_SEL, the post-divider the boot (HSE)
 * configures: 48 MHz divided by 2, 2, 16 or 1 for the field's values 0..3, as RTD reads it ([HALC]
 * Clock_Ip_Frequency.c:1647-1652, :1746-1751, for the derivatives that define
 * CLOCK_IP_FIRC_DIV_SEL_HSEb_CONFIG_REG_GPR). hal_nxp's S32K358 header has the field, and the bench
 * reads 3 (CONFIG_REG_GPR 0xA0000003). */
static uint32_t firc_mhz(void) {
	static const uint8_t div[4] = {2u, 2u, 16u, 1u};
	return 48u / div[(IP_CONFIGURATION_GPR->CONFIG_REG_GPR & CONFIGURATION_GPR_CONFIG_REG_GPR_FIRC_DIV_SEL_MASK) >>
	                 CONFIGURATION_GPR_CONFIG_REG_GPR_FIRC_DIV_SEL_SHIFT];
}

/* Which step of board_clock_init() did not complete. */
enum {
	CLOCK_FAULT_GATE = 1,         /* FXOSC's or the PLL's MC_ME gate never reported running */
	CLOCK_FAULT_MUX_FIRC = 2,     /* MUX_0 found off FIRC and did not switch back to it */
	CLOCK_FAULT_FXOSC = 3,        /* FXOSC never reported stable */
	CLOCK_FAULT_PLL_LOCK = 4,     /* the PLL never locked */
	CLOCK_FAULT_DIVIDER = 5,      /* a MUX_0 divider update never completed */
	CLOCK_FAULT_PRAMC1_GATED = 6, /* PRAMC_1's gate closed: its PRCR1 cannot be written */
	CLOCK_FAULT_SWITCH = 7,       /* the switch to PLL PHI0 did not report success (it may have landed) */
};

/* The boot snapshot (s32k358frdm.h). reset.S stores the first four before Reset_Handler copies
 * .data and zeroes .bss, so they live in .noinit, which neither touches (bare.ld). The rest start
 * as 0xFFFFFFFF, "not read", and board_clock_init() reads them first. CM7_0's alone: it has cleared
 * the reset causes before CM7_2 runs. */
#ifndef BOARD_SATELLITE
#if defined(BOARD_BOOT_IMAGE) || defined(BOARD_BEHIND_BOOT)
#include "bootmap.h"
/* where the boot manager's reset entry leaves the four words below for the application's
 * (reset.S, which cannot include bootmap.h): in flash, so it reads before any RAM is initialised */
const uint32_t board_boot_cause = BOOT_CAUSE_ADDR;
#include "xcore.h"
_Static_assert(BOOT_CAUSE_ADDR >= XCORE_OW_BASE + 0x1000u && BOOTCELL_INFO_ADDR + 8u <= XCORE_BASE + XCORE_SIZE,
               "bootmap.h's cells lie in SRAM_2 past what xcore.h lays out");
#endif
__attribute__((section(".noinit"))) volatile uint32_t g_boot_des;
__attribute__((section(".noinit"))) volatile uint32_t g_boot_fes;
__attribute__((section(".noinit"))) volatile uint32_t g_boot_frec;
__attribute__((section(".noinit"))) volatile uint32_t g_boot_swt0_cr;
volatile uint32_t g_boot_swt1_cr = 0xFFFFFFFFu;
volatile uint32_t g_boot_swt2_cr = 0xFFFFFFFFu;
volatile uint32_t g_boot_ncf_s0 = 0xFFFFFFFFu;
volatile uint32_t g_boot_dcmrod4 = 0xFFFFFFFFu;
volatile uint32_t g_boot_dcmrof19 = 0xFFFFFFFFu;
volatile uint32_t g_boot_dcmrof20 = 0xFFFFFFFFu;
volatile uint32_t g_boot_mvfr0 = 0xFFFFFFFFu;
volatile uint32_t g_boot_rwsc_before = 0xFFFFFFFFu;
#endif

/* Every wait polls a peripheral register at most this many times: well past any lock or switch
 * time, and still under a second at FIRC, so a fault is reported rather than hung on. */
#define WAIT_MAX 1000000u

/* MC_ME's update key ([HALC] Clock_Ip_Specific.c:479-481). */
#define MC_ME_KEY 0x5AF0u
#define MC_ME_INV_KEY 0xA50Fu

/* MUX_0 sources ([HALC] Clock_Ip_Data.c:2450, :2466): FIRC 0, PLL PHI0 8. [ST0] reads CSS
 * 0x08020007 under the factory program: SELSTAT 8, SWTRG 1. */
#define MUX0_SRC_FIRC 0u
#define MUX0_SRC_PLL_PHI0 8u
/* CSS.SWTRG after a switch that completed ([HALC] Clock_Ip_Specific.h:330). */
#define MUX0_SWTRG_OK 1u

/* Flash read wait states for 240 MHz: RTD 3.0.0's table gives 7 for 233 < CORE_CLK <= 250 MHz
 * ([HALC] Clock_Ip_Specific.c:381-418); the RM confirms it (R2). */
#define RWSC_240MHZ 7u

static uint32_t clock_fault(uint32_t code, uint32_t reg) {
	g_clock_fault_reg = reg;
	g_clock_fault = code;
	return 0u;
}

/* Polls until (*reg & mask) == want; 1 if it got there within WAIT_MAX reads. */
static int wait_bits(volatile const uint32_t *reg, uint32_t mask, uint32_t want) {
	for (uint32_t t = 0u; t < WAIT_MAX; t++) {
		if ((*reg & mask) == want) return 1;
	}
	return 0;
}

/* Opens (on) or closes the partition-1 clock gates in `mask` of one COFB set, skipped when they
 * already read so: CLKEN set or cleared, PCONF.PCE, PUPD.PCUD, the key, then a wait on STAT
 * ([HALC] Clock_Ip_Gate.c:136-213, RTD's sequence both ways, and Clock_Ip_Specific.c:198-285 for
 * the PLL and FXOSC gates; [HAL] S32K358_MC_ME.h:107-117). Never partition 2: PR 1 leaves it as
 * the boot left it. */
static int prtn1_gate(volatile uint32_t *clken, volatile const uint32_t *stat, uint32_t mask, int on) {
	uint32_t want = on ? mask : 0u;
	if ((*stat & mask) == want) return 1;
#ifdef BOARD_SATELLITE
	/* MC_ME is CM7_0's: it opens what CM7_2 uses before it starts it (board_core2_start) */
	(void)clken;
	return 0;
#else
	if (on) {
		*clken |= mask;
	} else {
		*clken &= ~mask;
	}
	IP_MC_ME->PRTN1_PCONF |= MC_ME_PRTN1_PCONF_PCE_MASK;
	IP_MC_ME->PRTN1_PUPD |= MC_ME_PRTN1_PUPD_PCUD_MASK;
	IP_MC_ME->CTL_KEY = MC_ME_KEY;
	IP_MC_ME->CTL_KEY = MC_ME_INV_KEY;
	return wait_bits(stat, mask, want);
#endif
}

static int prtn1_gate_on(volatile uint32_t *clken, volatile const uint32_t *stat, uint32_t mask) {
	return prtn1_gate(clken, stat, mask, 1);
}

#ifndef BOARD_SATELLITE
/* The boot snapshot's C half, read before board_clock_init() changes anything. A block whose gate
 * is closed is not read (a gated access faults): FCCU's gate has no CLKEN bit at all
 * ([HAL] S32K358_MC_ME.h: COFB3 CLKEN defines REQ96/102/104 only), and SWT_1 and SWT_2 sit in
 * partition 2, which PR 1 does not open ([ST0] found SWT_2's gate closed). */
static void boot_snapshot(void) {
	uint32_t prtn2 = IP_MC_ME->PRTN2_COFB0_STAT;
	if ((prtn2 & MC_ME_PRTN2_COFB0_STAT_BLOCK27_MASK) != 0u) g_boot_swt1_cr = IP_SWT_1->CR; /* [HALC] Clock_Ip_Data.c:1693 */
	if ((prtn2 & MC_ME_PRTN2_COFB0_STAT_BLOCK28_MASK) != 0u) g_boot_swt2_cr = IP_SWT_2->CR; /* :1696 */
	if ((IP_MC_ME->PRTN1_COFB3_STAT & MC_ME_PRTN1_COFB3_STAT_BLOCK97_MASK) != 0u) {          /* :1423 */
		g_boot_ncf_s0 = IP_FCCU->NCF_S[0];
	}
	/* DCM_GPR is read with no gate check: [ST0] read it under the factory program, and
	 * Clock_Ip_Data.c lists no gate for it (DCM_CLK is a MUX_0 divider output) */
	g_boot_dcmrod4 = IP_DCM_GPR->DCMROD4;
	g_boot_dcmrof19 = IP_DCM_GPR->DCMROF19;
	g_boot_dcmrof20 = IP_DCM_GPR->DCMROF20;
	g_boot_mvfr0 = SCB->MVFR0;
	g_boot_rwsc_before = (IP_FLASH->CTL & FLASH_CTL_RWSC_MASK) >> FLASH_CTL_RWSC_SHIFT;
}

/* Switches an MC_CGM mux to `src` unless it is already there: SWIP clear, SELCTL and CLK_SW
 * written, CSS.CLK_SW seen set, SWIP clear again, SWTRG reporting the switch done. That is the
 * sequence of the routines RTD switches the muxes with: Clock_Ip_SetCgmXCscCssClkswSwip for MUX_1
 * ([HALC] Clock_Ip_Selector.c:172-276), and for MUX_0 Clock_Ip_SetCgmXCscCssClkswRampupRampdownSwip
 * (Clock_Ip_Data.c:1063 gives SCS_CLK the PCFS callback, :968; Clock_Ip_Selector.c:304-395), but
 * for one bit pair: RTD sets RAMPUP and RAMPDOWN in the same write as CLK_SW, asking for a
 * progressive frequency switch (PCFS). This writes CLK_SW alone, as NuttX does ([NX]
 * s32k3xx_clockconfig.c:716-724), so the 48 to 240 MHz switch is one step. No PCFS register is
 * configured here, nor in NXP's own S32K358 UART example, which leaves PCFS_8 outside the clock
 * driver's control (an earlier copy of [ACH]'s uart .mex, McuCgm0PcfsConfig), and what the ramp
 * bits do with those registers at their reset values is the RM's (R2).
 *
 * The muxes differ only in SELCTL's and SELSTAT's width (sel_mask: MUX_0 4 bits, MUX_1 5); the
 * other bits sit where MUX_0's names put them ([HAL] S32K358_MC_CGM.h:226-286, :421-466). */
_Static_assert(MC_CGM_MUX_1_CSS_SWIP_MASK == MC_CGM_MUX_0_CSS_SWIP_MASK &&
                   MC_CGM_MUX_1_CSS_CLK_SW_MASK == MC_CGM_MUX_0_CSS_CLK_SW_MASK &&
                   MC_CGM_MUX_1_CSC_CLK_SW_MASK == MC_CGM_MUX_0_CSC_CLK_SW_MASK &&
                   MC_CGM_MUX_1_CSS_SWTRG_MASK == MC_CGM_MUX_0_CSS_SWTRG_MASK &&
                   MC_CGM_MUX_1_CSC_SELCTL_SHIFT == MC_CGM_MUX_0_CSS_SELSTAT_SHIFT &&
                   MC_CGM_MUX_1_CSS_SELSTAT_SHIFT == MC_CGM_MUX_0_CSS_SELSTAT_SHIFT &&
                   MC_CGM_MUX_1_CSC_SELCTL_MASK == MC_CGM_MUX_1_CSS_SELSTAT_MASK &&
                   MC_CGM_MUX_0_CSC_SELCTL_SHIFT == MC_CGM_MUX_0_CSS_SELSTAT_SHIFT &&
                   MC_CGM_MUX_0_CSC_SELCTL_MASK == MC_CGM_MUX_0_CSS_SELSTAT_MASK,
               "MC_CGM MUX_1's CSC/CSS bits are not where MUX_0's are");
static int mux_switch(volatile uint32_t *csc, volatile const uint32_t *css, uint32_t sel_mask, uint32_t src) {
	if (((*css & sel_mask) >> MC_CGM_MUX_0_CSS_SELSTAT_SHIFT) == src) return 1;
	if (!wait_bits(css, MC_CGM_MUX_0_CSS_SWIP_MASK, 0u)) return 0;
	*csc = (*csc & ~sel_mask) | ((src << MC_CGM_MUX_0_CSS_SELSTAT_SHIFT) & sel_mask) | MC_CGM_MUX_0_CSC_CLK_SW_MASK;
	if (!wait_bits(css, MC_CGM_MUX_0_CSS_CLK_SW_MASK, MC_CGM_MUX_0_CSS_CLK_SW_MASK)) return 0;
	if (!wait_bits(css, MC_CGM_MUX_0_CSS_SWIP_MASK, 0u)) return 0;
	return ((*css & MC_CGM_MUX_0_CSS_SWTRG_MASK) >> MC_CGM_MUX_0_CSS_SWTRG_SHIFT) == MUX0_SWTRG_OK;
}

static int mux0_switch(uint32_t src) {
	return mux_switch(&IP_MC_CGM->MUX_0_CSC, &IP_MC_CGM->MUX_0_CSS, MC_CGM_MUX_0_CSS_SELSTAT_MASK, src);
}

/* One MUX_0 divider to /div, applied at the next DIV_TRIG ([HALC] Clock_Ip_Divider.c:136-228):
 * DIV written with DE kept, DIV_UPD_STAT waited clear, DE set. Every DC_n has DIV from bit 16
 * (3 bits, DC_2 4) and DE at bit 31 ([HAL] S32K358_MC_CGM.h:294-384), hence DC_0's names. */
static int mux0_div(volatile uint32_t *dc, uint32_t div_mask, uint32_t div) {
	*dc = (*dc & ~div_mask) | (((div - 1u) << MC_CGM_MUX_0_DC_0_DIV_SHIFT) & div_mask);
	if (!wait_bits(&IP_MC_CGM->MUX_0_DIV_UPD_STAT, MC_CGM_MUX_0_DIV_UPD_STAT_DIV_STAT_MASK, 0u)) return 0;
	*dc |= MC_CGM_MUX_0_DC_0_DE_MASK;
	return 1;
}

/* MUX_0's dividers for 240 MHz, all taken together at one trigger ([HALC]
 * Clock_Ip_DividerTrigger.c:125-190: TCTL set, then DIV_TRIG written and DIV_UPD_STAT waited
 * clear; RTD writes TRIGGER 1, its 0xFFFFFFFF masked by the TCTL macro, Clock_Ip_Specific.h:300/340,
 * as NuttX does).
 *
 * The set is RTD's own 240 MHz configuration for the S32K358, every divider in it locked: /1, /2,
 * /4, /2, /4, /4, /1, so CORE 240, AIPS_PLAT 120, AIPS_SLOW 60, HSE 120, DCM 60, LBIST 60 and
 * QSPI_MEM 240 MHz ([RTD] the Clock tool settings of an S32K358 project at 240 MHz:
 * MC_CGM_MUX_0_DIV0..6 and its AIPS_PLAT_CLK, AIPS_SLOW_CLK, HSE_CLK, DCM_CLK, LBIST_CLK and
 * QSPI_MEM_CLK outputs). It keeps the ratios of NXP's 160 MHz set, the same seven dividers ([ACH]
 * uart.mex:311-324, and [ST0] reads it under the factory program), and no NXP configuration
 * seen uses others. That matters beyond the bus limits: NXP says HSE works only when CORE_CLK,
 * HSE_CLK, AIPS_SLOW_CLK and AIPS_PLAT_CLK follow one of the RM's clock options, "otherwise the
 * HSE may not operate properly, or even HSE FW will be erased" ([HSE] NXP's S32K3 HSE training,
 * "Note - clock configuration"). Each maximum at 240 MHz is still the RM's to confirm (R2). A
 * peripheral clocked from AIPS_PLAT_CLK or AIPS_SLOW_CLK (FlexCAN, LPUART) sees 120 or 60 MHz.
 * Which DC_n feeds which clock: [HALC] Clock_Ip_Data.c:1064-1073. */
static int mux0_dividers_240(void) {
	MC_CGM_Type *const cgm = IP_MC_CGM;
	cgm->MUX_0_DIV_TRIG_CTRL = MC_CGM_MUX_0_DIV_TRIG_CTRL_TCTL_MASK;
	if (!mux0_div(&cgm->MUX_0_DC_0, MC_CGM_MUX_0_DC_0_DIV_MASK, 1u) || /* CORE_CLK      240 */
	    !mux0_div(&cgm->MUX_0_DC_1, MC_CGM_MUX_0_DC_1_DIV_MASK, 2u) || /* AIPS_PLAT_CLK 120 */
	    !mux0_div(&cgm->MUX_0_DC_2, MC_CGM_MUX_0_DC_2_DIV_MASK, 4u) || /* AIPS_SLOW_CLK  60 */
	    !mux0_div(&cgm->MUX_0_DC_3, MC_CGM_MUX_0_DC_3_DIV_MASK, 2u) || /* HSE_CLK       120 */
	    !mux0_div(&cgm->MUX_0_DC_4, MC_CGM_MUX_0_DC_4_DIV_MASK, 4u) || /* DCM_CLK        60 */
	    !mux0_div(&cgm->MUX_0_DC_5, MC_CGM_MUX_0_DC_5_DIV_MASK, 4u) || /* LBIST_CLK      60 */
	    !mux0_div(&cgm->MUX_0_DC_6, MC_CGM_MUX_0_DC_6_DIV_MASK, 1u)) { /* QSPI_MEM_CLK  240 */
		return 0;
	}
	cgm->MUX_0_DIV_TRIG = MC_CGM_MUX_0_DIV_TRIG_TRIGGER(1u);
	return wait_bits(&cgm->MUX_0_DIV_UPD_STAT, MC_CGM_MUX_0_DIV_UPD_STAT_DIV_STAT_MASK, 0u);
}

/* FXOSC on for the board's 16 MHz crystal, unless it already runs stable: crystal mode (OSC_BYP
 * clear), the amplitude comparator on so OSC_STAT can report, GM_SEL 0.7016x and EOCV 157 as NuttX
 * sets them ([NX] s32k3xx_clockconfig.c:610-611; the field codes [NX] hardware/s32k3xx_fxosc.h:69;
 * the sequence [HALC] Clock_Ip_ExtOsc.c:173-260). Whether those suit this board's crystal is R2's. */
static int fxosc_start(void) {
	if ((IP_FXOSC->STAT & FXOSC_STAT_OSC_STAT_MASK) != 0u) return 1;
	IP_FXOSC->CTRL = FXOSC_CTRL_OSCON_MASK | FXOSC_CTRL_GM_SEL(12u) | FXOSC_CTRL_EOCV(157u) | FXOSC_CTRL_COMP_EN_MASK;
	return wait_bits(&IP_FXOSC->STAT, FXOSC_STAT_OSC_STAT_MASK, FXOSC_STAT_OSC_STAT_MASK);
}

/* The core PLL's output dividers, PHI0 and PHI1 ([HALC] Clock_Ip_Data.c:855
 * CLOCK_IP_PLL_DIVIDER_COUNT 2U, the count RTD gives IP_PLL at :3409-3411). [HAL]'s
 * PLL_PLLODIV_COUNT is 3 because one PLL_Type serves IP_PLL and IP_PLL_AUX (S32K358_PLL.h:72,
 * :92-98), and only PLL_AUX has a third: PLLODIV[2] of the core PLL is no register of it. */
#define PLL_CORE_ODIV_COUNT 2u

/* The PLL to 480 MHz post-divider, PHI0 240 MHz, as RTD programs it: output dividers disabled and
 * the PLL powered down ([HALC] Clock_Ip_Pll.c:161-182, looping over the instance's own divider
 * count); ODIV2 and PHI0 set while it is down (Clock_Ip_Divider.c:229-285, which hold the field
 * encodings: ODIV2 the divisor itself, PLLODIV DIV the divisor - 1); RDIV and MFI, no fraction, no
 * modulation, ULKCTL 0 for a bypassed modulation, and the power-down cleared
 * (Clock_Ip_Pll.c:184-228); then a wait for LOCK (:230-262). */
static int pll_start_240(void) {
	PLL_Type *const pll = IP_PLL;
	for (uint32_t i = 0u; i < PLL_CORE_ODIV_COUNT; i++) {
		pll->PLLODIV[i] &= ~PLL_PLLODIV_DE_MASK;
	}
	pll->PLLCR |= PLL_PLLCR_PLLPD_MASK;
	pll->PLLDV = (pll->PLLDV & ~PLL_PLLDV_ODIV2_MASK) | PLL_PLLDV_ODIV2(2u);
	pll->PLLODIV[0] = (pll->PLLODIV[0] & ~PLL_PLLODIV_DIV_MASK) | PLL_PLLODIV_DE_MASK | PLL_PLLODIV_DIV(1u);
	pll->PLLDV = (pll->PLLDV & ~(PLL_PLLDV_RDIV_MASK | PLL_PLLDV_MFI_MASK)) | PLL_PLLDV_RDIV(2u) | PLL_PLLDV_MFI(120u);
	pll->PLLFD &= ~(PLL_PLLFD_MFN_MASK | PLL_PLLFD_SDMEN_MASK);
	pll->PLLFM = PLL_PLLFM_SSCGBYP_MASK;
	pll->PLLCAL2 = PLL_PLLCAL2_ULKCTL(0u);
	pll->PLLCR &= ~PLL_PLLCR_PLLPD_MASK;
	return wait_bits(&pll->PLLSR, PLL_PLLSR_LOCK_MASK, PLL_PLLSR_LOCK_MASK);
}

/* RAM wait states for CORE_CLK above AIPS_PLAT_CLK (240 > 120 MHz): flow-through off and read
 * bursts optimised, on PRAMC_0 and PRAMC_1 as RTD does ([HALC] Clock_Ip_Specific.c:683-730).
 * PRAMC_2 is left as the boot left it: RTD's routine does not touch it ([ST0]: FT_DIS 0 under the
 * factory program at 160 MHz); whether 240 MHz needs it is R2's. */
static void pramc_ws_on(void) {
	IP_PRAMC_0->PRCR1 = (IP_PRAMC_0->PRCR1 | PRAMC_PRCR1_FT_DIS_MASK) & ~PRAMC_PRCR1_P0_BO_DIS_MASK;
	IP_PRAMC_1->PRCR1 = (IP_PRAMC_1->PRCR1 | PRAMC_PRCR1_FT_DIS_MASK) & ~PRAMC_PRCR1_P0_BO_DIS_MASK;
}

/* Flash read wait states. Run from RAM, never from the flash whose timing it changes: bare.ld's
 * .ramfunc, which Reset_Handler copies to SRAM with .data; long_call reaches it from flash. RWSL
 * cleared to unlock RWSC, then the new value, after DSB/ISB, as RTD does ([HALC]
 * Clock_Ip_Specific.c:421-434); the closing DSB/ISB make the write complete before the return
 * fetches from flash again. */
__attribute__((section(".ramfunc"), noinline, long_call)) static void flash_set_rwsc(uint32_t rwsc) {
	uint32_t v = IP_FLASH->CTL;
	v &= ~(FLASH_CTL_RWSL_MASK | FLASH_CTL_RWSC_MASK);
	v |= FLASH_CTL_RWSC(rwsc);
	__asm__ volatile("dsb\n\tisb" ::: "memory");
	IP_FLASH->CTL &= ~FLASH_CTL_RWSL_MASK;
	IP_FLASH->CTL = v;
	__asm__ volatile("dsb\n\tisb" ::: "memory");
}

/* The clock tree to 240 MHz. 0 with g_clock_fault set when a step before the final switch does
 * not complete; 1 once the PLL, the dividers and the wait states are set for 240 MHz and the
 * switch to PLL PHI0 was asked for, with g_clock_fault set if the switch did not report success. */
static uint32_t clock_to_pll_240(void) {
	MC_ME_Type *const me = IP_MC_ME;
	if (!prtn1_gate_on(&me->PRTN1_COFB1_CLKEN, &me->PRTN1_COFB1_STAT,
	                   MC_ME_PRTN1_COFB1_CLKEN_REQ53_MASK | MC_ME_PRTN1_COFB1_CLKEN_REQ56_MASK)) {
		return clock_fault(CLOCK_FAULT_GATE, me->PRTN1_COFB1_STAT); /* REQ53 FXOSC, REQ56 PLL */
	}
	if (!mux0_switch(MUX0_SRC_FIRC)) return clock_fault(CLOCK_FAULT_MUX_FIRC, IP_MC_CGM->MUX_0_CSS);
	if (!fxosc_start()) return clock_fault(CLOCK_FAULT_FXOSC, IP_FXOSC->STAT);
	if (!pll_start_240()) return clock_fault(CLOCK_FAULT_PLL_LOCK, IP_PLL->PLLSR);
	if (!mux0_dividers_240()) return clock_fault(CLOCK_FAULT_DIVIDER, IP_MC_CGM->MUX_0_DIV_UPD_STAT);
	/* PRAMC_1 sits in partition 2 ([HALC] Clock_Ip_Data.c:1593), which PR 1 does not open */
	if ((me->PRTN2_COFB0_STAT & MC_ME_PRTN2_COFB0_STAT_BLOCK25_MASK) == 0u) {
		return clock_fault(CLOCK_FAULT_PRAMC1_GATED, me->PRTN2_COFB0_STAT);
	}
	pramc_ws_on();
	flash_set_rwsc(RWSC_240MHZ);
	if (!mux0_switch(MUX0_SRC_PLL_PHI0)) (void)clock_fault(CLOCK_FAULT_SWITCH, IP_MC_CGM->MUX_0_CSS);
	return 1u;
}

/* board_clock_init: the snapshot, the clock tree to 240 MHz (or FIRC on a fault, see above), the
 * I-cache on. D-cache stays off until the safety plan decides it (plan D11); mpu_start() is the MPU's.
 *
 * g_cpu_mhz follows where MUX_0 reports it is, not whether every step reported success: a switch
 * whose SWTRG did not read "succeeded" may still have landed on PLL PHI0 (RTD reports that case
 * as an error and does not switch back, [HALC] Clock_Ip_Selector.c:350-358), and then the core
 * runs at 240 MHz whatever g_clock_fault says.
 *
 * With the clock up and no fault, the functional reset count starts again: MC_RGM counts each
 * functional reset in FREC (a tester's ECUReset is one, diag_board.c) and escalates to a
 * destructive reset at the threshold FRET, and a write to FRET clears FREC (both measured,
 * docs/s32k358.md). FRET is written back as found. So resets escalate only when no boot between
 * them got this far, and g_boot_frec, read before this, is 1 after a counted reset and never more.
 * After a clock fault the count is left to run. */
void board_clock_init(void) {
	boot_snapshot();
	uint32_t pll_ours = clock_to_pll_240();
	uint32_t src = (IP_MC_CGM->MUX_0_CSS & MC_CGM_MUX_0_CSS_SELSTAT_MASK) >> MC_CGM_MUX_0_CSS_SELSTAT_SHIFT;
	if (pll_ours && src == MUX0_SRC_PLL_PHI0) {
		g_cpu_mhz = 240u;
	} else if (src == MUX0_SRC_FIRC) {
		g_cpu_mhz = firc_mhz();
	}
	SCB_EnableICache();
	if (g_clock_fault == 0u) IP_MC_RGM->FRET = IP_MC_RGM->FRET;
}
#endif /* !BOARD_SATELLITE */

/* THE TIME BASE. Not the DWT: J-Link writes DEMCR 0 when a session ends, so TRCENA is clear, the
 * DWT stops and its registers read 0 to the image until the next connect enables it again; CYCCNT
 * counts only while a probe is attached (docs/s32k358.md, "What a connect does to the chip"). STM_0
 * is no debug component: a 32-bit up-counter in partition 1, clocked from MC_CGM MUX_1 and gated by
 * MC_ME PRTN1 COFB0 REQ29 ([HALC] Clock_Ip_Data.c:1662-1663, :4225; Clock_Ip_Frequency.c:3640-3651;
 * [HAL] S32K358_STM.h:72-142). That MUX_1 offers FIRC, FXOSC and AIPS_PLAT_CLK is from NXP's
 * driver for the MCX E31B, a sibling part (MCUXpresso SDK fsl_clock.h:549-552), until the RM says
 * it of this one (R2); the selector codes are RTD's, FIRC 0 and FXOSC 2 ([HALC]
 * Clock_Ip_Data.c:2450, :2454), and NXP's FRDM examples report STMA_CLK at 48 MHz, FIRC ([ACH]
 * uart.mex:291). This puts MUX_1 on FXOSC, the board's 16 MHz crystal, so the count depends on
 * neither the PLL nor the core clock and stays right on every clock-fault path, and on FIRC when
 * FXOSC did not come up (its gate closed, or not stable), if FIRC runs at 48 MHz (firc_mhz()): no prescaler makes STM_MHZ of 24 or
 * 3, so then the time base does not start (TIMEBASE_FAULT_FIRC_RATE). That fallback has never run.
 * The STM's prescaler divides by CPS + 1 ([Z] counter_nxp_s32_sys_timer.c:320) to one rate either
 * way, STM_MHZ: a 62.5 ns tick, wrapping every 268 s. FRZ set: the count stops while a core is
 * halted in debug, as CYCCNT does on the H7 boards; an attach does not halt the core. Either core's
 * halt stops it, for both: DCM_GPR's STM0_DBG_DIS bits (DCMRWD6 for CM7_0, DCMRWD12 for CM7_2) are
 * cleared here, as they read after reset, so the two cores keep one clock and neither sees the
 * other time out while a debugger holds it.
 *
 * A time base that does not start is reported, not hung on: g_timebase_fault names the step and
 * g_timebase_fault_reg the register it stopped on, and board_now_us() then reads 0 forever, since
 * a read of STM_0 with its gate closed faults.
 *
 * One core starts it: starting STM_0 zeroes the count every core reads. That is CM7_0
 * (its board_timebase_init); CM7_2 reads the same counter and never writes it (its own). Each
 * core extends the count to 64 bits on its own, from 0: CM7_2 is started within one wrap of the
 * count's start, so its first read takes in everything since then and the two cores' board_now_us()
 * share an epoch. */
#define MUX1_SRC_FIRC 0u
#define MUX1_SRC_FXOSC 2u
#define STM_MHZ 16u                     /* the tick; a power of two, so board_now_us() shifts */
/* board.mk states the same counter and rate for the trace recorder's clock */
_Static_assert(TRACE_CLOCK_MHZ == STM_MHZ && TRACE_CLOCK_ADDR == IP_STM_0_BASE + offsetof(STM_Type, CNT),
               "board.mk's TRACE_CLOCK_* must name STM_0's count at STM_MHZ");
#define STM_CPS_FXOSC (16u / STM_MHZ - 1u) /* 0 */
#define STM_CPS_FIRC (48u / STM_MHZ - 1u)  /* 2 */

/* Which step of board_timebase_init() did not complete. */
enum {
	TIMEBASE_FAULT_DIVIDER = 1, /* MUX_1's divider update never completed */
	TIMEBASE_FAULT_MUX = 2,     /* MUX_1 did not switch to FXOSC or FIRC */
	TIMEBASE_FAULT_GATE = 3,    /* STM_0's MC_ME gate never reported running */
	TIMEBASE_FAULT_FIRC_RATE = 4, /* FIRC needed (FXOSC down, or MUX_1 would not take it) and not at
	                                 48 MHz (reg: CONFIG_REG_GPR) */
	TIMEBASE_FAULT_NOT_STARTED = 5, /* CM7_2: STM_0's gate is closed (reg: PRTN1_COFB0_STAT) or CM7_0
	                                   has not started it (reg: STM_0 CR) */
};

volatile uint32_t g_timebase_fault;
volatile uint32_t g_timebase_fault_reg;
/* MUX_1's SELSTAT once STM_0 counts: 2 FXOSC, 0 FIRC; 0xFFFFFFFF until then. */
volatile uint32_t g_timebase_src = 0xFFFFFFFFu;
/* The core clock in kHz, measured against the time base by board_timebase_init(); 0 until then. */
volatile uint32_t g_core_khz;
/* 1 once STM_0 counts: board_now_us() reads it only then. */
static volatile uint32_t stm_on;

static uint32_t timebase_fault(uint32_t code, uint32_t reg) {
	g_timebase_fault_reg = reg;
	g_timebase_fault = code;
	return 0u;
}

#ifndef BOARD_SATELLITE
/* MUX_1's divider to /1: DIV is one bit ([HAL] S32K358_MC_CGM.h:472-480), written, its update
 * waited on, then DE set ([HALC] Clock_Ip_Divider.c:161-200). */
static int mux1_div1(void) {
	MC_CGM_Type *const cgm = IP_MC_CGM;
	cgm->MUX_1_DC_0 &= ~MC_CGM_MUX_1_DC_0_DIV_MASK;
	if (!wait_bits(&cgm->MUX_1_DIV_UPD_STAT, MC_CGM_MUX_1_DIV_UPD_STAT_DIV_STAT_MASK, 0u)) return 0;
	cgm->MUX_1_DC_0 |= MC_CGM_MUX_1_DC_0_DE_MASK;
	return 1;
}

static int mux1_switch(uint32_t src) {
	return mux_switch(&IP_MC_CGM->MUX_1_CSC, &IP_MC_CGM->MUX_1_CSS, MC_CGM_MUX_1_CSS_SELSTAT_MASK, src);
}

/* STM_0 counting at STM_MHZ from 0: MUX_1 in RTD's order, divider, selector, gate ([HALC]
 * Clock_Ip.c:785-790, 858-866, 874-878); then the timer stopped, its channels off and their flags
 * cleared, CNT zeroed, CPS and FRZ written and TEN last, as Zephyr starts it ([Z]:336-356). */
static uint32_t stm_start(void) {
	MC_CGM_Type *const cgm = IP_MC_CGM;
	/* FXOSC's gate first: board_clock_init() may have stopped on it (CLOCK_FAULT_GATE), and a
	 * gated read faults */
	uint32_t on_fxosc = (IP_MC_ME->PRTN1_COFB1_STAT & MC_ME_PRTN1_COFB1_STAT_BLOCK53_MASK) != 0u &&
	                    (IP_FXOSC->STAT & FXOSC_STAT_OSC_STAT_MASK) != 0u;
	if (!mux1_div1()) return timebase_fault(TIMEBASE_FAULT_DIVIDER, cgm->MUX_1_DIV_UPD_STAT);
	if (!on_fxosc || !mux1_switch(MUX1_SRC_FXOSC)) {
		if (firc_mhz() != 48u) return timebase_fault(TIMEBASE_FAULT_FIRC_RATE, IP_CONFIGURATION_GPR->CONFIG_REG_GPR);
		if (!mux1_switch(MUX1_SRC_FIRC)) return timebase_fault(TIMEBASE_FAULT_MUX, cgm->MUX_1_CSS);
		on_fxosc = 0u;
	}
	if (!prtn1_gate_on(&IP_MC_ME->PRTN1_COFB0_CLKEN, &IP_MC_ME->PRTN1_COFB0_STAT, MC_ME_PRTN1_COFB0_CLKEN_REQ29_MASK)) {
		return timebase_fault(TIMEBASE_FAULT_GATE, IP_MC_ME->PRTN1_COFB0_STAT);
	}
	STM_Type *const stm = IP_STM_0;
	stm->CR = 0u;
	for (uint32_t i = 0u; i < STM_CHANNEL_COUNT; i++) {
		stm->CHANNEL[i].CCR = 0u;
		stm->CHANNEL[i].CIR = STM_CIR_CIF_MASK; /* write 1 to clear */
	}
	stm->CNT = 0u;
	IP_DCM_GPR->DCMRWD6 &= ~DCM_GPR_DCMRWD6_STM0_DBG_DIS_CM7_0_MASK;
	IP_DCM_GPR->DCMRWD12 &= ~DCM_GPR_DCMRWD12_STM0_DBG_DIS_CM7_2_MASK;
	stm->CR = STM_CR_CPS(on_fxosc ? STM_CPS_FXOSC : STM_CPS_FIRC) | STM_CR_FRZ_MASK;
	stm->CR |= STM_CR_TEN_MASK;
	g_timebase_src = (cgm->MUX_1_CSS & MC_CGM_MUX_1_CSS_SELSTAT_MASK) >> MC_CGM_MUX_1_CSS_SELSTAT_SHIFT;
	stm_on = 1u;
	return 1u;
}
#endif /* !BOARD_SATELLITE */

/* The core clock against STM_0: SysTick, a core peripheral the probe leaves alone, counts core
 * cycles ([ARM] CLKSOURCE 1) from one STM_0 edge until CORE_KHZ_WINDOW ticks (1 ms) later, with
 * interrupts masked; 24 bits hold 1 ms of cycles up to 16 GHz. Both waits are bounded like every
 * other: a count that does not move leaves g_core_khz 0. Only a SysTick found off is borrowed, and
 * it is left off again: one already running is an OS tick (ThreadX's), so g_core_khz stays 0. */
#define CORE_KHZ_WINDOW (STM_MHZ * 1000u)
static void core_khz_measure(void) {
	if ((SysTick->CTRL & SysTick_CTRL_ENABLE_Msk) != 0u) return;
	uint32_t prim;
	__asm__ volatile("mrs %0, primask; cpsid i" : "=r"(prim) : : "memory");
	SysTick->LOAD = SysTick_LOAD_RELOAD_Msk;
	SysTick->VAL = 0u;
	SysTick->CTRL = SysTick_CTRL_CLKSOURCE_Msk | SysTick_CTRL_ENABLE_Msk;
	volatile const uint32_t *const cnt = &IP_STM_0->CNT;
	uint32_t t0 = *cnt, t = t0, n = 0u;
	while (t == t0 && ++n < WAIT_MAX) t = *cnt; /* an edge, so both ends are read just after one */
	uint32_t c0 = SysTick->VAL;
	while ((uint32_t)(*cnt - t) < CORE_KHZ_WINDOW && ++n < WAIT_MAX) {
	}
	uint32_t c1 = SysTick->VAL;
	SysTick->CTRL = 0u;
	__asm__ volatile("msr primask, %0" : : "r"(prim) : "memory");
	if (n < WAIT_MAX) g_core_khz = (c0 - c1) & SysTick_LOAD_RELOAD_Msk; /* SysTick counts down */
}

#ifndef BOARD_SATELLITE
/* board_timebase_init: STM_0 from 0, then the core clock measured against it. Call once, on CM7_0,
 * after board_clock_init(), which starts FXOSC (on FIRC if it could not). */
void board_timebase_init(void) {
	if (stm_start()) core_khz_measure();
}

/* board_clock_require (s32k358frdm.h): stops here, D16 steady red, unless the core is at the
 * clock board.mk states (SYSTEM_CLOCK) and STM_0 counts. */
void board_clock_require(void) {
	if (g_cpu_mhz * 1000000u == SYSTEM_CLOCK && stm_on != 0u) return;
	board_led_set(0, 1);
	for (;;) {
	}
}
#else
/* board_timebase_init, CM7_2's (s32k358frdm.h): what CM7_2 sets up for itself, and nothing a second core shares.
 * g_cpu_mhz from where MUX_0 reports CORE_CLK is (one clock for every core); the I-cache on, each
 * core's own (plan D11: D-cache off); then the time base CM7_0 started is taken as found,
 * and this core measured against it. */
void board_timebase_init(void) {
	uint32_t src = (IP_MC_CGM->MUX_0_CSS & MC_CGM_MUX_0_CSS_SELSTAT_MASK) >> MC_CGM_MUX_0_CSS_SELSTAT_SHIFT;
	if (src == MUX0_SRC_PLL_PHI0) g_cpu_mhz = 240u;
	else if (src == MUX0_SRC_FIRC) g_cpu_mhz = firc_mhz();
	SCB_EnableICache();
	if ((IP_MC_ME->PRTN1_COFB0_STAT & MC_ME_PRTN1_COFB0_STAT_BLOCK29_MASK) == 0u) {
		timebase_fault(TIMEBASE_FAULT_NOT_STARTED, IP_MC_ME->PRTN1_COFB0_STAT);
		return;
	}
	if ((IP_STM_0->CR & STM_CR_TEN_MASK) == 0u) {
		timebase_fault(TIMEBASE_FAULT_NOT_STARTED, IP_STM_0->CR);
		return;
	}
	g_timebase_src = (IP_MC_CGM->MUX_1_CSS & MC_CGM_MUX_1_CSS_SELSTAT_MASK) >> MC_CGM_MUX_1_CSS_SELSTAT_SHIFT;
	stm_on = 1u;
	core_khz_measure();
}
#endif

/* board_now_us: monotonic microseconds since board_timebase_init(), 0 if the time base did not
 * start. The 32-bit STM_0 count is extended to 64 bits by modular deltas, so it must be read at
 * least once per wrap (268 s). PRIMASK guard: threads + ISRs call this. */
uint64_t board_now_us(void) {
	static uint32_t last = 0u;
	static uint64_t ticks = 0u;
	uint32_t prim;
	__asm__ volatile("mrs %0, primask; cpsid i" : "=r"(prim) : : "memory");
	if (stm_on) {
		uint32_t now = IP_STM_0->CNT;
		ticks += (uint32_t)(now - last);
		last = now;
	}
	uint64_t r = ticks / STM_MHZ;
	__asm__ volatile("msr primask, %0" : : "r"(prim) : "memory");
	return r;
}

/* The LED pads as SIUL2 indices, port * 32 + pin (PTF = 5, PTG = 6): D16 = PTG29/30/31, D22 =
 * PTF21/22/23, red, green, blue ([UM] §12.1 Table 17; [ACH] multicore blinky .mex:59-88). */
static const uint8_t led_pad[2][3] = {
	{6u * 32u + 29u, 6u * 32u + 30u, 6u * 32u + 31u},
	{5u * 32u + 21u, 5u * 32u + 22u, 5u * 32u + 23u},
};

/* Pad n's output byte: GPDO registers are bytes, four to a word in reverse order from GPDO3 at
 * 0x1300 ([HAL] S32K358_SIUL2.h:112, and :333: GPDO221 at 0x13DE), the value in bit 0. */
static volatile uint8_t *gpdo(uint32_t n) {
	return (volatile uint8_t *)&IP_SIUL2->GPDO3 + (n & ~3u) + (3u - (n & 3u));
}

/* board_led_set (s32k358frdm.h). The pad's level is written before its output buffer is enabled,
 * so it never drives the old level; MSCR = OBE alone is GPIO (SSS 0) output, input buffer off
 * ([HAL] S32K358_SIUL2.h:108, :2482). Nothing happens if SIUL2's gate does not open
 * (COFB1 REQ42, [HALC] Clock_Ip_Data.c:1642). */
void board_led_set(int led, int rgb) {
	if (led < 0 || led > 1) return;
	if (!prtn1_gate_on(&IP_MC_ME->PRTN1_COFB1_CLKEN, &IP_MC_ME->PRTN1_COFB1_STAT, MC_ME_PRTN1_COFB1_CLKEN_REQ42_MASK)) return;
	for (uint32_t c = 0u; c < 3u; c++) {
		uint32_t n = led_pad[led][c];
		*gpdo(n) = (uint8_t)(((uint32_t)rgb >> c) & 1u);
		IP_SIUL2->MSCR[n] = SIUL2_MSCR_OBE_MASK;
	}
}

/* THE SECOND CORE (plan D10, D16). The IVT boots CM7_0 alone (ivt.S). CM7_0 starts CM7_2 through
 * MC_ME's partition-0 core 4, the name MC_ME gives it ([HAL] S32K358_MC_ME.h:79-82; cores 0 and 2
 * there have status registers only): the address of the vector table it takes its stack and entry
 * from in ADDR, PCONF.CCE, PUPD.CCUPD, the key pair the clock gates take, then STAT.CCS (plan D10;
 * the bench saw it start, docs/s32k358.md). MSCM numbers CM7_0 as processor 0 and CM7_2 as processor 2:
 * each reads its own number in CPXNUM (bench, docs/s32k358.md). Processor 1 is CM7_1, the lockstep
 * checker, which runs no code of its own.
 *
 * Before the start, CM7_0 opens what CM7_2 uses and may not open itself (SIUL2's gate, for its
 * LED): CM7_2 never writes MC_ME (prtn1_gate). A functional reset stops CM7_2 again, so every boot
 * of CM7_0 starts it. Found running already, it is not started a second time and that is reported
 * (CORE2_FAULT_RUNNING); CM7_0's boot has by then restarted the time base under it.
 *
 * THE DOORBELL. MSCM's interrupt router raises core-to-core interrupt 0 on processor n when
 * IRCPnIGR0.INT_EN is written, and IRCPnISR0 says which processors raised it, a bit each, write 1
 * to clear ([HAL] S32K358_MSCM.h:113-136, :602-624). It arrives as NVIC interrupt 0 (INT0_IRQn),
 * whose slot in the bare table is INT0_IRQHandler below (s32k358frdm.h BOARD_BARE_IRQS). A ring
 * while the last one is still pending is one interrupt, as with any pending bit: the rings a core
 * takes match the rings sent to it only when the sender waits for each to be taken. */
#define MSCM_CP_OWNER 0u /* CM7_0 */
#define MSCM_CP_SAT 2u   /* CM7_2 */
#ifdef BOARD_SATELLITE
#define MSCM_CP_SELF MSCM_CP_SAT
#define MSCM_CP_PEER MSCM_CP_OWNER
#else
#define MSCM_CP_SELF MSCM_CP_OWNER
#define MSCM_CP_PEER MSCM_CP_SAT
#endif
_Static_assert(offsetof(MSCM_Type, IRCP1ISR0) - offsetof(MSCM_Type, IRCP0ISR0) == 8u * sizeof(uint32_t), "IRCPn stride");

volatile uint32_t g_doorbell_rung;
volatile uint32_t g_doorbell_taken;

/* processor cp's interrupt-0 status and generation registers */
static volatile uint32_t *ircp_isr0(uint32_t cp) {
	return &IP_MSCM->IRCP0ISR0 + cp * 8u;
}

static volatile uint32_t *ircp_igr0(uint32_t cp) {
	return (volatile uint32_t *)&IP_MSCM->IRCP0IGR0 + cp * 8u;
}

/* An entry that finds no source raised is not a ring and is not counted: the write that clears
 * the request can reach the NVIC after the handler has returned, which enters it once more. */
void INT0_IRQHandler(void) {
	volatile uint32_t *isr = ircp_isr0(MSCM_CP_SELF);
	uint32_t src = *isr;
	if (src == 0u) return;
	*isr = src;
	g_doorbell_taken++;
}

/* board_doorbell_init (s32k358frdm.h): a ring left from before this boot dropped, the interrupt
 * enabled, and PRIMASK cleared, which reset.S left set: the doorbell is a bare image's one
 * interrupt. */
void board_doorbell_init(void) {
	volatile uint32_t *isr = ircp_isr0(MSCM_CP_SELF);
	*isr = *isr;
	NVIC_ClearPendingIRQ(INT0_IRQn);
	NVIC_EnableIRQ(INT0_IRQn);
	__asm__ volatile("cpsie i" ::: "memory");
}

void board_doorbell_ring(void) {
	g_doorbell_rung++;
	*ircp_igr0(MSCM_CP_PEER) = MSCM_IRCP0IGR0_INT_EN_MASK;
}

#ifndef BOARD_SATELLITE
/* Which step of board_core2_start() did not complete. */
enum {
	CORE2_FAULT_RUNNING = 1, /* CM7_2 was running already: left alone (reg: CORE4 STAT) */
	CORE2_FAULT_SIUL2 = 2,   /* SIUL2's gate did not open (reg: PRTN1_COFB1_STAT) */
	CORE2_FAULT_UPDATE = 3,  /* PUPD.CCUPD never cleared (reg: CORE4 PUPD) */
	CORE2_FAULT_START = 4,   /* STAT.CCS never set (reg: CORE4 STAT) */
};

volatile uint32_t g_core2_fault;
volatile uint32_t g_core2_fault_reg;

static void core2_fault(uint32_t code, uint32_t reg) {
	g_core2_fault_reg = reg;
	g_core2_fault = code;
}

/* board_core2_start (s32k358frdm.h). */
void board_core2_start(uint32_t vtor) {
	MC_ME_Type *const me = IP_MC_ME;
	if ((me->PRTN0_CORE4_STAT & MC_ME_PRTN0_CORE4_STAT_CCS_MASK) != 0u) {
		core2_fault(CORE2_FAULT_RUNNING, me->PRTN0_CORE4_STAT);
		return;
	}
	if (!prtn1_gate_on(&me->PRTN1_COFB1_CLKEN, &me->PRTN1_COFB1_STAT, MC_ME_PRTN1_COFB1_CLKEN_REQ42_MASK)) {
		core2_fault(CORE2_FAULT_SIUL2, me->PRTN1_COFB1_STAT);
		return;
	}
	me->PRTN0_CORE4_ADDR = vtor;
	me->PRTN0_CORE4_PCONF = MC_ME_PRTN0_CORE4_PCONF_CCE_MASK;
	me->PRTN0_CORE4_PUPD = MC_ME_PRTN0_CORE4_PUPD_CCUPD_MASK;
	me->CTL_KEY = MC_ME_KEY;
	me->CTL_KEY = MC_ME_INV_KEY;
	if (!wait_bits(&me->PRTN0_CORE4_PUPD, MC_ME_PRTN0_CORE4_PUPD_CCUPD_MASK, 0u)) {
		core2_fault(CORE2_FAULT_UPDATE, me->PRTN0_CORE4_PUPD);
		return;
	}
	if (!wait_bits(&me->PRTN0_CORE4_STAT, MC_ME_PRTN0_CORE4_STAT_CCS_MASK, MC_ME_PRTN0_CORE4_STAT_CCS_MASK)) {
		core2_fault(CORE2_FAULT_START, me->PRTN0_CORE4_STAT);
	}
}
#endif /* !BOARD_SATELLITE */

#ifndef BOARD_SATELLITE
/* THE CAN BUS. FlexCAN0 on J15 through the TJA1043 transceiver, the board's only CAN interface ([UM]
 * §11, Tables 12-13). The driver (driver/can/can_flexcan.c) also serves FlexCAN1 and FlexCAN2, which
 * this board wires to nothing. board_can_clock_pins_init (boards/common/board.h) sets up what sits
 * around the controllers, which the driver configures and drives:
 *
 * The protocol-engine clock: MC_CGM MUX_3, FlexCAN0..2's FLEXCANA_CLK ([HALC]
 * Clock_Ip_Data.c:1437-1457, Clock_Ip_Frequency.c:3011-3022), on AIPS_PLAT_CLK / 3 = 40 MHz. MUX_3
 * offering AIPS_PLAT_CLK is from NXP's generated S32K344 configuration (Zephyr hal_nxp
 * Clock_Ip_Cfg.c, FLEXCANA on AIPS_PLAT_CLK), NuttX's mr-canhubk3 (the same) and NXP's MCX E31B
 * driver, a sibling part (fsl_clock.h: MUX_3 takes FIRC, FXOSC or AIPS_PLAT_CLK), until the RM says
 * it of this one (R8); the selector code, 22, is RTD's ([HALC] Clock_Ip_Data.c:2448-2510). 40 MHz,
 * not the 80 the port plan's D15 assumed: AIPS_PLAT_CLK is 120 MHz in board_clock_init()'s set
 * (mux0_dividers_240) and MUX_3's divider takes /1../4 ([HAL] S32K358_MC_CGM.h:614, 2 bits), and
 * NXP's configurations run FlexCAN at 80 MHz at most, so 120 and 60 are left alone. 40 MHz gives the
 * H7 boards' bit timing at prescalers 5 (500 kbit/s) and 1 (2 Mbit/s); BLOB_FLEXCAN_PE_HZ in board.mk
 * states it to the driver, and the assert below holds the two together.
 *
 * The gates: PRTN1 COFB2 REQ65..67, FlexCAN0..2 ([HALC] Clock_Ip_Data.c:4023-4037 for FlexCAN0;
 * [HAL] S32K358_MC_ME.h names the bits). An open gate tells the driver the controller is ready to
 * use: blob_can_open() reads it and fails on a closed one. So only the controllers this image can
 * use have theirs open (CAN_SERVED): FlexCAN0, which the board wires, and any the build runs in
 * loopback inside the chip (BLOB_FLEXCAN_LOOPBACK, can_flexcan.c), which needs no pads. The others'
 * are closed, open from before this image or not. They are opened last, once the clock and SIUL2's
 * gate are right, and any fault closes them all: on a clock fault AIPS_PLAT_CLK is not 120 MHz and
 * every bit time would be wrong, on a SIUL2 fault the pads are not routed. MC_ME is CM7_0's, so this
 * runs on CM7_0 for a controller CM7_2 drives too, before board_core2_start().
 *
 * The pads ([UM] Tables 12-13; Zephyr hal_nxp's S32K358 289BGA pinctrl and NuttX's s32k344_pinmux.h
 * agree): CAN0_TX on PTA7 (MSCR 7, SSS 4, output buffer on), CAN0_RX on PTA6 (MSCR 6, input buffer
 * on, and IMCR 0 = 2, the RM's IMCR512, selecting PTA6 among CAN0_RX's five pads: PTB0 there is the
 * FS26's chip select and PTF21 D22's red LED). The transceiver's controls are plain GPIO: STB_N on
 * PTC20, EN on PTC21, both high for Normal mode (TJA1043 data sheet Table 5), STB_N first, each
 * level written before its output buffer is enabled; ERR_N on PTA11, an input (active low; it shows
 * the wake-up flag until the fourth dominant-to-recessive edge on TXD, then the bus-failure flag).
 * Normal mode also needs VBAT, which on this board is the FS26's VSUP boost ([UM] §8: "necessary to
 * ensure proper operation of the LIN and CAN transceivers"): the board powered through SW5 2-3. */
#define MUX3_SRC_AIPS_PLAT 22u
#define CAN_PE_DIV 3u             /* AIPS_PLAT_CLK 120 MHz / 3 */
#define CAN_PE_HZ (120000000u / CAN_PE_DIV)
#ifdef BLOB_FLEXCAN_PE_HZ
_Static_assert(BLOB_FLEXCAN_PE_HZ == CAN_PE_HZ, "board.mk's BLOB_FLEXCAN_PE_HZ is not the clock board.c gives FlexCAN0..2");
#endif
_Static_assert(MC_CGM_MUX_3_CSS_SWIP_MASK == MC_CGM_MUX_0_CSS_SWIP_MASK &&
                   MC_CGM_MUX_3_CSS_CLK_SW_MASK == MC_CGM_MUX_0_CSS_CLK_SW_MASK &&
                   MC_CGM_MUX_3_CSC_CLK_SW_MASK == MC_CGM_MUX_0_CSC_CLK_SW_MASK &&
                   MC_CGM_MUX_3_CSS_SWTRG_MASK == MC_CGM_MUX_0_CSS_SWTRG_MASK &&
                   MC_CGM_MUX_3_CSS_SWTRG_SHIFT == MC_CGM_MUX_0_CSS_SWTRG_SHIFT &&
                   MC_CGM_MUX_3_CSC_SELCTL_SHIFT == MC_CGM_MUX_0_CSS_SELSTAT_SHIFT &&
                   MC_CGM_MUX_3_CSS_SELSTAT_SHIFT == MC_CGM_MUX_0_CSS_SELSTAT_SHIFT &&
                   MC_CGM_MUX_3_CSC_SELCTL_MASK == MC_CGM_MUX_3_CSS_SELSTAT_MASK,
               "MC_CGM MUX_3's CSC/CSS bits are not where mux_switch() reads MUX_0's");
#define PAD_CAN0_RX (0u * 32u + 6u)    /* PTA6 */
#define PAD_CAN0_TX (0u * 32u + 7u)    /* PTA7 */
#define PAD_CAN0_ERRN (0u * 32u + 11u) /* PTA11 */
#define PAD_CAN0_STBN (2u * 32u + 20u) /* PTC20 */
#define PAD_CAN0_EN (2u * 32u + 21u)   /* PTC21 */
#define IMCR_CAN0_RX 0u                /* the RM's IMCR512 */
#define IMCR_CAN0_RX_PTA6 2u
#define MSCR_SSS_CAN0_TX 4u

/* which controllers, as a mask: bit n is FlexCANn */
#define CAN_WIRED 0x1u /* FlexCAN0, on J15 */
#ifndef BLOB_FLEXCAN_LOOPBACK
#define BLOB_FLEXCAN_LOOPBACK 0u /* bit n: FlexCANn in internal loopback (can_flexcan.c) */
#endif
#define CAN_SERVED (CAN_WIRED | (uint32_t)(BLOB_FLEXCAN_LOOPBACK))
/* their gates in PRTN1 COFB2: REQ65..67, one bit apart */
#define CAN_GATES(mask) ((mask) * MC_ME_PRTN1_COFB2_CLKEN_REQ65_MASK)
#define CAN_ALL 0x7u /* FlexCAN0..2, the three on MUX_3 */
_Static_assert(CAN_GATES(CAN_ALL) == (MC_ME_PRTN1_COFB2_CLKEN_REQ65_MASK | MC_ME_PRTN1_COFB2_CLKEN_REQ66_MASK |
                                      MC_ME_PRTN1_COFB2_CLKEN_REQ67_MASK),
               "FlexCAN0..2's gates are not three bits in a row");
_Static_assert((CAN_SERVED & ~CAN_ALL) == 0u, "BLOB_FLEXCAN_LOOPBACK names a controller the driver does not serve");

/* Which step of board_can_clock_pins_init() did not complete. */
enum {
	CAN_FAULT_CLOCK = 1,   /* the core is not on the PLL board_clock_init() set up (reg: MUX_0_CSS) */
	CAN_FAULT_DIVIDER = 2, /* MUX_3's divider update never completed */
	CAN_FAULT_MUX = 3,     /* MUX_3 did not switch to AIPS_PLAT_CLK */
	CAN_FAULT_GATE = 4,    /* a controller's MC_ME gate never reported running, or closed */
	CAN_FAULT_SIUL2 = 5,   /* SIUL2's gate (the pads) never reported running */
};
volatile uint32_t g_can_fault;
volatile uint32_t g_can_fault_reg;

/* The gates of the controllers in `mask`, opened or closed. */
static int can_gates(uint32_t mask, int on) {
	return prtn1_gate(&IP_MC_ME->PRTN1_COFB2_CLKEN, &IP_MC_ME->PRTN1_COFB2_STAT, CAN_GATES(mask), on);
}

/* A fault closes every controller's gate, which may be open from before this image ran (step 0 read
 * FlexCAN0's open), so blob_can_open() fails rather than run at a wrong bit time or on unrouted
 * pads. */
static void can_fault(uint32_t code, uint32_t reg) {
	g_can_fault_reg = reg;
	g_can_fault = code;
	(void)can_gates(CAN_ALL, 0);
}

/* MUX_3's divider to /div: DIV written, its update waited on, DE set ([HALC]
 * Clock_Ip_Divider.c:136-228, as mux1_div1 does for MUX_1). */
static int mux3_div(uint32_t div) {
	MC_CGM_Type *const cgm = IP_MC_CGM;
	cgm->MUX_3_DC_0 = (cgm->MUX_3_DC_0 & ~MC_CGM_MUX_3_DC_0_DIV_MASK) | MC_CGM_MUX_3_DC_0_DIV(div - 1u);
	if (!wait_bits(&cgm->MUX_3_DIV_UPD_STAT, MC_CGM_MUX_3_DIV_UPD_STAT_DIV_STAT_MASK, 0u)) return 0;
	cgm->MUX_3_DC_0 |= MC_CGM_MUX_3_DC_0_DE_MASK;
	return 1;
}

/* One GPIO output pad at a level: the level first, then the output buffer, so the pad never drives
 * the old one (as board_led_set). */
static void pad_out(uint32_t n, uint32_t level) {
	*gpdo(n) = (uint8_t)(level & 1u);
	IP_SIUL2->MSCR[n] = SIUL2_MSCR_OBE_MASK;
}

/* board_can_clock_pins_init (boards/common/board.h): MUX_3 in RTD's order (divider, selector),
 * SIUL2's gate, the controllers' gates, then FlexCAN0's pads and the transceiver into Normal mode.
 * Call after board_clock_init(), before blob_can_open(). A step that does not complete is reported
 * in g_can_fault, closes the controllers' gates and stops the rest. */
void board_can_clock_pins_init(void) {
	MC_ME_Type *const me = IP_MC_ME;
	if (g_cpu_mhz != 240u) {
		can_fault(CAN_FAULT_CLOCK, IP_MC_CGM->MUX_0_CSS);
		return;
	}
	if (!mux3_div(CAN_PE_DIV)) {
		can_fault(CAN_FAULT_DIVIDER, IP_MC_CGM->MUX_3_DIV_UPD_STAT);
		return;
	}
	if (!mux_switch(&IP_MC_CGM->MUX_3_CSC, &IP_MC_CGM->MUX_3_CSS, MC_CGM_MUX_3_CSS_SELSTAT_MASK, MUX3_SRC_AIPS_PLAT)) {
		can_fault(CAN_FAULT_MUX, IP_MC_CGM->MUX_3_CSS);
		return;
	}
	if (!prtn1_gate_on(&me->PRTN1_COFB1_CLKEN, &me->PRTN1_COFB1_STAT, MC_ME_PRTN1_COFB1_CLKEN_REQ42_MASK)) {
		can_fault(CAN_FAULT_SIUL2, me->PRTN1_COFB1_STAT);
		return;
	}
	/* a controller this image cannot use is refused at open, not opened on pads nothing routes */
	if (!can_gates(CAN_ALL & ~CAN_SERVED, 0)) {
		can_fault(CAN_FAULT_GATE, me->PRTN1_COFB2_STAT);
		return;
	}
	/* the last step that can fail, so an open gate means every one before it completed; the pads
	 * after it, so CAN0_TX is routed only from a clocked controller */
	if (!can_gates(CAN_SERVED, 1)) {
		can_fault(CAN_FAULT_GATE, me->PRTN1_COFB2_STAT);
		return;
	}
	SIUL2_Type *const siul = IP_SIUL2;
	pad_out(PAD_CAN0_STBN, 1u);
	pad_out(PAD_CAN0_EN, 1u);
	siul->MSCR[PAD_CAN0_ERRN] = SIUL2_MSCR_IBE_MASK;
	siul->MSCR[PAD_CAN0_TX] = SIUL2_MSCR_OBE_MASK | MSCR_SSS_CAN0_TX;
	siul->MSCR[PAD_CAN0_RX] = SIUL2_MSCR_IBE_MASK;
	siul->IMCR[IMCR_CAN0_RX] = IMCR_CAN0_RX_PTA6;
}
#endif /* !BOARD_SATELLITE */
