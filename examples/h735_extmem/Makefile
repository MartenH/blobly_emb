# STM32H735G-DK external memories: a bare-metal C image that tests the 16 MB HyperRAM and the 64 MB
# octal NOR flash and leaves what it found in RAM for bench_test.sh to read over SWD (README.md).
# No V, no CAN: the two board drivers and the board bring-up alone.
CROSS   ?= arm-none-eabi-
CC       = $(CROSS)gcc
OBJCOPY  = $(CROSS)objcopy
SIZE     = $(CROSS)size
REPO     = ../..
BOARD   := h735dk
include $(REPO)/boards/$(BOARD)/board.mk
include $(REPO)/tools/tools.mk

BUILD    = build
CFLAGS   = $(MCU) -ffreestanding -Os -Wall -Wextra -ffunction-sections -fdata-sections \
           $(CMSIS) $(BOARD_INCS) $(BOARD_DEFS) -DBOARD_ENTRY=extmem_entry
LDFLAGS  = $(MCU) -T $(BOARD_LD_BARE) -L$(REPO)/boards/common/no_app -nostartfiles --specs=nano.specs --specs=nosys.specs \
           -Wl,--gc-sections -Wl,-Map=$(BUILD)/app.map
CSRC     = extmem.c $(BOARD_DIR)/hyperram.c $(BOARD_DIR)/norflash.c $(BOARD_BSP_BARE)

all: $(BUILD)/app.bin

ELF_CMD  = $(CC) $(CFLAGS) $(LDFLAGS) $(CSRC)
$(BUILD)/app.elf: $(CSRC) $(BOARD_LD_BARE) $(call c_unrecorded,$(BUILD)/app.elf) $$(call c_sign,$$@,$$(ELF_CMD)) | $(BUILD)
	$(call c_build,$(ELF_CMD))
	$(SIZE) $@
-include $(BUILD)/app.elf.d

$(BUILD)/app.bin: $(BUILD)/app.elf
	$(OBJCOPY) -O binary $< $@

$(BUILD):
	mkdir -p $(BUILD)

# The reset stops the hardware watchdog of the image before this one, which the new one does not feed.
flash: $(BUILD)/app.bin
	st-flash write $(BUILD)/app.bin 0x08000000
	st-flash reset

.PHONY: all flash
.DELETE_ON_ERROR:
