# FRDM-A-S32K358 ThreadX node, CM7_0's image — GENERATED from ecu.toml: one FB thread, the comm
# thread on FlexCAN0, CpuLoad telemetry, the trace recorder, the shell and a diagnostic server.
# The node's other image, CM7_2's, is ../s32k358_cm7_2_app, which this ecu.toml's loom2v run also
# generates; this image starts that core, so `make flash` loads both.
# Pipeline: loom2v (ecu.toml + [target] threadx -> gen/ports/sig) -> V -freestanding -> C ->
# arm-none-eabi-gcc links it with the board's ThreadX bring-up (boards/s32k358frdm: reset.S, the
# IVT, the vector table, threadx.ld), the glue loom2v lists (gen/loom_build.mk), the CAN backend
# (driver/can, -DBLOB_CAN_FLEXCAN) and the ThreadX kernel.
#
# Needs: arm-none-eabi-gcc (+ newlib), ThreadX and the headers (make -C ../.. deps, which fetches
# hal_nxp's S32K358 set); flash and gdbserver need a J-Link and BLOB_S32K358_SERIAL
# (scripts/jlink.sh).
CROSS   ?= arm-none-eabi-
CC       = $(CROSS)gcc
AR       = $(CROSS)ar
SIZE     = $(CROSS)size
OBJCOPY  = $(CROSS)objcopy
GDB     ?= gdb-multiarch
V       ?= v
REPO     = ../..
NAME    := $(notdir $(CURDIR))
TX       = $(REPO)/third_party/threadx
PORT     = $(TX)/ports/cortex_m7/gnu

# The board (clock bring-up, IVT, reset entry, vectors, FlexCAN timing, linker script, J-Link
# device and flash range) comes from boards/$(BOARD) — MCU/CMSIS/BOARD_DEFS/CAN_DEFS/IO_DEFS/
# BOARD_BSP_THREADX/BOARD_LD_THREADX/JLINK_*.
BOARD := s32k358frdm
include $(REPO)/boards/$(BOARD)/board.mk
# repo tools are built once into bin/ and run from there, never `v run` (tools/tools.mk, #333)
include $(REPO)/tools/tools.mk

# FlexCAN1, CM7_2's bus, is wired to nothing on this board: it hears its own frames inside the chip
# (driver/can/can_flexcan.c BLOB_FLEXCAN_LOOPBACK, a bit a controller), and this image, which sets the
# clocks of both, is told so. LOOPBACK=1: so does FlexCAN0, for a bench with nothing wired to J15
# (LOOPBACK=1 ./bench_test.sh --flash)
ifeq ($(LOOPBACK),1)
  CAN_DEFS += -DBLOB_FLEXCAN_LOOPBACK=3u
else
  CAN_DEFS += -DBLOB_FLEXCAN_LOOPBACK=2u
endif

# BOARD_ENTRY: crt0 jumps into the generated V image's blob_entry.
# TRACE_SWITCHES: every thread switch and interrupt calls the trace recorder
# (boards/common/trace_hooks.c), which is what [trace] level = "all" and the core's load
# figure read.
CFLAGS  = $(MCU) -Os -g -ffreestanding -ffunction-sections -fdata-sections \
          $(BOARD_DEFS) -DBOARD_ENTRY=blob_entry -DTRACE_SWITCHES $(CAN_DEFS) $(IO_DEFS) \
          -I. -Igen $(BOARD_INCS) -I$(REPO)/driver/can \
          -I$(PORT)/inc -I$(TX)/common/inc $(CMSIS)
LDFLAGS = $(MCU) -T $(BOARD_LD_THREADX) -Lgen -nostartfiles -Wl,--gc-sections \
          --specs=nano.specs --specs=nosys.specs -Wl,-Map=$(BUILD)/app.map
JLINK   = $(REPO)/scripts/jlink.sh --device $(JLINK_DEVICE) --range $(JLINK_FLASH_RANGE)

BUILD    = build
TX_A     = $(BUILD)/tx.a
TX_CMD   = $(CC) $(CFLAGS)
TX_ASM   = $(wildcard $(PORT)/src/*.S)
TX_C     = $(filter-out %/tx_misra.c,$(wildcard $(TX)/common/src/*.c))
TX_OBJ   = $(patsubst $(PORT)/src/%.S,$(BUILD)/tx/%.o,$(TX_ASM)) \
           $(patsubst $(TX)/common/src/%.c,$(BUILD)/tx/%.o,$(TX_C))

# board bring-up + the glue the generated code declares + the trace recorder's hooks
BSP = $(BOARD_BSP_THREADX) $(LOOM_GLUE_SRCS) $(REPO)/boards/common/trace_hooks.c $(LOOM_FAULT_SRCS)

all: $(BUILD)/app.elf

# 0) generate the ThreadX target (gen/ports/sig) from ecu.toml via loom2v.
GEN = gen/loom_gen.v ports/ports_gen.v sig/signals_gen.v
gen: gen/.stamp
gen/.stamp: ecu.toml bus.dbc $(wildcard app/*.v) $(TOOL_ecucheck) $(TOOL_dbc2cfg) $(TOOL_loom2v)
	@mkdir -p gen ports sig
	cd $(REPO) && $(TOOL_ecucheck) examples/$(NAME)/ecu.toml
	cd $(REPO) && $(TOOL_dbc2cfg) examples/$(NAME)/bus.dbc examples/$(NAME)/gen/dbc_gen.v
	cd $(REPO) && $(TOOL_loom2v) examples/$(NAME)/ecu.toml examples/$(NAME)/bus.dbc \
	  examples/$(NAME)/sig/signals_gen.v examples/$(NAME)/ports/ports_gen.v examples/$(NAME)/gen/loom_gen.v \
	  examples/$(NAME)/gen/trace-manifest.csv
	@touch gen/.stamp

# loom's fixed Scheduler tables, right-sized to this image's real handler count.
# (not for clean, which would otherwise regenerate everything before deleting it)
# behind its bootloader ([boot]: boot/boot.mk, included by gen/loom_build.mk): the application's
# files here are app.*, and CM7_2's image goes in with the boot image and the application's
BOOT_APP := app
BOOT_FLASH_EXTRA = $(SAT)/build/app.elf
ifneq ($(MAKECMDGOALS),clean)
-include gen/loom_build.mk
endif
# remade by gen: make restarts and rereads it, so a first build sees LOOM_VDEFS / LOOM_GLUE_SRCS
gen/loom_build.mk: gen/.stamp ;

# 1) transpile the V stack to freestanding C (-enable-globals for the ThreadX TCB/stack statics).
# how V is run for it — also its signature (tools/tools.mk v_sign)
TRANSPILE_FLAGS = -freestanding -bare-builtin-dir osal/vrt/bare -arch arm32 -target-libc-headers -gc none -no-bounds-checking -enable-globals $(LOOM_VDEFS) -path "@vlib|@vmodules|.|examples/$(NAME)"
$(BUILD)/app.c: main.v gen/.stamp $(call v_unrecorded,$(BUILD)/app.c) $(call v_sign,$(BUILD)/app.c,$(TRANSPILE_FLAGS)) | $(BUILD)
	cd $(REPO) && $(V) $(TRANSPILE_FLAGS) $(call v_dump,$@) -o examples/$(NAME)/$(BUILD)/app.c examples/$(NAME)/main.v
	$(call v_deps,$@)
	$(REPO)/scripts/lint_vinit.sh $@
# what V compiled into it (tools/tools.mk v_deps)
-include $(BUILD)/app.c.d

# 2) ThreadX kernel objects.
$(BUILD)/tx/%.o: $(PORT)/src/%.S $$(call c_unrecorded,$$@) $$(call c_sign,$(BUILD)/tx,$$(TX_CMD))
	@mkdir -p $(BUILD)/tx
	$(call c_object,$(TX_CMD))
$(BUILD)/tx/%.o: $(TX)/common/src/%.c $$(call c_unrecorded,$$@) $$(call c_sign,$(BUILD)/tx,$$(TX_CMD))
	@mkdir -p $(BUILD)/tx
	$(call c_object,$(TX_CMD))
$(TX_A): $(TX_OBJ) $$(call c_sign,$$@,$$(AR_CMD))
	$(call c_archive,$(AR_CMD))
-include $(call c_records,$(TX_OBJ))

# 3) cross-compile + link: generated app.c + board bring-up + the CAN backend + ThreadX. No
# driver/io backend: this board has none, and the image has no io points.
ELF_CMD = $(CC) $(CFLAGS) $(LDFLAGS) $(BUILD)/app.c $(BSP) $(REPO)/driver/can/can_backend.c $(TX_A)
$(BUILD)/app.elf: $(BUILD)/app.c $(BSP) $(REPO)/driver/can/can_backend.c $(TX_A) $(BOARD_LD_THREADX) $(call c_unrecorded,$(BUILD)/app.elf) $$(call c_sign,$$@,$$(ELF_CMD))
	$(call c_build,$(ELF_CMD))
	$(SIZE) $@
	$(REPO)/scripts/check_app_reach.sh $@
-include $(BUILD)/app.elf.d

$(BUILD)/app.bin: $(BUILD)/app.elf
	$(OBJCOPY) -O binary $< $@

$(BUILD):
	mkdir -p $(BUILD)

# Through scripts/jlink.sh only: it loads ELFs whose every segment lies in the board's flash range
# (never UTEST's OTP) on a chip it has read as an S32K358, both in one CM7_0 session, and reads the
# log rather than trusting JLinkExe's exit status. BLOB_S32K358_SERIAL names the probe. Both
# images, from one generator run: the layout handshake refuses a pair that is not.
SAT = ../s32k358_cm7_2_app
sat:
	$(MAKE) -C $(SAT)
# behind its bootloader ([boot]: boot/boot.mk, included by gen/loom_build.mk) the boot manager goes
# in with the IVT and the application to its slot, CM7_2's image beside them (BOOT_FLASH_EXTRA);
# standalone, the application is the image with the IVT
boot-flash: sat
ifeq ($(BOOT_ON),1)
flash: boot-flash
else
flash: $(BUILD)/app.elf sat
	$(JLINK) flash $(BUILD)/app.elf $(SAT)/build/app.elf
endif

# a GDB server for CM7_0 on localhost:2331 (SEGGER's default port); `make gdb` attaches to it
# (CM7_2's: make -C $(SAT) gdbserver)
gdbserver:
	$(JLINK) gdbserver

# Attach only: no `load`, which would write flash around jlink.sh's checks (`make flash` loads).
gdb: $(BUILD)/app.elf
	$(GDB) $< -ex "target remote :2331"

clean:
	rm -rf $(BUILD) gen ports sig bin

.PHONY: all gen flash sat gdbserver gdb clean

# a failed recipe (the vinit lint) must not leave its half-made target: GNU make only
# deletes targets on error when asked (make manual, Errors in Recipes)
.DELETE_ON_ERROR:
