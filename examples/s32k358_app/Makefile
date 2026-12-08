# FRDM-A-S32K358 bare-metal FB + Loom + telemetry + trace — GENERATED from ecu.toml (S32K358 port,
# PR 2): examples/h735_app on the S32K358. Pipeline: loom2v (ecu.toml + [target] baremetal ->
# gen/ports/sig) -> V -freestanding -> C -> arm-none-eabi-gcc links it with the board's pre-C reset
# entry, IVT, startup and bring-up (boards/s32k358frdm) and the CAN backend (driver/can,
# -DBLOB_CAN_FLEXCAN). No COM bridge (all signals are partition-local) and no cfg2v/dbc2cfg step:
# the single-core target emitter's gen/loom_gen.v is self-contained.
#
# Needs: arm-none-eabi-gcc (+ newlib) and the headers (make -C ../.. deps-cmsis, which fetches
# hal_nxp's S32K358 set); flash and gdbserver need a J-Link and BLOB_S32K358_SERIAL
# (scripts/jlink.sh).

CROSS   ?= arm-none-eabi-
CC       = $(CROSS)gcc
SIZE     = $(CROSS)size
GDB     ?= gdb-multiarch
V       ?= v
REPO     = ../..
NAME    := $(notdir $(CURDIR))

ifeq ($(DEBUG),1)
  OPT  = -Og
  CDBG = -g3
else
  OPT  = -Os
  CDBG =
endif
VDBG ?=

# The board (clock bring-up, IVT, reset entry, startup, FlexCAN timing, linker script, J-Link
# device and flash range) comes from boards/$(BOARD) — MCU/CMSIS/BOARD_DEFS/CAN_DEFS/
# BOARD_BSP_BARE/BOARD_LD_BARE/JLINK_*.
BOARD := s32k358frdm
include $(REPO)/boards/$(BOARD)/board.mk
# repo tools are built once into bin/ and run from there, never `v run` (tools/tools.mk, #333)
include $(REPO)/tools/tools.mk

INCS     = $(CMSIS) $(BOARD_INCS) -I$(REPO)/driver/can
CFLAGS   = $(MCU) -ffreestanding $(OPT) $(CDBG) -ffunction-sections -fdata-sections $(INCS) \
           $(BOARD_DEFS) $(CAN_DEFS)
LDFLAGS  = $(MCU) -T $(BOARD_LD_BARE) -nostartfiles --specs=nano.specs --specs=nosys.specs \
           -Wl,--gc-sections -Wl,-Map=$(BUILD)/app.map
JLINK    = $(REPO)/scripts/jlink.sh --device $(JLINK_DEVICE) --range $(JLINK_FLASH_RANGE)

BUILD    = build
CSRC     = $(BUILD)/app.c $(BOARD_BSP_BARE) $(REPO)/driver/can/can_backend.c

all: $(BUILD)/app.elf

# 0) generate the single-core target (sig/ports/gen) from ecu.toml via loom2v.
#    [target] baremetal in ecu.toml selects the inline, no-spawn superloop emitter.
GEN = gen/loom_gen.v ports/ports_gen.v sig/signals_gen.v
gen: gen/.stamp
# Regenerate when the config, the FBs, OR the generator itself changes.
gen/.stamp: ecu.toml bus.dbc $(wildcard app/*.v) $(TOOL_ecucheck) $(TOOL_loom2v)
	@mkdir -p gen ports sig
	cd $(REPO) && $(TOOL_ecucheck) examples/$(NAME)/ecu.toml
	cd $(REPO) && $(TOOL_loom2v) examples/$(NAME)/ecu.toml examples/$(NAME)/bus.dbc \
	  examples/$(NAME)/sig/signals_gen.v examples/$(NAME)/ports/ports_gen.v examples/$(NAME)/gen/loom_gen.v \
	  examples/$(NAME)/gen/trace-manifest.csv
	@touch gen/.stamp

# 1) transpile the V stack (main + generated gen/ports/sig + app + loom/telem/trace/can) to
#    freestanding C (-enable-globals: the trace module + ring live in __global). Run from
#    the repo root so `import loom/comm.telem/driver.can` resolve via `.` and the local
#    `import gen/app/ports/sig` via examples/$(NAME).
# how V is run for it — also its signature (tools/tools.mk v_sign)
TRANSPILE_FLAGS = $(VDBG) -freestanding -bare-builtin-dir osal/vrt/bare -arch arm32 -target-libc-headers -gc none -no-bounds-checking -enable-globals -path "@vlib|@vmodules|.|examples/$(NAME)"
$(BUILD)/app.c: main.v gen/.stamp $(call v_unrecorded,$(BUILD)/app.c) $(call v_sign,$(BUILD)/app.c,$(TRANSPILE_FLAGS)) | $(BUILD)
	cd $(REPO) && $(V) $(TRANSPILE_FLAGS) $(call v_dump,$@) -o examples/$(NAME)/$(BUILD)/app.c examples/$(NAME)/main.v
	$(call v_deps,$@)
	$(REPO)/scripts/lint_vinit.sh $@
# what V compiled into it (tools/tools.mk v_deps)
-include $(BUILD)/app.c.d

# 2) cross-compile + link: V output + reset entry + IVT + startup + board + CAN backend
ELF_CMD = $(CC) $(CFLAGS) $(LDFLAGS) $(CSRC)
$(BUILD)/app.elf: $(CSRC) $(BOARD_LD_BARE) $(call c_unrecorded,$(BUILD)/app.elf) $$(call c_sign,$$@,$$(ELF_CMD)) | $(BUILD)
	$(call c_build,$(ELF_CMD))
	$(SIZE) $@
-include $(BUILD)/app.elf.d

$(BUILD):
	mkdir -p $(BUILD)

# Through scripts/jlink.sh only: it loads an ELF whose every segment lies in the board's flash range
# (never UTEST's OTP) on a chip it has read as an S32K358, and reads the log rather than trusting
# JLinkExe's exit status. BLOB_S32K358_SERIAL names the probe.
flash: $(BUILD)/app.elf
	$(JLINK) flash $(BUILD)/app.elf

# a GDB server for CM7_0 on localhost:2331 (SEGGER's default port); `make gdb` attaches to it
gdbserver:
	$(JLINK) gdbserver

# Attach only: no `load`, which would write flash around jlink.sh's checks (`make flash` loads).
gdb: $(BUILD)/app.elf
	$(GDB) $< -ex "target remote :2331"

debug:
	$(MAKE) clean
	$(MAKE) DEBUG=1 all

clean:
	rm -rf $(BUILD) gen ports sig bin

.PHONY: all gen flash gdbserver gdb debug clean

# a failed recipe (the vinit lint) must not leave its half-made target: GNU make only
# deletes targets on error when asked (make manual, Errors in Recipes)
.DELETE_ON_ERROR:
