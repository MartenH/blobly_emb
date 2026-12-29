# linux_eth, core 0's image — GENERATED from ecu.toml — and what runs the node, one with CAN and Ethernet: a process
# a core on this PC (boards/linux, docs/threadx-linux-port.md). Core 1's image is ../linux_eth_sat.
#
#   make            both images
#   make run        the node on vcan0 (make -C ../.. vcan) and tap0 (make -C ../.. tap), or on what
#                   BLOB_CAN0 and BLOB_ETH0 name
#   make test       the node with a test on its CAN bus and its Ethernet, in a network of its own: no CAN driver
#                   needed, and nothing of the PC's network is touched
#
# Needs a 32-bit C library (Debian and Ubuntu: gcc-multilib), ThreadX and NetX Duo (make -C ../.. deps). CI
# builds it in the job that has those, which takes every Makefile that names arm-none-eabi.
CC       = gcc
AR       = ar
SIZE     = size
V       ?= v
REPO     = ../..
NAME    := $(notdir $(CURDIR))
TX       = $(REPO)/third_party/threadx
NX       = $(REPO)/third_party/netxduo

BOARD := linux
include $(REPO)/boards/$(BOARD)/board.mk
# repo tools are built once into bin/ and run from there, never `v run` (tools/tools.mk, #333)
include $(REPO)/tools/tools.mk

# TRACE_SWITCHES: the core's load is measured in the kernel's switch hooks
# (boards/common/trace_hooks.c).
CFLAGS  = $(MCU) -Os -g -ffreestanding -ffunction-sections -fdata-sections \
          $(BOARD_DEFS) -DBOARD_ENTRY=blob_entry -DTRACE_SWITCHES $(CAN_DEFS) \
          -I. -Igen $(BOARD_INCS) -I$(REPO)/driver/can -I$(TX)/common/inc \
          -I$(NX_PORT)/inc -I$(NX)/common/inc
LDFLAGS = $(MCU) $(BOARD_LDFLAGS)

