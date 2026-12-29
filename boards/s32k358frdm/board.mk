# boards/s32k358frdm — FRDM-A-S32K358, the CM7_0/CM7_1 lockstep pair at 240 MHz (FXOSC 16 MHz ->
# PLL PHI0, plan D5), I-cache on, and CM7_2 beside it (below). Bare metal on CM7_0, ThreadX on both;
# no io backend (board.c drives the two RGB LEDs itself, board_led_set in s32k358frdm.h). CAN is
# FlexCAN0 on J15; the driver serves FlexCAN1 and FlexCAN2 too, which the board does not wire
# (driver/can/can_flexcan.c, board.c CAN_WIRED, CAN_DEFS below).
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
include $(BOARD_COMMON)/mpu.mk
BOARD_HAL_NXP := $(REPO)/third_party/hal_nxp/s32/drivers/s32k3/BaseNXP

MCU        = -mcpu=cortex-m7 -mfpu=fpv5-sp-d16 -mfloat-abi=hard -mthumb
CMSIS      = -I$(BOARD_HAL_NXP)/header -I$(BOARD_HAL_NXP)/include \
             -I$(REPO)/third_party/cmsis_core/CMSIS/Core/Include
# TRACE_CPU_MHZ and SYSTEM_CLOCK state the clock board_clock_init() aims for, at compile time. On a
# clock fault board.c carries on at FIRC's 48 MHz (g_cpu_mhz 48; board_now_us() runs on STM_0 and
# does not read it), where both are 5x too high. A bare image reads neither. A ThreadX image does
# (tx_initialize_low_level.S's SysTick reload, shell_glue.c's cycle conversion), so its entry
# calls board_clock_require(), which stops on a clock fault instead of carrying on.
#
# TRACE_CLOCK_*: the trace recorder's clock (boards/common/trace_hooks.c) is STM_0's count
# (0x40274004, [HAL] S32K358_STM.h:77, :92) at board.c's STM_MHZ, not the DWT cycle counter: J-Link
# clears DEMCR when a session ends, which stops the DWT until the next reset (docs/s32k358.md).
#
# BOARD_SAT_CANS: the CAN controllers CM7_2 drives, as the generator writes them to gen/loom_build.mk of
# both images; none where CM7_2 has no bus (s32k358frdm.h).
#
# BOARD_PROTECT_CORES: the chip itself holds the cores and DMA apart (xrdc.c, docs/memory-protection.md
# "Outside the cores"), unless the node's [target] core_protection = false, which the generator writes to
# gen/loom_build.mk of both images. A second image written by hand includes no such file: with the key
# there, its Makefile says LOOM_CORE_PROTECTION := 0 before it includes this one, or CM7_2 waits for a refusal
# that does not come. BOARD_CORE_PROTECTION says that this board can.
#
# MCU_EXCLUSIVES: NXP's manual says the S32K3 does not support LDREX/STREX (RM Rev 12 §17.1.1), so the
# IOC's exchange masks interrupts instead (boards/common/mcu_features.h), and
# scripts/check_exclusives.sh refuses an image that holds one.
MCU_EXCLUSIVES := 0
# the MPU regions the core has (boards/common/mpu.h)
MCU_MPU_REGIONS := 16
BOARD_DEFS = -DS32K358 -DMCU_EXCLUSIVES=$(MCU_EXCLUSIVES) $(call mpu_defs,$(MCU_MPU_REGIONS)) -DTRACE_CPU_MHZ=240 -DSYSTEM_CLOCK=240000000 -DBOARD_RESET_ENTRY=board_reset_entry \
             -DTRACE_CLOCK_ADDR=0x40274004u -DTRACE_CLOCK_MHZ=16u -DBOARD_SAT_CANS=$(or $(LOOM_SAT_CANS),0) \
             -DBOARD_PROTECT_CORES=$(or $(LOOM_CORE_PROTECTION),1)
BOARD_CORE_PROTECTION = 1

# FlexCAN0..2's timing off their 40 MHz protocol-engine clock (AIPS_PLAT_CLK / 3, board.c, which holds
# this number to the clock it sets): nominal 500 kbit = 16 tq (prescaler 5, 1+6+6+3, 81.25%), data
# 2 Mbit = 20 tq (prescaler 1, 1+7+8+4, 80%) — the H7 boards' sample points, so the nodes match on
# one bus. The segments are can_flexcan.c's defaults, written here as the H7 boards write theirs.
CAN_DEFS   = -DBLOB_CAN_FLEXCAN -DBLOB_FLEXCAN_PE_HZ=40000000 \
             -DBLOB_FLEXCAN_BITRATE=500000 -DBLOB_FLEXCAN_TQ=16 -DBLOB_FLEXCAN_PROPSEG=6 \
             -DBLOB_FLEXCAN_PSEG1=6 -DBLOB_FLEXCAN_PSEG2=3 -DBLOB_FLEXCAN_RJW=3 \
             -DBLOB_FLEXCAN_DBITRATE=2000000 -DBLOB_FLEXCAN_DTQ=20 -DBLOB_FLEXCAN_DPROPSEG=7 \
             -DBLOB_FLEXCAN_DPSEG1=8 -DBLOB_FLEXCAN_DPSEG2=4 -DBLOB_FLEXCAN_DRJW=4

