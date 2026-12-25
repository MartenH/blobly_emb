# boards/linux — a board that is a Linux process per core: an image of a two-core ThreadX node, compiled for
# the PC (i386, so its data has a Cortex-M's sizes and the shared window its address) from the C the
# board's image is compiled from. ThreadX runs on the port in osal/txport_linux, so each core has its
# preemptive threads and its interrupts, and the cores run at the same time (docs/threadx-linux-port.md).
#
# Its memory map is another board's, the S32K358's: MAP_DIR has the bootmap.h and xcore.h it reads
# (board.c puts memory at their addresses). boards/linux/Makefile builds
# and runs a node:
#     make -C boards/linux run            # examples/s32k358_threadx and its satellite
#
# An example's Makefile states the cross compiler and the linker flags after this file is read:
# hence the overrides.
BOARD_DIR    := $(REPO)/boards/linux
BOARD_COMMON := $(REPO)/boards/common
MAP_DIR      := $(REPO)/boards/s32k358frdm
TX_LINUX     := $(REPO)/osal/txport_linux

override CROSS   :=
override PORT     = $(TX_LINUX)
override LDFLAGS  = $(MCU) -no-pie -Wl,--gc-sections -lrt

# hidden: a V function named as one of the C library's must not take that one's place in it
MCU        = -m32 -msse2 -mfpmath=sse -fvisibility=hidden
CMSIS      =
MCU_EXCLUSIVES := 1
# The image's V code brings a C library's names for an image that has none (osal/vrt): the program's
# own C library keeps its (and V's `error` is no glibc `error`). TRACE_CPU_MHZ: the trace counts nanoseconds (linux_board.h).
BOARD_DEFS = -DBLOB_LINUX -D_GNU_SOURCE -DMCU_EXCLUSIVES=$(MCU_EXCLUSIVES) -DTRACE_CPU_MHZ=1000 \
             -DTX_TIMER_TICKS_PER_SECOND=1000 -Dmain=blob_v_main -Dexit=blob_v_exit -Dgetenv=blob_v_getenv \
             -Dsetenv=blob_v_setenv -Dmalloc=blob_v_malloc -Dcalloc=blob_v_calloc -Drealloc=blob_v_realloc -Dfree=blob_v_free \
             -Derror=blob_v_error
CAN_DEFS   = -DBLOB_CAN_LINUX
IO_DEFS    =

BOARD_DIAG        = $(BOARD_DIR)/diag_board.c
BOARD_BSP_THREADX = $(TX_LINUX)/tx_linux.c $(BOARD_DIR)/board.c $(BOARD_DIAG) $(BOARD_COMMON)/weak_irq.c
BOARD_LD_THREADX  =
BOARD_FLASH       = $(BOARD_DIR)/flash_linux.c
BOARD_CAN_GLUE    = $(BOARD_DIR)/comm_glue_linux.c
BOARD_INCS        = -I$(BOARD_DIR) -I$(BOARD_COMMON) -I$(TX_LINUX) -I$(MAP_DIR) -include $(BOARD_COMMON)/board.h -include $(BOARD_DIR)/linux_board.h

# the other core: another process, with another image
MCU_SAT               = $(MCU)
BOARD_DEFS_SAT        = $(BOARD_DEFS) -DBOARD_SATELLITE
BOARD_BSP_SAT_THREADX = $(TX_LINUX)/tx_linux.c $(BOARD_DIR)/board.c $(BOARD_COMMON)/weak_irq.c
BOARD_LD_SAT_THREADX  =
BOARD_XCORE_OWNER     = $(BOARD_COMMON)/xcore_owner.c $(BOARD_DIR)/xcore_release.c
BOARD_XCORE_SAT       = $(BOARD_COMMON)/xcore_sat.c
