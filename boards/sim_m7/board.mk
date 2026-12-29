# boards/sim_m7 — a board that is a PC: QEMU's `mps2-an500` machine, a Cortex-M7. The image is the one
# a board runs — the same generated threads, the same ThreadX port, the same compiler and optimisation —
# and only what a chip supplies is a stand-in: CAN frames travel over the machine's UARTs
# (driver/can/can_sim.c), flash is RAM that behaves like flash (flash_sim.c), IO is memory
# (driver/io/io_sim.c), random numbers are not random (diag_board.c).
#
# A node of another board is built for it by naming it, in a build directory of its own:
#     make BOARD=sim_m7 BUILD=build/sim
# system_full's h723_node does that and runs it with `make sim` (docs/simulated-board.md).
#
# What it cannot show: timing (QEMU counts no cycles), DMA, caches, and the drivers of a real chip.
BOARD_DIR    := $(REPO)/boards/sim_m7
BOARD_COMMON := $(REPO)/boards/common
include $(BOARD_COMMON)/mpu.mk

MCU        = -mcpu=cortex-m7 -mfpu=fpv5-d16 -mfloat-abi=hard -mthumb
CMSIS      = -I$(REPO)/third_party/cmsis_core/CMSIS/Core/Include
# LDREX/STREX as on the STM32H7 boards (boards/common/mcu_features.h). MCU_EXCLUSIVES=0 on the
# command line runs the S32K358's exchange instead
MCU_EXCLUSIVES := 1
# the MPU regions the core has (boards/common/mpu.h)
MCU_MPU_REGIONS := 16
# QEMU's DWT cycle counter reads 0: the trace and the load accounting read the machine's 25 MHz
# free-running counter (FPGAIO COUNTER), as the S32K358 reads its STM_0
BOARD_DEFS = -DMPS2_AN500 -DMCU_EXCLUSIVES=$(MCU_EXCLUSIVES) $(call mpu_defs,$(MCU_MPU_REGIONS)) -DTRACE_CPU_MHZ=25 -DSYSTEM_CLOCK=25000000 \
             -DTRACE_CLOCK_ADDR=0x40028018u -DTRACE_CLOCK_MHZ=25
CAN_DEFS   = -DBLOB_CAN_SIM
IO_DEFS    = -DBLOB_IO_SIM

# a processor fault is recorded and the chip restarts (docs/lifecycle.md "A crash")
BOARD_CRASH       = $(BOARD_COMMON)/mpu.c $(BOARD_COMMON)/crash.c $(BOARD_COMMON)/sys_reset.c
BOARD_DIAG        = $(BOARD_DIR)/diag_board.c
BOARD_BSP_THREADX = $(BOARD_COMMON)/crt0.S $(BOARD_DIR)/vectors_sim.S $(BOARD_DIAG) \
                    $(BOARD_COMMON)/tx_initialize_low_level.S $(BOARD_COMMON)/tx_switch.c $(BOARD_COMMON)/weak_irq.c $(BOARD_CRASH) \
                    $(BOARD_DIR)/board.c
BOARD_BSP_BARE    = $(BOARD_COMMON)/startup.c $(BOARD_CRASH) $(BOARD_DIR)/board.c
BOARD_LD_THREADX  = $(BOARD_DIR)/threadx.ld
BOARD_LD_BARE     = $(BOARD_DIR)/bare.ld
BOARD_FLASH       = $(BOARD_DIR)/flash_sim.c
# code starts at address 0 here, and only an image that is not itself there can close it (mpu_map.h)
BOARD_BEHIND_BOOT_DEFS = -DBOARD_BEHIND_BOOT
BOARD_CAN_GLUE    = $(BOARD_DIR)/comm_glue_sim.c
# the hardware watchdog (boards/common/watch.h), in the images of a node whose [watchdog] is on
BOARD_WATCHDOG    = $(BOARD_DIR)/watchdog.c
BOARD_INCS        = -I$(BOARD_DIR) -I$(BOARD_COMMON) -include $(BOARD_COMMON)/board.h
