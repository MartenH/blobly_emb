# boards/linux — a board that is this PC: each core a process on a CPU of its own, with ThreadX on the
# port in osal/txport_linux, so it has preemptive threads and interrupts and the cores run at the same time
# (docs/threadx-linux-port.md). The images are 32-bit programs, so their data has the sizes it has on a
# Cortex-M. examples/linux_two_core and linux_eth are nodes on it.
BOARD_DIR    := $(REPO)/boards/linux
BOARD_COMMON := $(REPO)/boards/common
TX_LINUX     := $(REPO)/osal/txport_linux
# for a Makefile whose usual board is another one (`make linux` in examples/system_full/nodes/h755_node and examples/h723_someip)
CROSS        :=
PORT         := $(TX_LINUX)
NX_PORT      := $(REPO)/third_party/netxduo/ports/linux/gnu

BOARD_LDFLAGS = -no-pie -Wl,--gc-sections -lrt

# hidden: a V function named as one of the C library's must not take that one's place in it
MCU        = -m32 -msse2 -mfpmath=sse -fvisibility=hidden
# make ASAN=1: the images, their V code by its own lines (v -g), under AddressSanitizer (docs/threadx-linux-port.md)
ASAN ?=
ifneq ($(ASAN),)
MCU += -fsanitize=address -fno-omit-frame-pointer
endif
MCU_EXCLUSIVES := 1
# The image's V code brings a C library's names for an image that has none (osal/vrt): the program's
# own C library keeps its (and V's `error` is no glibc `error`). TRACE_CPU_MHZ: the trace counts nanoseconds (linux_board.h).
BOARD_DEFS = -DBLOB_LINUX -D_GNU_SOURCE -DMCU_EXCLUSIVES=$(MCU_EXCLUSIVES) -DTRACE_CPU_MHZ=1000 \
             -DTX_TIMER_TICKS_PER_SECOND=1000 -DTX_INCLUDE_USER_DEFINE_FILE -Dmain=blob_v_main -Dexit=blob_v_exit -Dgetenv=blob_v_getenv \
             -Dsetenv=blob_v_setenv -Dmalloc=blob_v_malloc -Dcalloc=blob_v_calloc -Drealloc=blob_v_realloc -Dfree=blob_v_free \
             -Derror=blob_v_error -DBOOT_NONE
CAN_DEFS   = -DBLOB_CAN_LINUX
IO_DEFS    = -DBLOB_IO_SIM
# a core is a process, which Linux may keep waiting: the main core gives the other one longer than on a chip
BOARD_DEFS += -DWATCH_CORE_LEAST_MS=1000
# no boot manager: boot/boot.mk builds none, and boards/common/boot_handoff.c refuses the hand-over to it
BOARD_BOOT := none

# a processor fault is recorded and the chip restarts (docs/lifecycle.md "A crash")
BOARD_CRASH       = $(BOARD_COMMON)/crash.c $(BOARD_DIR)/crash_signal.c $(BOARD_DIR)/sys_reset.c
BOARD_DIAG        = $(BOARD_DIR)/diag_board.c
BOARD_BSP_THREADX = $(TX_LINUX)/tx_linux.c $(BOARD_COMMON)/tx_switch.c $(BOARD_DIR)/tick.c $(BOARD_DIR)/board.c $(BOARD_DIAG) $(BOARD_COMMON)/weak_irq.c $(BOARD_CRASH)
BOARD_FLASH       = $(BOARD_DIR)/flash_linux.c
BOARD_CAN_GLUE    = $(BOARD_DIR)/comm_glue_linux.c
# the hardware watchdog (boards/common/watch.h), in the images of a node whose [watchdog] is on
BOARD_WATCHDOG    = $(BOARD_DIR)/watchdog.c
BOARD_APP_CALL    = $(BOARD_DIR)/app_call_linux.c
BOARD_INCS        = -I$(BOARD_DIR) -I$(BOARD_COMMON) -I$(TX_LINUX) -include $(BOARD_COMMON)/board.h -include $(BOARD_DIR)/linux_board.h

# the other core: another process, with another image
MCU_SAT               = $(MCU)
BOARD_DEFS_SAT        = $(BOARD_DEFS) -DBOARD_SATELLITE
BOARD_BSP_SAT_THREADX = $(TX_LINUX)/tx_linux.c $(BOARD_COMMON)/tx_switch.c $(BOARD_DIR)/tick.c $(BOARD_DIR)/board.c $(BOARD_COMMON)/weak_irq.c $(BOARD_CRASH)
BOARD_XCORE_OWNER     = $(BOARD_COMMON)/xcore_owner.c $(BOARD_DIR)/xcore_release.c
BOARD_XCORE_SAT       = $(BOARD_COMMON)/xcore_sat.c
BOARD_DOORBELL        = $(BOARD_DIR)/doorbell.c
# a bus is a socket, which any core's process can hold (docs/multi-image.md "A bus on the second core")
BOARD_SAT_CAN         = 1
