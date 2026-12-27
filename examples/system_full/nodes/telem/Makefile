# examples/system_full/nodes/telem — the H723 telemetry/Ethernet node through the
# FULL loom2v pipeline (docs/someip.md target rung): ecu.toml -> generated FB thread
# + SOME/IP eth comm thread over the NetX seam (driver/eth/eth_netx.c) + the H723
# board driver (boards/h723/eth.c). Its benches: bench_test.sh here (the RPC) and
# ../../test/telem_e2e.lua (the E2E-protected receive path). Without the board: `make linux`.
#
#   make -C ../../../.. deps      # once: ThreadX + NetX Duo + CMSIS
#   make flash SERIAL=0029003E3233510639363634
CROSS   ?= arm-none-eabi-
CC       = $(CROSS)gcc
AR       = $(CROSS)ar
OBJCOPY  = $(CROSS)objcopy
SIZE     = $(CROSS)size
V       ?= v
REPO     = ../../../..
NAME    := telem
SYSDIR  = $(REPO)/examples/system_full
# the generators whose output this node's config depends on (mirrors nodes/zone_a)
GENSRC  = $(wildcard $(REPO)/tools/ecucheck/*.v) $(wildcard $(REPO)/tools/sysgen/*.v) $(wildcard $(REPO)/tools/loom2v/*.v) \
          $(wildcard $(REPO)/tools/ecumodel/*.v) $(wildcard $(REPO)/tools/cfgschema/*.v) $(wildcard $(REPO)/tools/sysmodel/*.v) \
          $(wildcard $(REPO)/tools/candb/*.v)
EX       = examples/system_full/nodes/$(NAME)
TX       = $(REPO)/third_party/threadx
PORT     = $(TX)/ports/cortex_m7/gnu
NX       = $(REPO)/third_party/netxduo
NX_PORT  = $(NX)/ports/cortex_m7/gnu

BOARD := h723
include $(REPO)/boards/$(BOARD)/board.mk
# repo tools are built once into bin/ and run from there, never `v run` (tools/tools.mk, #333)
include $(REPO)/tools/tools.mk

INCS = $(CMSIS) $(BOARD_INCS) -Igen -I$(REPO)/boards/common \
       -I$(PORT)/inc -I$(TX)/common/inc \
       -I$(NX_PORT)/inc -I$(NX)/common/inc
# Tick rate: 1 kHz SysTick; nx_port.h hard-defines NX_IP_PERIODIC_RATE=100, so
# both must be forced or every NetX timeout runs 10x fast (bench-paid on P1).
CFLAGS  = $(MCU) -Os -g -ffreestanding -ffunction-sections -fdata-sections \
          -DTX_TIMER_TICKS_PER_SECOND=1000 -DNX_IP_PERIODIC_RATE=1000 \
          -DBOARD_ENTRY=blob_entry $(BOARD_DEFS) $(INCS)
ifeq ($(BOARD),linux)
# its handlers run with the platform's rights there (boards/linux/app_call_linux.c)
CFLAGS += -DLINUX_FOR_A_BOARD
LDFLAGS = $(MCU) $(BOARD_LDFLAGS)
else
LDFLAGS = $(MCU) -T $(BOARD_LD_THREADX) -Lgen -nostartfiles -Wl,--gc-sections \
          --specs=nano.specs --specs=nosys.specs -Wl,-Map=$(BUILD)/app.map
endif

BUILD  = build
TX_A   = $(BUILD)/tx.a
TX_CMD = $(CC) $(CFLAGS)
TX_ASM = $(wildcard $(PORT)/src/*.S)
TX_C   = $(filter-out %/tx_misra.c,$(wildcard $(TX)/common/src/*.c))
TX_OBJ = $(patsubst $(PORT)/src/%.S,$(BUILD)/tx/%.o,$(TX_ASM)) \
         $(patsubst $(TX)/common/src/%.c,$(BUILD)/tx/%.o,$(TX_C))
NX_A   = $(BUILD)/nx.a
NX_CMD = $(CC) $(CFLAGS)
NX_C   = $(wildcard $(NX)/common/src/*.c)
NX_OBJ = $(patsubst $(NX)/common/src/%.c,$(BUILD)/nx/%.o,$(NX_C))
# the kernel and the network stack resolve each other: one archive group
LINKLIBS = -Wl,--start-group $(TX_A) $(NX_A) -Wl,--end-group

# board bring-up + ETH MAC (H723) + the NetX STM32H7 driver + the shared NetX eth
# backend + the shared byte-IOC glue
# + the network the config asks for (gen/loom_build.mk: ETH MAC, NetX driver, driver/eth seams, byte IOC)
BSP = $(BOARD_BSP_THREADX) $(LOOM_GLUE_SRCS) $(LOOM_NET_SRCS) $(LOOM_FAULT_SRCS)

# a failed lint must not leave a linkable app.c behind (the vinit gate is mandatory)
.DELETE_ON_ERROR:

all: $(BUILD)/$(NAME).bin

# 0) generate the ThreadX target (gen/ports/sig) from the SYSTEM's lowered config. telem is a
#    dissolved node like every other (#245): system.toml owns its bus, endpoint, signals and
#    service events, tools/sysgen lowers them into gen-telem.toml with the authored internals
#    appended, and loom2v reads THAT — the same shape as nodes/zone_a. The eth bus has no DBC,
#    so the dbc argument names a file that does not exist and loom2v skips it.
gen: gen/.stamp
# EVERY member's config, not just this node's: gen-system reads them all, and the segment rules
# are cross-node (a peer that stops reading one signal of an event this node sends makes the
# system invalid). Depending only on our own file left a stale image passing a gate that would
# now reject it (codex on #245).
gen/.stamp: $(SYSDIR)/system.toml $(call net_sign,gen/net) $(wildcard $(SYSDIR)/nodes/*/ecu.toml) $(wildcard app/*.v) $(GENSRC) $(TOOL_loom2v)
	@mkdir -p gen ports sig
	$(MAKE) -C $(REPO) gen-system SYSTEM=examples/system_full/system.toml
	cd $(REPO) && $(TOOL_loom2v) examples/system_full/gen-$(NAME).toml $(EX)/bus.dbc \
	  $(EX)/sig/signals_gen.v $(EX)/ports/ports_gen.v $(EX)/gen/loom_gen.v \
	  $(EX)/gen/trace-manifest.csv
	@touch gen/.stamp

# (not for clean, which would otherwise regenerate everything before deleting it)
ifneq ($(MAKECMDGOALS),clean)
-include gen/loom_build.mk
endif
CFLAGS += $(LOOM_NET_DEFS) # the network the config sizes (driver/eth/netx_up.c)
# remake rule: after `make clean`, regenerating via gen/.stamp must make GNU make
# RESTART and reparse the include, or LOOM_VDEFS stays unset for the same run.
gen/loom_build.mk: gen/.stamp ;

# 1) transpile the V stack to freestanding C (-enable-globals: ThreadX TCB/stack statics).
# how V is run for it — also its signature (tools/tools.mk v_sign)
TRANSPILE_FLAGS = -freestanding -bare-builtin-dir osal/vrt/bare -arch arm32 -target-libc-headers -gc none -no-bounds-checking -enable-globals $(LOOM_VDEFS) -path "@vlib|@vmodules|.|$(EX)"
$(BUILD)/app.c: main.v gen/.stamp $(call v_unrecorded,$(BUILD)/app.c) $(call v_sign,$(BUILD)/app.c,$(TRANSPILE_FLAGS)) | $(BUILD)
	cd $(REPO) && $(V) $(TRANSPILE_FLAGS) $(call v_dump,$@) -o $(EX)/$(BUILD)/app.c $(EX)/main.v
	$(call v_deps,$@)
	$(REPO)/scripts/lint_vinit.sh $@
# what V compiled into it (tools/tools.mk v_deps)
-include $(BUILD)/app.c.d

# 2) ThreadX + NetX kernel/stack objects.
$(BUILD)/tx/%.o: $(PORT)/src/%.S $$(call c_unrecorded,$$@) $$(call c_sign,$(BUILD)/tx,$$(TX_CMD))
	@mkdir -p $(BUILD)/tx
	$(call c_object,$(TX_CMD))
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

# 3) cross-compile + link.
# eth.h (descriptor counts, buffer sizes), bootmap.h and every other header the sources include
# reach the link through its dependency record (tools/tools.mk c_build), never a hand list
ELF_CMD = $(CC) $(CFLAGS) $(LDFLAGS) $(BUILD)/app.c $(BSP) $(LINKLIBS)
$(BUILD)/$(NAME).elf: $(BUILD)/app.c $(BSP) $(TX_A) $(NX_A) $(BOARD_LD_THREADX) $(call c_unrecorded,$(BUILD)/$(NAME).elf) $$(call c_sign,$$@,$$(ELF_CMD))
	$(call c_build,$(ELF_CMD))
	$(SIZE) $@
ifneq ($(BOARD),linux)
	$(REPO)/scripts/check_app_reach.sh $@
endif
-include $(BUILD)/$(NAME).elf.d

$(BUILD)/$(NAME).bin: $(BUILD)/$(NAME).elf
	$(OBJCOPY) -O binary $< $@

$(BUILD):
	@mkdir -p $(BUILD)

flash: $(BUILD)/$(NAME).bin
	st-flash $(STFLASH_CONNECT) $(if $(SERIAL),--serial $(SERIAL),) write $(BUILD)/$(NAME).bin 0x08000000
	st-flash $(if $(SERIAL),--serial $(SERIAL),) reset
	$(REPO)/scripts/stlink_release.sh $(SERIAL)

# this node on the PC, on a TAP interface in a network namespace (examples/linux_eth/Makefile says who may make one),
# with the bench's Lua suite and the tests in test/ run against it (docs/threadx-linux-port.md "A board's node, and its
# bench tests"). The generated threads must be the board's own, so their C is compared first.
# The testers are Blobly Net's runner and its Python package: make deps-blobly-net deps-blobly-py in the root,
# or BLOBLY_NET=<checkout> and PYTHON=<python>.
LINUX       = build/linux
NETNS      ?= unshare --map-root-user --net
BLOBLY_NET ?= $(REPO)/third_party/blobly_net
PYTHON     ?= $(REPO)/third_party/blobly-py/bin/python
linux:
	$(MAKE) $(BUILD)/app.c
	$(MAKE) BOARD=linux BUILD=$(LINUX) $(LINUX)/$(NAME).elf
	$(MAKE) -C $(REPO)/boards/linux
	cmp $(BUILD)/app.c $(LINUX)/app.c
	. $(REPO)/scripts/blobly_net_check.sh && require_blobly_net $(BLOBLY_NET)
	$(V) -enable-globals -o $(LINUX)/lua $(BLOBLY_NET)/cmd/script/run.v
	$(NETNS) $(PYTHON) -B -m pytest test --chip=$(REPO)/boards/linux/build/chip --image=$(LINUX)/$(NAME).elf --lua=$(LINUX)/lua

clean:
	rm -rf $(BUILD) gen ports sig bin

.PHONY: all gen flash linux clean
