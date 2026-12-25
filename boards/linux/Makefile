# boards/linux — a two-core ThreadX node on the PC, each core a process (docs/threadx-linux-port.md).
#
#   make            the node's two images and the program that starts them (chip.c)
#   make run        run it on vcan0 (../../scripts/setup_vcan.sh), or on BLOB_CAN0
#   make test       run it with a test on its bus (no CAN driver needed)
#
# Needs a 32-bit C library (Debian/Ubuntu: gcc-multilib), V, and ThreadX (make deps).
REPO  := ../..
NODE  ?= s32k358_threadx
SAT   ?= s32k358_cm7_2_app
BUILD := build/linux
# the memory map, as board.mk's MAP_DIR
MAP   := $(REPO)/boards/s32k358frdm
CHIP  := build/chip
IMAGES = $(REPO)/examples/$(NODE)/$(BUILD)/app.elf $(REPO)/examples/$(SAT)/$(BUILD)/app.elf
BOARD_SELECT = BOARD=linux BUILD=$(BUILD)

all: images $(CHIP)

# the owner first: its generator run writes the satellite's gen/
images:
	$(MAKE) -C $(REPO)/examples/$(NODE) $(BOARD_SELECT) $(BUILD)/app.elf
	$(MAKE) -C $(REPO)/examples/$(SAT) $(BOARD_SELECT) $(BUILD)/app.elf

$(CHIP): chip.c linux_board.h $(MAP)/bootmap.h $(MAP)/xcore.h $(REPO)/osal/txport_linux/tx_linux.h
	@mkdir -p $(@D)
	cc -O2 -Wall -Wextra -I. -I$(REPO)/boards/common -I$(REPO)/osal/txport_linux -I$(MAP) -o $@ chip.c

run: all
	$(CHIP) -f build/flash.bin $(IMAGES)

test: all
	python3 linux_test.py $(CHIP) $(IMAGES)

clean:
	rm -rf build $(REPO)/examples/$(NODE)/$(BUILD) $(REPO)/examples/$(SAT)/$(BUILD)

.PHONY: all images run test clean
