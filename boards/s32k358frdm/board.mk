# boards/s32k358frdm — FRDM-A-S32K358, the CM7_0/CM7_1 lockstep pair at 240 MHz (FXOSC 16 MHz ->
# PLL PHI0, plan D5), I-cache on, and CM7_2 beside it (below). Bare metal only so far: no ThreadX lists, no io backend (board.c
# drives the two RGB LEDs itself, board_led_set in s32k358frdm.h). CAN is FlexCAN0 on J15
# (driver/can/can_flexcan.c, CAN_DEFS below).
#
# Single-precision FPU: MVFR0 0x10110021 (plan D6), hence fpv5-sp-d16. The register headers are
# hal_nxp's (BSD-3-Clause, make deps-s32k3, plan D1); core_cm7.h comes from cmsis_core.
#
# The image boots through its own IVT at 0x00400000 (ivt.S), and its reset slot is reset.S's
# board_reset_entry, which initialises the RAM ECC before any C runs (boards/common/startup.c reads
# BOARD_RESET_ENTRY). Flashed and read through scripts/jlink.sh.
#
# Select with:
#     BOARD := s32k358frdm
#     include $(REPO)/boards/$(BOARD)/board.mk
BOARD_DIR    := $(REPO)/boards/s32k358frdm
BOARD_COMMON := $(REPO)/boards/common
BOARD_HAL_NXP := $(REPO)/third_party/hal_nxp/s32/drivers/s32k3/BaseNXP

MCU        = -mcpu=cortex-m7 -mfpu=fpv5-sp-d16 -mfloat-abi=hard -mthumb
CMSIS      = -I$(BOARD_HAL_NXP)/header -I$(BOARD_HAL_NXP)/include \
             -I$(REPO)/third_party/cmsis_core/CMSIS/Core/Include
# TRACE_CPU_MHZ and SYSTEM_CLOCK state the clock board_clock_init() aims for, at compile time. On a
# clock fault board.c carries on at FIRC's 48 MHz (g_cpu_mhz 48; board_now_us() runs on STM_0 and
# does not read it), where both are 5x too high. Nothing in the bring-up image reads them; before a consumer is linked
# (trace_hooks.c and shell_glue.c's tick conversion, tx_initialize_low_level.S's SysTick reload),
# it reads g_cpu_mhz at run time, or the clock-fault path stops instead of carrying on.
BOARD_DEFS = -DS32K358 -DTRACE_CPU_MHZ=240 -DSYSTEM_CLOCK=240000000 -DBOARD_RESET_ENTRY=board_reset_entry

# FlexCAN0's timing off its 40 MHz protocol-engine clock (AIPS_PLAT_CLK / 3, board.c, which holds
# this number to the clock it sets): nominal 500 kbit = 16 tq (prescaler 5, 1+6+6+3, 81.25%), data
# 2 Mbit = 20 tq (prescaler 1, 1+7+8+4, 80%) — the H7 boards' sample points, so the nodes match on
# one bus. The segments are can_flexcan.c's defaults, written here as the H7 boards write theirs.
CAN_DEFS   = -DBLOB_CAN_FLEXCAN -DBLOB_FLEXCAN_PE_HZ=40000000 \
             -DBLOB_FLEXCAN_BITRATE=500000 -DBLOB_FLEXCAN_TQ=16 -DBLOB_FLEXCAN_PROPSEG=6 \
             -DBLOB_FLEXCAN_PSEG1=6 -DBLOB_FLEXCAN_PSEG2=3 -DBLOB_FLEXCAN_RJW=3 \
             -DBLOB_FLEXCAN_DBITRATE=2000000 -DBLOB_FLEXCAN_DTQ=20 -DBLOB_FLEXCAN_DPROPSEG=7 \
             -DBLOB_FLEXCAN_DPSEG1=8 -DBLOB_FLEXCAN_DPSEG2=4 -DBLOB_FLEXCAN_DRJW=4

# reset.S (the pre-C entry), ivt.S (the boot header), the family-generic vector table and
# Reset_Handler, the board
BOARD_BSP_BARE = $(BOARD_DIR)/reset.S $(BOARD_DIR)/ivt.S $(BOARD_COMMON)/startup.c $(BOARD_DIR)/board.c
BOARD_LD_BARE  = $(BOARD_DIR)/bare.ld
# board.h forced into every translation unit, as on every board (boards/h723/board.mk says why),
# and the board's own header beside it
BOARD_INCS     = -I$(BOARD_DIR) -I$(BOARD_COMMON) -include $(BOARD_COMMON)/board.h -include $(BOARD_DIR)/s32k358frdm.h

# --- the OTHER core: CM7_2 (flash 0x00480000, SRAM_1), the satellite ---------------------------
# Started by CM7_0 (board_core2_start), which owns the clocks, MC_ME and the time base's start: with
# BOARD_SATELLITE, board.c leaves those functions out and reset.S its MC_ME, watchdog and SRAM
# steps (each file says what stays). No ivt.S: the IVT is CM7_0's image's. The shared-memory window
# is SRAM_2 (xcore.h), in neither image's linker script.
MCU_SAT            = $(MCU)
BOARD_DEFS_SAT     = $(BOARD_DEFS) -DBOARD_SATELLITE
BOARD_BSP_SAT_BARE = $(BOARD_DIR)/reset.S $(BOARD_COMMON)/startup.c $(BOARD_DIR)/board.c
BOARD_LD_SAT_BARE  = $(BOARD_DIR)/bare_cm7_2.ld

# scripts/jlink.sh: the device it connects as (CM7_0, the core that boots; CM7_2 is attached to as
# JLINK_DEVICE_SAT), and the flash range an image may load into
JLINK_DEVICE      = S32K358_M7_0
JLINK_DEVICE_SAT  = S32K358_M7_2
JLINK_FLASH_RANGE = 0x00400000-0x005FFFFF
