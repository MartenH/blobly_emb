#!/bin/sh
# threadx_linux_test.sh — ThreadX's own regression tests on the Linux port (osal/txport_linux).
#
#   scripts/threadx_linux_test.sh [-m32] [--stock] [test ...]
#
# THREADX names the checkout (default third_party/threadx, `make deps`). Each test is one program built
# from the kernel and the port at -O2 and the test's file at -O0 (they poll plain globals); their ISR runs in the tick (TX_LINUX_TICK_HOOK).
# --stock runs them on ThreadX's own pthread port instead, for comparison. OUT keeps the build.
# Exit 0: every test passed.
set -eu
repo=$(cd "$(dirname "$0")/.." && pwd)
tx=${THREADX:-$repo/third_party/threadx}
arch=
stock=0
while [ $# -gt 0 ]; do
	case $1 in
	-m32) arch=-m32 ;;
	--stock) stock=1 ;;
	*) break ;;
	esac
	shift
done
[ -f "$tx/common/inc/tx_api.h" ] || { echo "no ThreadX at $tx (make deps, or THREADX=)"; exit 2; }
if [ -n "${OUT:-}" ]; then out=$OUT; mkdir -p "$out"; else out=$(mktemp -d); trap 'rm -rf "$out"' EXIT; fi
jobs=${JOBS:-$(nproc)}
reg=$tx/test/tx/regression

if [ $stock = 1 ]; then
	port_inc=$tx/ports/linux/gnu/inc
	port_defs="-D_GNU_SOURCE"
	mkdir -p "$out/port"
	cp "$tx"/ports/linux/gnu/src/*.c "$out/port"
	cmake -DSOURCE_FILE="$tx/ports/linux/gnu/src/tx_initialize_low_level.c" \
		-DOUTPUT_FILE="$out/port/tx_initialize_low_level.c" -P "$tx/test/tx/cmake/regression/generate_test_file.cmake"
	port_src=$(ls "$out"/port/*.c)
else
	# the hooks the tests reach into the kernel by are in the stock port's header
	mkdir -p "$out/user"
	sed -n '/Define automated coverage test extensions/,/Add Linux debug insert prototype/p' \
		"$tx/ports/linux/gnu/inc/tx_port.h" | sed '1s,.*,/*,; $d' >"$out/user/tx_user.h"
	port_inc=$repo/osal/txport_linux
	port_defs="-DTX_LINUX_TICK_HOOK=test_interrupt_dispatch -DTX_INCLUDE_USER_DEFINE_FILE -I$out/user"
	port_src=$repo/osal/txport_linux/tx_linux.c
fi
export CC="${CC:-gcc} $arch -g -std=gnu99 -w -DTX_REGRESSION_TEST -DCTEST=1 -DTEST_STACK_SIZE_PRINTF=4096 \
 -DTX_QUEUE_MESSAGE_MAX_SIZE=32 -DTX_TIMER_TICKS_PER_SECOND=100 ${TXDEFS:-} $port_defs -I$port_inc -I$tx/common/inc -I$reg"
export out

obj=$out/obj
rm -rf "$obj"
mkdir -p "$obj"
{ ls "$tx"/common/src/*.c | grep -v tx_misra; echo "$port_src"
  echo "$tx/test/shared/regression/testcontrol_weak_defaults.c"; } |
	xargs -P "$jobs" -I{} sh -c '$CC -O2 -c -o "$0/$(basename "$1" .c).o" "$1"' "$obj" {}
# the one test with a main of its own links no testcontrol.c, so no ISR either
echo '__attribute__((weak)) void test_interrupt_dispatch(void) {}' >"$out/no_isr.c"
$CC -c -o "$obj/no_isr.o" "$out/no_isr.c"
$CC -c -o "$out/testcontrol.o" "$reg/testcontrol.c"
ar crs "$obj/libtx.a" "$obj"/*.o

if [ $# -eq 0 ]; then
	set -- $(cd "$reg" && ls threadx_*.c | sed 's/\.c$//')
	if [ -z "$arch" ]; then
		# it calls _tx_thread_timeout with the thread in a 32-bit ULONG, so it crashes on any
		# 64-bit port, the stock one too; -m32 runs it
		set -- $(printf '%s\n' "$@" | grep -vx threadx_thread_basic_execution_test)
		echo "skipped in 64 bits: threadx_thread_basic_execution_test"
	fi
fi
run_one='
t=$1; exe=$out/$t; control=$out/testcontrol.o
[ $t = threadx_initialize_kernel_setup_test ] && control= # has its own main
$CC -o "$exe" "$2/$t.c" $control "$out/obj/libtx.a" -lpthread -lrt >"$exe.log" 2>&1 || { echo "BUILD $t"; exit 0; }
for try in PASS "PASS(second try)"; do # as upstream runs them: some want a tick within 10 ms of the last
	if timeout 60 "$exe" >"$exe.log" 2>&1; then r=$try; else r="FAIL($?)"; fi
	grep -q "ERROR" "$exe.log" && r="FAIL(ERROR)"
	case $r in PASS*) break ;; esac
done
echo "$r $t"'
printf '%s\n' "$@" | xargs -P "$jobs" -I{} sh -c "$run_one" sh {} "$reg" | sort >"$out/results"
grep -v '^PASS ' "$out/results" || true
pass=$(grep -c '^PASS' "$out/results" || true)
echo "$pass of $(wc -l <"$out/results") ThreadX regression tests passed"
! grep -qv '^PASS' "$out/results"
