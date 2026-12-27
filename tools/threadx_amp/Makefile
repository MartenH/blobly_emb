# The ThreadX port in osal/txport_linux: its kernel library, its two-core check and its benchmark
# (docs/threadx-linux-port.md). The root Makefile's demo-threadx, threadx-cores and threadx-bench run these.
#
#   make cores | bench          [THREADX=<checkout>] [M=-m32]     (make deps fetches ThreadX)
#   make asan                   AddressSanitizer in ThreadX threads, then the checks under it (ASAN=1)
#   SWAPCONTEXT=1               the switch of the CPUs that have none of their own, on x86
#   CROSS=aarch64-linux-gnu- RUN="qemu-aarch64-static -L /usr/aarch64-linux-gnu"    another CPU, emulated
#   make bench-stock            the benchmark on ThreadX's own pthread port, to compare
REPO    := ../..
THREADX ?= $(REPO)/third_party/threadx
PORT    := $(REPO)/osal/txport_linux
M       ?=
ASAN    ?=
SWAPCONTEXT ?=
CROSS   ?=
OUT     := bin/new$(if $(CROSS),-$(CROSS:%-=%))$(M)$(if $(ASAN),-asan)$(if $(SWAPCONTEXT),-swapcontext)
STOCK   := bin/stock$(M)
CC      := $(CROSS)gcc
BASE    := $(M) -O2 -g -std=gnu11 -DTX_TIMER_TICKS_PER_SECOND=1000 -I$(THREADX)/common/inc -I$(REPO)/osal \
           $(if $(ASAN),-fsanitize=address -fno-omit-frame-pointer) \
           $(if $(SWAPCONTEXT),-DTX_LINUX_SWAPCONTEXT)
CFLAGS   = $(BASE) -Wall -Wextra -I$(PORT)
IOC     := $(REPO)/osal/osal_native.c $(REPO)/osal/osal_cells.c
LIB     := $(OUT)/libthreadx.a
# tx_misra.c defines what the kernel's macros already are
KERNEL   = $(filter-out %/tx_misra.c,$(wildcard $(THREADX)/common/src/*.c))
OBJ      = $(patsubst $(THREADX)/common/src/%.c,$(OUT)/%.o,$(KERNEL)) $(OUT)/tx_linux.o

all: lib
lib: $(LIB)

$(THREADX)/common/inc/tx_api.h:
	@echo "no ThreadX at $(THREADX): make deps, or THREADX=<checkout>"; exit 1

$(OUT)/%.o: $(THREADX)/common/src/%.c $(PORT)/tx_port.h | $(THREADX)/common/inc/tx_api.h
	@mkdir -p $(OUT)
	$(CC) $(CFLAGS) -w -c $< -o $@
$(OUT)/tx_linux.o: $(PORT)/tx_linux.c $(PORT)/tx_linux.h $(PORT)/tx_port.h | $(THREADX)/common/inc/tx_api.h
	@mkdir -p $(OUT)
	$(CC) $(CFLAGS) -c $< -o $@
$(LIB): $(OBJ) | $(THREADX)/common/inc/tx_api.h
	rm -f $@ && ar crs $@ $(OBJ)

$(OUT)/tx_%: tx_%.c $(LIB) $(IOC)
	$(CC) $(CFLAGS) $< $(IOC) $(LIB) -pthread -lm -lrt -o $@

# its kernel calls the hooks, which the library's does not
$(OUT)/tx_hooks: tx_hooks.c $(KERNEL) $(PORT)/tx_linux.c $(PORT)/tx_linux.h $(PORT)/tx_port.h | $(THREADX)/common/inc/tx_api.h
	@mkdir -p $(OUT)
	$(CC) $(CFLAGS) -Wno-unused-parameter -DTX_ENABLE_EXECUTION_CHANGE_NOTIFY tx_hooks.c $(KERNEL) $(PORT)/tx_linux.c -lrt -o $@

cores: $(OUT)/tx_hooks $(OUT)/tx_late $(OUT)/tx_prio $(OUT)/tx_cores
	$(RUN) ./$(OUT)/tx_hooks
	$(RUN) ./$(OUT)/tx_late
	$(RUN) ./$(OUT)/tx_prio
	$(if $(ASAN),ASAN_OPTIONS=$$ASAN_OPTIONS:handle_segv=0) $(RUN) ./$(OUT)/tx_cores
asan:
	$(MAKE) ASAN=1 asan-run cores
asan-run: $(OUT)/tx_asan
	$(RUN) ./$<
bench: $(OUT)/tx_bench
	$(RUN) ./$<

bench-stock:
	@mkdir -p $(STOCK)
	$(CC) $(BASE) -w -D_GNU_SOURCE -DTX_LINUX_MULTI_CORE -I$(THREADX)/ports/linux/gnu/inc \
	  tx_bench.c $(IOC) $(KERNEL) $(wildcard $(THREADX)/ports/linux/gnu/src/*.c) -pthread -lrt -o $(STOCK)/tx_bench
	./$(STOCK)/tx_bench

clean:
	rm -rf bin

.PHONY: all lib asan asan-run cores bench bench-stock clean