# a processor fault is recorded and the chip restarts (docs/lifecycle.md "A crash"): the restart is
# this board's own, MC_ME's
BOARD_CRASH    = $(BOARD_COMMON)/mpu.c $(BOARD_COMMON)/crash.c $(BOARD_DIR)/sys_reset.c
# reset.S (the pre-C entry), ivt.S (the boot header), the family-generic vector table and
# Reset_Handler, the board
BOARD_BSP_BARE = $(BOARD_DIR)/reset.S $(BOARD_DIR)/ivt.S $(BOARD_COMMON)/startup.c $(BOARD_CRASH) $(BOARD_DIR)/board.c
BOARD_LD_BARE  = $(BOARD_DIR)/bare.ld
# A ThreadX image, CM7_0's: reset.S and ivt.S as above, then the family-generic ThreadX bring-up
# (crt0.S, tx_initialize_low_level.S, the weak defaults) with this part's vector table and the
# board's own diagnostic seam (diag_board.c here: no seed source, so 0x27 and 0x29 are refused).
BOARD_BSP_THREADX = $(BOARD_DIR)/reset.S $(BOARD_DIR)/ivt.S $(BOARD_COMMON)/crt0.S $(BOARD_DIR)/vectors_s32k358.S \
                    $(BOARD_DIR)/diag_board.c $(BOARD_COMMON)/tx_initialize_low_level.S $(BOARD_COMMON)/tx_switch.c \
                    $(BOARD_COMMON)/weak_irq.c $(BOARD_CRASH) $(BOARD_DIR)/board.c
BOARD_LD_THREADX  = $(BOARD_DIR)/threadx.ld
# the CAN controller's Rx interrupt for a generated ThreadX image: loom2v lists it beside
# boards/common/comm_glue.c (gen/loom_build.mk LOOM_GLUE_SRCS)
BOARD_CAN_GLUE    = $(BOARD_DIR)/comm_glue_flexcan.c
# the hardware watchdog (boards/common/watch.h), in the images of a node whose [watchdog] is on
BOARD_WATCHDOG    = $(BOARD_DIR)/watchdog.c
# no driver/io backend: an image with io points does not build for this board yet
IO_DEFS           =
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
# a ThreadX image on CM7_2: BOARD_BSP_THREADX less the IVT and the diagnostic seam, which are
# CM7_0's image's
BOARD_BSP_SAT_THREADX = $(BOARD_DIR)/reset.S $(BOARD_COMMON)/crt0.S $(BOARD_DIR)/vectors_s32k358.S \
                        $(BOARD_COMMON)/tx_initialize_low_level.S $(BOARD_COMMON)/tx_switch.c $(BOARD_COMMON)/weak_irq.c $(BOARD_CRASH) \
                        $(BOARD_DIR)/board.c
BOARD_LD_SAT_THREADX  = $(BOARD_DIR)/threadx_cm7_2.ld
# the two halves of the shared window (boards/common, over xcore_map.h): the owner image links
# BOARD_XCORE_OWNER, with this board's release of CM7_2, the satellite image BOARD_XCORE_SAT; and each its
# core's part in the protection between them
BOARD_XCORE_OWNER     = $(BOARD_COMMON)/xcore_owner.c $(BOARD_DIR)/xcore_release.c $(BOARD_DIR)/xrdc.c
BOARD_XCORE_SAT       = $(BOARD_COMMON)/xcore_sat.c $(BOARD_DIR)/xrdc.c
# CM7_2 is a full core with interrupts of its own: its image may drive a CAN bus
# (docs/multi-image.md "A bus on the second core"). CM7_0 clocks the controller and sets its pins.
BOARD_SAT_CAN         = 1
# What CM7_2's memory map closes, by name: scripts/check_fence.sh reads it at each link of its image
# (docs/memory-protection.md "The second core of the S32K358")
BOARD_SAT_CLOSED      = $(BOARD_DIR)/closed.txt
# the interrupt CM7_2 raises on CM7_0 (xcore_api.h, mu2.h). A two-core board without one leaves it
# out, and the images get doorbell_none.c.
BOARD_DOORBELL        = $(BOARD_DIR)/doorbell.c

# the flash an NvM node journals in: the C40 data flash, sectors 1..15 (bootmap.h names the
# journal's two halves). flash_c40.c refuses every other address, but in the boot manager's image
# (BOARD_BOOT_IMAGE, boot/boot.mk) the application slot, which that image erases and programs
BOARD_FLASH           = $(BOARD_DIR)/flash_c40.c

# a [boot] node (boot/boot.mk, bootmap.h): the boot manager's image leaves the reset causes for the
# application's (reset.S), whose image carries no IVT and takes them from there; and the board's
# own diagnostic seam in the boot manager, as in the application
BOARD_BEHIND_BOOT_DEFS = -DBOARD_BEHIND_BOOT
BOARD_DIAG             = $(BOARD_DIR)/diag_board.c

# scripts/jlink.sh: the device it connects as (CM7_0, the core that boots; CM7_2 is attached to as
# JLINK_DEVICE_SAT), and the flash range an image may load into
JLINK_DEVICE      = S32K358_M7_0
JLINK_DEVICE_SAT  = S32K358_M7_2
JLINK_FLASH_RANGE = 0x00400000-0x005FFFFF