BUILD    = build
TX_A     = $(BUILD)/tx.a
TX_CMD   = $(CC) $(CFLAGS)
TX_C     = $(filter-out %/tx_misra.c,$(wildcard $(TX)/common/src/*.c))
TX_OBJ   = $(patsubst $(TX)/common/src/%.c,$(BUILD)/tx/%.o,$(TX_C))
NX_A     = $(BUILD)/nx.a
NX_CMD   = $(CC) $(CFLAGS)
NX_C     = $(wildcard $(NX)/common/src/*.c)
NX_OBJ   = $(patsubst $(NX)/common/src/%.c,$(BUILD)/nx/%.o,$(NX_C))
# the kernel and the network stack resolve each other: one archive group
LINKLIBS = -Wl,--start-group $(TX_A) $(NX_A) -Wl,--end-group

# board bring-up + the glue and the network the generated code declares + the trace recorder's hooks
BSP = $(BOARD_BSP_THREADX) $(LOOM_GLUE_SRCS) $(LOOM_NET_SRCS) $(REPO)/boards/common/trace_hooks.c $(LOOM_FAULT_SRCS)

all: $(BUILD)/app.elf sat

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
ifneq ($(MAKECMDGOALS),clean)
-include gen/loom_build.mk
endif
CFLAGS += $(LOOM_NET_DEFS) # the network the config sizes (driver/eth/netx_up.c)
# remade by gen: make restarts and rereads it, so a first build sees LOOM_VDEFS / LOOM_GLUE_SRCS
gen/loom_build.mk: gen/.stamp ;

# 1) transpile the V stack to freestanding C (-enable-globals for the ThreadX TCB/stack statics).
# how V is run for it — also its signature (tools/tools.mk v_sign)
TRANSPILE_FLAGS = $(if $(ASAN),-g) -freestanding -bare-builtin-dir osal/vrt/bare -arch arm32 -target-libc-headers -gc none -no-bounds-checking -enable-globals $(LOOM_VDEFS) -path "@vlib|@vmodules|.|examples/$(NAME)"
$(BUILD)/app.c: main.v gen/.stamp $(call v_unrecorded,$(BUILD)/app.c) $(call v_sign,$(BUILD)/app.c,$(TRANSPILE_FLAGS)) | $(BUILD)
	cd $(REPO) && $(V) $(TRANSPILE_FLAGS) $(call v_dump,$@) -o examples/$(NAME)/$(BUILD)/app.c examples/$(NAME)/main.v
	$(call v_deps,$@)
	$(REPO)/scripts/lint_vinit.sh $@
# what V compiled into it (tools/tools.mk v_deps)
-include $(BUILD)/app.c.d

# 2) ThreadX and NetX Duo.
$(BUILD)/tx/%.o: $(TX)/common/src/%.c $$(call c_unrecorded,$$@) $$(call c_sign,$(BUILD)/tx,$$(TX_CMD))
	@mkdir -p $(BUILD)/tx
	$(call c_object,$(TX_CMD))
$(TX_A): $(TX_OBJ) $$(call c_sign,$$@,$$(AR_CMD))
	$(call c_archive,$(AR_CMD))
-include $(call c_records,$(TX_OBJ))
$(BUILD)/nx/%.o: $(NX)/common/src/%.c $$(call c_unrecorded,$$@) $$(call c_sign,$(BUILD)/nx,$$(NX_CMD))
	@mkdir -p $(BUILD)/nx
	$(call c_object,$(NX_CMD))
$(NX_A): $(NX_OBJ) $$(call c_sign,$$@,$$(AR_CMD))
	$(call c_archive,$(AR_CMD))
-include $(call c_records,$(NX_OBJ))

# 3) compile + link: generated app.c + the board + the CAN backend + ThreadX + NetX.
ELF_CMD = $(CC) $(CFLAGS) $(LDFLAGS) $(BUILD)/app.c $(BSP) $(REPO)/driver/can/can_backend.c $(LINKLIBS)
$(BUILD)/app.elf: $(BUILD)/app.c $(BSP) $(REPO)/driver/can/can_backend.c $(TX_A) $(NX_A) $(call c_unrecorded,$(BUILD)/app.elf) $$(call c_sign,$$@,$$(ELF_CMD))
	$(call c_build,$(ELF_CMD))
	$(SIZE) $@
-include $(BUILD)/app.elf.d

$(BUILD):
	mkdir -p $(BUILD)

# after gen, which writes its sources
SAT  = ../linux_eth_sat
CHIP = $(REPO)/boards/linux/build/chip
sat: gen/.stamp
	$(MAKE) -C $(SAT)

run: all
	$(MAKE) -C $(REPO)/boards/linux
	$(CHIP) -f $(BUILD)/flash.bin $(BUILD)/app.elf $(SAT)/build/app.elf

# a network namespace, where the test makes a TAP interface of its own. A user needs a user namespace for that; where
# the PC restricts those: make test NETNS="sudo unshare --net". The tester is Blobly Net's Python package, which
# `make -C ../.. deps-blobly-py` fetches; PYTHON names another Python that has it (../requirements.txt)
NETNS  ?= unshare --map-root-user --net
PYTHON ?= $(REPO)/third_party/blobly-py/bin/python
test: all
	$(MAKE) -C $(REPO)/boards/linux
	$(NETNS) $(PYTHON) -B -m pytest test --chip=$(CHIP) --image=$(BUILD)/app.elf --image=$(SAT)/build/app.elf

clean:
	rm -rf $(BUILD) gen ports sig bin

.PHONY: all gen sat run test clean

# a failed recipe (the vinit lint) must not leave its half-made target: GNU make only
# deletes targets on error when asked (make manual, Errors in Recipes)
.DELETE_ON_ERROR:
