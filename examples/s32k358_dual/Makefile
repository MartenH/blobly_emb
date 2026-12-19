# FRDM-A-S32K358 two-core image (S32K358 port, PR 3): CM7_0 starts CM7_2, and the two talk through
# the board's shared window and ring each other's doorbell (cm7_0/main.v, cm7_2/main.v; dual.h
# names the cells). Two hand-written images, one per core, flashed together. Temporary: PR 5's
# generated owner and satellite replace it.
#
# Pipeline, per image: V -freestanding (main.v) -> C -> arm-none-eabi-gcc links it with its core's
# board files (boards/s32k358frdm: BOARD_BSP_BARE and bare.ld for CM7_0, BOARD_BSP_SAT_BARE,
# BOARD_DEFS_SAT and bare_cm7_2.ld for CM7_2).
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

# The board (clock bring-up, IVT, reset entry, startup, the second core's lists, linker scripts,
# J-Link devices and flash range) comes from boards/$(BOARD).
BOARD := s32k358frdm
include $(REPO)/boards/$(BOARD)/board.mk
# repo tools are built once into bin/ and run from there, never `v run` (tools/tools.mk, #333)
include $(REPO)/tools/tools.mk

INCS       = $(CMSIS) $(BOARD_INCS)
CFLAGS     = $(MCU) -ffreestanding $(OPT) $(CDBG) -ffunction-sections -fdata-sections $(INCS) $(BOARD_DEFS)
CFLAGS_SAT = $(MCU_SAT) -ffreestanding $(OPT) $(CDBG) -ffunction-sections -fdata-sections $(INCS) $(BOARD_DEFS_SAT)
LINK       = -nostartfiles --specs=nano.specs --specs=nosys.specs -Wl,--gc-sections
JLINK      = $(REPO)/scripts/jlink.sh --device $(JLINK_DEVICE) --range $(JLINK_FLASH_RANGE)

BUILD    = build
CSRC     = $(BUILD)/cm7_0.c $(BOARD_BSP_BARE)
CSRC_SAT = $(BUILD)/cm7_2.c $(BOARD_BSP_SAT_BARE)

all: $(BUILD)/cm7_0.elf $(BUILD)/cm7_2.elf

# 1) transpile each main.v to freestanding C (-enable-globals: the SWD-read globals). Run from the
#    repo root so `import osal.vrt` resolves via `.`.
# how V is run for it — also its signature (tools/tools.mk v_sign)
TRANSPILE_FLAGS = $(VDBG) -freestanding -bare-builtin-dir osal/vrt/bare -arch arm32 -target-libc-headers -gc none -no-bounds-checking -enable-globals -path "@vlib|@vmodules|."
$(BUILD)/cm7_0.c: cm7_0/main.v $(call v_unrecorded,$(BUILD)/cm7_0.c) $(call v_sign,$(BUILD)/cm7_0.c,$(TRANSPILE_FLAGS)) | $(BUILD)
	cd $(REPO) && $(V) $(TRANSPILE_FLAGS) $(call v_dump,$@) -o examples/$(NAME)/$@ examples/$(NAME)/cm7_0/main.v
	$(call v_deps,$@)
	$(REPO)/scripts/lint_vinit.sh $@
$(BUILD)/cm7_2.c: cm7_2/main.v $(call v_unrecorded,$(BUILD)/cm7_2.c) $(call v_sign,$(BUILD)/cm7_2.c,$(TRANSPILE_FLAGS)) | $(BUILD)
	cd $(REPO) && $(V) $(TRANSPILE_FLAGS) $(call v_dump,$@) -o examples/$(NAME)/$@ examples/$(NAME)/cm7_2/main.v
	$(call v_deps,$@)
	$(REPO)/scripts/lint_vinit.sh $@
# what V compiled into them (tools/tools.mk v_deps)
-include $(BUILD)/cm7_0.c.d
-include $(BUILD)/cm7_2.c.d

# 2) cross-compile + link each: V output + its core's reset entry, startup and board files. dual.h,
#    which both include, is in the compiler's record like every other header.
ELF_CMD     = $(CC) $(CFLAGS) -T $(BOARD_LD_BARE) $(LINK) $(CSRC)
ELF_CMD_SAT = $(CC) $(CFLAGS_SAT) -T $(BOARD_LD_SAT_BARE) $(LINK) $(CSRC_SAT)
$(BUILD)/cm7_0.elf: $(CSRC) $(BOARD_LD_BARE) $(call c_unrecorded,$(BUILD)/cm7_0.elf) $$(call c_sign,$$@,$$(ELF_CMD)) | $(BUILD)
	$(call c_build,$(ELF_CMD))
	$(SIZE) $@
$(BUILD)/cm7_2.elf: $(CSRC_SAT) $(BOARD_LD_SAT_BARE) $(call c_unrecorded,$(BUILD)/cm7_2.elf) $$(call c_sign,$$@,$$(ELF_CMD_SAT)) | $(BUILD)
	$(call c_build,$(ELF_CMD_SAT))
	$(SIZE) $@
-include $(BUILD)/cm7_0.elf.d
-include $(BUILD)/cm7_2.elf.d

$(BUILD):
	mkdir -p $(BUILD)

# Through scripts/jlink.sh only: it loads ELFs whose every segment lies in the board's flash range
# (never UTEST's OTP) on a chip it has read as an S32K358, both in one CM7_0 session, and reads the
# log rather than trusting JLinkExe's exit status. BLOB_S32K358_SERIAL names the probe.
flash: $(BUILD)/cm7_0.elf $(BUILD)/cm7_2.elf
	$(JLINK) flash $(BUILD)/cm7_0.elf $(BUILD)/cm7_2.elf

# a GDB server for CM7_0 on localhost:2331 (SEGGER's default port), or for CM7_2 on 2341;
# `make gdb` and `make gdb-cm7-2` attach to them
gdbserver:
	$(JLINK) gdbserver

gdbserver-cm7-2:
	$(JLINK) gdbserver --core m7_2

# Attach only: no `load`, which would write flash around jlink.sh's checks (`make flash` loads).
gdb: $(BUILD)/cm7_0.elf
	$(GDB) $< -ex "target remote :2331"

gdb-cm7-2: $(BUILD)/cm7_2.elf
	$(GDB) $< -ex "target remote :2341"

debug:
	$(MAKE) clean
	$(MAKE) DEBUG=1 all

clean:
	rm -rf $(BUILD)

.PHONY: all flash gdbserver gdbserver-cm7-2 gdb gdb-cm7-2 debug clean

# a failed recipe (the vinit lint) must not leave its half-made target: GNU make only
# deletes targets on error when asked (make manual, Errors in Recipes)
.DELETE_ON_ERROR:
