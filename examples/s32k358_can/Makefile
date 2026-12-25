# FRDM-A-S32K358 CAN check image (S32K358 port, PR 2): PR 1's bring-up image — CM7_0 at 240 MHz
# blinking D16, read over SWD while it runs — with FlexCAN0 open on J15, echoing frames and
# answering a small control protocol a tester drives (main.v; test/*.lua in blobly_net). Pipeline:
# V -freestanding (main.v) -> C -> arm-none-eabi-gcc links it with the board's pre-C reset entry,
# IVT, startup and bring-up (boards/s32k358frdm) and the FlexCAN backend (driver/can,
# -DBLOB_CAN_FLEXCAN). No generation step: hand-written, so it can close, open and stall the
# channel on command, which a generated image does not.
#
# Beside it, `make excl-probe`: a C-only image that asks the chip whether LDREXB/STREXB work in
# SRAM and DTCM (plan D18). It is never part of `all`, so the cross job never builds it, and its
# output sits in build/probe/, where the job's build/*.elf gates do not look: it carries the very
# instructions scripts/check_exclusives.sh refuses, on purpose.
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
# FlexCAN1 and FlexCAN2, which the board wires to nothing, in internal loopback (can_flexcan.c, a bit
# a controller) for main.v's loop_check; board.c opens their gates by the same mask. FlexCAN0 is on J15
CAN_DEFS += -DBLOB_FLEXCAN_LOOPBACK=6u
# repo tools are built once into bin/ and run from there, never `v run` (tools/tools.mk, #333)
include $(REPO)/tools/tools.mk

INCS     = $(CMSIS) $(BOARD_INCS) -I$(REPO)/driver/can
CFLAGS   = $(MCU) -ffreestanding $(OPT) $(CDBG) -ffunction-sections -fdata-sections $(INCS) $(BOARD_DEFS) \
           $(CAN_DEFS)
LDFLAGS  = $(MCU) -T $(BOARD_LD_BARE) -L$(REPO)/boards/common/no_app -nostartfiles --specs=nano.specs --specs=nosys.specs \
           -Wl,--gc-sections -Wl,-Map=$(BUILD)/app.map
JLINK    = $(REPO)/scripts/jlink.sh --device $(JLINK_DEVICE) --range $(JLINK_FLASH_RANGE)

BUILD    = build
CSRC     = $(BUILD)/app.c $(BOARD_BSP_BARE) $(REPO)/driver/can/can_backend.c

all: $(BUILD)/app.elf

# 1) transpile main.v to freestanding C (-enable-globals: the SWD-read globals). Run from the repo
#    root so `import osal.vrt` and `import driver.can` resolve via `.`.
# how V is run for it — also its signature (tools/tools.mk v_sign)
TRANSPILE_FLAGS = $(VDBG) -freestanding -bare-builtin-dir osal/vrt/bare -arch arm32 -target-libc-headers -gc none -no-bounds-checking -enable-globals -path "@vlib|@vmodules|.|examples/$(NAME)"
$(BUILD)/app.c: main.v $(call v_unrecorded,$(BUILD)/app.c) $(call v_sign,$(BUILD)/app.c,$(TRANSPILE_FLAGS)) | $(BUILD)
	cd $(REPO) && $(V) $(TRANSPILE_FLAGS) $(call v_dump,$@) -o examples/$(NAME)/$(BUILD)/app.c examples/$(NAME)/main.v
	$(call v_deps,$@)
	$(REPO)/scripts/lint_vinit.sh $@
# what V compiled into it (tools/tools.mk v_deps)
-include $(BUILD)/app.c.d

# 2) cross-compile + link: V output + reset entry + IVT + startup + board + CAN backend. check.h,
#    which app.c includes, is in the compiler's record like every other header.
ELF_CMD = $(CC) $(CFLAGS) $(LDFLAGS) $(CSRC)
$(BUILD)/app.elf: $(CSRC) $(BOARD_LD_BARE) $(call c_unrecorded,$(BUILD)/app.elf) $$(call c_sign,$$@,$$(ELF_CMD)) | $(BUILD)
	$(call c_build,$(ELF_CMD))
	$(SIZE) $@
-include $(BUILD)/app.elf.d

# The exclusives probe: excl_probe.c with the same board files, linked by the same bare.ld, entered
# as excl_probe_main instead of blob_entry (startup.c's BOARD_ENTRY). Its HardFault and SysTick
# handlers go into a vector table it builds in RAM at run time; it adds no table section of its own.
PROBE         = $(BUILD)/probe
PROBE_CSRC    = excl_probe.c $(BOARD_BSP_BARE)
PROBE_LDFLAGS = $(MCU) -T $(BOARD_LD_BARE) -L$(REPO)/boards/common/no_app -nostartfiles --specs=nano.specs --specs=nosys.specs \
                -Wl,--gc-sections -Wl,-Map=$(PROBE)/excl_probe.map
PROBE_CMD     = $(CC) $(CFLAGS) -DBOARD_ENTRY=excl_probe_main $(PROBE_LDFLAGS) $(PROBE_CSRC)
excl-probe: $(PROBE)/excl_probe.elf
$(PROBE)/excl_probe.elf: $(PROBE_CSRC) $(BOARD_LD_BARE) $(call c_unrecorded,$(PROBE)/excl_probe.elf) $$(call c_sign,$$@,$$(PROBE_CMD)) | $(PROBE)
	$(call c_build,$(PROBE_CMD))
	$(SIZE) $@
-include $(PROBE)/excl_probe.elf.d

$(BUILD):
	mkdir -p $(BUILD)

$(PROBE):
	mkdir -p $(PROBE)

# Through scripts/jlink.sh only: it loads an ELF whose every segment lies in the board's flash range
# (never UTEST's OTP) on a chip it has read as an S32K358, and reads the log rather than trusting
# JLinkExe's exit status. BLOB_S32K358_SERIAL names the probe.
flash: $(BUILD)/app.elf
	$(JLINK) flash $(BUILD)/app.elf

flash-probe: $(PROBE)/excl_probe.elf
	$(JLINK) flash $(PROBE)/excl_probe.elf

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
	rm -rf $(BUILD)

.PHONY: all excl-probe flash flash-probe gdbserver gdb debug clean

# a failed recipe (the vinit lint) must not leave its half-made target: GNU make only
# deletes targets on error when asked (make manual, Errors in Recipes)
.DELETE_ON_ERROR:
