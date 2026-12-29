# boards/linux — chip, the program that starts a node's cores (chip.c). A node on this board is an
# example of its own: make -C examples/linux_two_core run
REPO := ../..

all: build/chip

build/chip: chip.c linux_board.h bootmap.h xcore.h $(REPO)/osal/txport_linux/tx_linux.h
	@mkdir -p $(@D)
	cc -O2 -Wall -Wextra -I. -I$(REPO)/boards/common -I$(REPO)/osal/txport_linux -o $@ chip.c

clean:
	rm -rf build

.PHONY: all clean
