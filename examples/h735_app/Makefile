# STM32H735G-DK bare-metal FB + Loom + telemetry showcase — GENERATED from ecu.toml.
# Pipeline: loom2v (ecu.toml + [target] baremetal -> gen/ports/sig) -> V -freestanding
# -> C -> arm-none-eabi-gcc links it with the board bring-up, startup, and the CAN
# backend (driver/can, -DBLOB_CAN_FDCAN). Unlike the host examples there is no COM
# bridge (all signals are partition-local) and no cfg2v/dbc2cfg step — the single-core
# target emitter's gen/loom_gen.v is self-contained.
# Needs: arm-none-eabi-gcc (+ newlib), CMSIS headers (make -C ../.. deps), a flasher.

CROSS   ?= arm-none-eabi-
CC       = $(CROSS)gcc
OBJCOPY  = $(CROSS)objcopy
SIZE     = $(CROSS)size
GDB      = $(CROSS)gdb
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

# The board (clock/I-cache bring-up, startup, FDCAN timing, linker script) comes from
# boards/$(BOARD) — MCU/CMSIS/BOARD_DEFS/CAN_DEFS/BOARD_BSP_BARE/BOARD_LD_BARE.
BOARD := h735dk
include $(REPO)/boards/$(BOARD)/board.mk
# repo tools are built once into bin/ and run from there, never `v run` (tools/tools.mk, #333)
include $(REPO)/tools/tools.mk

INCS = $(CMSIS) $(BOARD_INCS) -I$(REPO)/driver/can
CFLAGS   = $(MCU) -ffreestanding $(OPT) $(CDBG) -ffunction-sections -fdata-sections $(INCS) \
           $(BOARD_DEFS) $(CAN_DEFS)
LDFLAGS  = $(MCU) -T $(BOARD_LD_BARE) -Lgen -nostartfiles --specs=nano.specs --specs=nosys.specs \
           -Wl,--gc-sections -Wl,-Map=$(BUILD)/app.map
OOCD_CFG = -f interface/stlink.cfg -f target/stm32h7x.cfg

BUILD    = build
CSRC     = $(BUILD)/app.c $(BOARD_BSP_BARE) $(REPO)/driver/can/can_backend.c

all: $(BUILD)/app.bin

# 0) generate the single-core target (sig/ports/gen) from ecu.toml via loom2v.
#    [target] baremetal in ecu.toml selects the inline, no-spawn, DWT-timebase emitter.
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

# 2) cross-compile + link: V output + startup + board shim + CAN backend
ELF_CMD = $(CC) $(CFLAGS) $(LDFLAGS) $(CSRC)
$(BUILD)/app.elf: $(CSRC) $(BOARD_LD_BARE) $(call c_unrecorded,$(BUILD)/app.elf) $$(call c_sign,$$@,$$(ELF_CMD)) | $(BUILD)
	$(call c_build,$(ELF_CMD))
	$(SIZE) $@
-include $(BUILD)/app.elf.d

# 3) raw binary for the flasher
$(BUILD)/app.bin: $(BUILD)/app.elf
	$(OBJCOPY) -O binary $< $@

$(BUILD):
	mkdir -p $(BUILD)

# onboard ST-LINK-V3E. (WSL: attach via usbipd, or flash the .bin from Windows.)
# The reset stops the hardware watchdog of the image before this one, which the new one does not feed.
flash: $(BUILD)/app.bin
	st-flash write $(BUILD)/app.bin 0x08000000
	st-flash reset

debug:
	$(MAKE) clean
	$(MAKE) DEBUG=1 all

gdbserver:
	openocd $(OOCD_CFG)

gdb: $(BUILD)/app.elf
	$(GDB) $< -ex "target extended-remote :3333" -ex "load" -ex "break blob_entry" -ex "continue"

clean:
	rm -rf $(BUILD) gen ports sig bin

.PHONY: all gen flash debug gdbserver gdb clean

# a failed recipe (the vinit lint) must not leave its half-made target: GNU make only
# deletes targets on error when asked (make manual, Errors in Recipes)
.DELETE_ON_ERROR:
