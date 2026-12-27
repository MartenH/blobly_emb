# boards/h755zi — NUCLEO-H755ZI-Q, Cortex-M7 side: 400 MHz (VOS1 — the -Q SMPS supply
# rules out the 480 MHz VOS0 point), HSE 8 MHz bypass from the ST-LINK MCO, I-cache on.
# FDCAN1 on PD0 (RX) / PD1 (TX), Zio CN9 — EXTERNAL transceiver required (TLE9251V on
# jumper wires; the Nucleo populates none). Dual-core part; this is CM7-only for now
# (the CM4 is not started — multicore is the next rung).
#
# Select with:
#     BOARD := h755zi
#     include $(REPO)/boards/$(BOARD)/board.mk
BOARD_DIR    := $(REPO)/boards/h755zi
BOARD_COMMON := $(REPO)/boards/common
include $(BOARD_COMMON)/mpu.mk

MCU        = -mcpu=cortex-m7 -mfpu=fpv5-d16 -mfloat-abi=hard -mthumb
CMSIS      = -I$(REPO)/third_party/cmsis_device_h7/Include \
             -I$(REPO)/third_party/cmsis_core/CMSIS/Core/Include
# LDREX/STREX make a read-modify-write atomic between this part's threads and handlers, per core,
# never between the CM7 and the CM4
# (boards/common/mcu_features.h): the IOC's exchange uses them and masks no interrupt
MCU_EXCLUSIVES := 1
# the MPU regions each core has (boards/common/mpu.h): the Cortex-M7, and the Cortex-M4
MCU_MPU_REGIONS     := 16
MCU_MPU_REGIONS_SAT := 8
# CORE_CM7: the dual-core device header needs to know which core it is compiled for.
BOARD_DEFS = -DSTM32H755xx -DMCU_EXCLUSIVES=$(MCU_EXCLUSIVES) $(call mpu_defs,$(MCU_MPU_REGIONS)) -DCORE_CM7 -DTRACE_CPU_MHZ=400 -DSYSTEM_CLOCK=400000000
# FDCAN timing off the 80 MHz PLL2_Q kernel clock (see board.c): nominal 500 kbit = 16 tq (NBRP
# 10, 1+12+3, 81.25%), data 2 Mbit = 20 tq (DBRP 2, 1+15+4, 80%). 8 MHz could not run 2 Mbit BRS
# (4 tq -> bus-off, seen on the H723); common 80 MHz across the FD boards, matched by construction.
# FD-capable — data 2 Mbit = 4 tq (DBRP 1, 1+2+1, 75%) — so a fd=true node here opens rather than
# 16 tq/bit (1 + 12 + 3), sample point 81.25%.
CAN_DEFS   = -DBLOB_CAN_FDCAN -DBLOB_FDCAN_KCLK_HZ=80000000 -DBLOB_FDCAN_TQ=16 \
             -DBLOB_FDCAN_NTSEG1=12 -DBLOB_FDCAN_NTSEG2=3 \
             -DBLOB_FDCAN_DBITRATE=2000000 -DBLOB_FDCAN_DTQ=20 -DBLOB_FDCAN_DTSEG1=15 -DBLOB_FDCAN_DTSEG2=4 -DBLOB_FDCAN_DSJW=4
# driver/io GPIO backend (register-level, io_stm32.c). On-board: LD1 = PB0, B1 = PC13.
IO_DEFS    = -DBLOB_IO_STM32

# a processor fault is recorded and the chip restarts (docs/lifecycle.md "A crash")
BOARD_CRASH       = $(BOARD_COMMON)/mpu.c $(BOARD_COMMON)/crash.c $(BOARD_COMMON)/sys_reset.c
BOARD_BSP_THREADX = $(BOARD_COMMON)/crt0.S $(BOARD_COMMON)/vectors_h75x.S $(BOARD_COMMON)/diag_board.c \
                    $(BOARD_COMMON)/tx_initialize_low_level.S $(BOARD_COMMON)/tx_switch.c $(BOARD_COMMON)/weak_irq.c $(BOARD_CRASH) \
                    $(BOARD_DIR)/board.c
BOARD_BSP_BARE    = $(BOARD_COMMON)/startup.c $(BOARD_CRASH) $(BOARD_DIR)/board.c
BOARD_LD_THREADX  = $(BOARD_DIR)/threadx.ld
BOARD_LD_BARE     = $(BOARD_DIR)/bare.ld
# the embedded flash driver (the bootloader's FlashOps, the NvM journal) — boot/boot.mk links it
BOARD_FLASH       = $(BOARD_DIR)/flash.c
# st-flash halts the CM7 alone: a CM4 that runs on from its own bank fails the erase ("Flash
# programming error: 0x00040000") or crashes (#460), so this board is written under reset
STFLASH_CONNECT   = --connect-under-reset
# the CAN controller's Rx interrupt for a generated ThreadX image: loom2v lists it beside
# boards/common/comm_glue.c (gen/loom_build.mk LOOM_GLUE_SRCS)
BOARD_CAN_GLUE    = $(BOARD_COMMON)/comm_glue_fdcan.c
# the hardware watchdog (boards/common/watch.h), in the images of a node whose [watchdog] is on
BOARD_WATCHDOG    = $(BOARD_COMMON)/watchdog_iwdg.c
# board.h FORCED into every translation unit: the V program calls board_now_us() (u64) through an
# FFI decl, and without the C prototype gcc assumes an int return — the value is cut to 32 bits
# and sign-extended, so `now` went negative 35.8 min after boot (2^31 us) on every target. On
# the compile line rather than per V file, so no image — generated or
# hand-written — can miss it.
BOARD_INCS        = -I$(BOARD_DIR) -I$(BOARD_COMMON) -include $(BOARD_COMMON)/board.h

# --- the OTHER core: Cortex-M4 (flash bank 2 @ 0x08100000, D2 SRAM) -------------------
# No board.c: the CM7 owns RCC/PWR (one core initializes the clock tree, the other must
# never touch it); a CM4 image is startup + app only. Shared memory = D3 SRAM4
# (0x38000000, 64K) — uncached on both cores by policy, so no coherency management.
MCU_SAT        = -mcpu=cortex-m4 -mfpu=fpv4-sp-d16 -mfloat-abi=hard -mthumb
# SYSTEM_CLOCK for the CM4 = HCLK after the CM7's bring-up (400/2); it must not configure
# SysTick before the CM7 signals clocks-ready (duo.h) or the tick is 3.125x off.
BOARD_DEFS_SAT = -DSTM32H755xx -DMCU_EXCLUSIVES=$(MCU_EXCLUSIVES) $(call mpu_defs,$(MCU_MPU_REGIONS_SAT)) -DCORE_CM4 -DTRACE_CPU_MHZ=200 -DSYSTEM_CLOCK=200000000
BOARD_BSP_SAT_BARE    = $(BOARD_COMMON)/startup.c
BOARD_LD_SAT_BARE     = $(BOARD_DIR)/cm4_bare.ld
BOARD_BSP_SAT_THREADX = $(BOARD_COMMON)/crt0.S $(BOARD_COMMON)/vectors_h75x.S \
                        $(BOARD_COMMON)/weak_irq.c $(BOARD_COMMON)/tx_initialize_low_level.S $(BOARD_COMMON)/tx_switch.c $(BOARD_CRASH)
BOARD_LD_SAT_THREADX  = $(BOARD_DIR)/cm4_threadx.ld
# what this core's memory map closes, by name (mpu_map.h): the ELF rule of each of its images runs
# scripts/check_fence.sh with it
BOARD_SAT_CLOSED      = $(BOARD_DIR)/closed.txt
# the two halves of the shared window (boards/common, over xcore_map.h): the owner image
# links BOARD_XCORE_OWNER, the satellite image BOARD_XCORE_SAT
BOARD_XCORE_OWNER     = $(BOARD_COMMON)/xcore_owner.c
BOARD_XCORE_SAT       = $(BOARD_COMMON)/xcore_sat.c
# the interrupt one core raises on the other (xcore_api.h). A two-core board without one leaves it
# out, and the images get doorbell_none.c.
BOARD_DOORBELL        = $(BOARD_DIR)/doorbell.c
