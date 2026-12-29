#!/usr/bin/env bash
# fence_check.sh — the H755's helper core inside its fence, run on the PC.
#
# The Cortex-M4 of the H755 has one fixed memory map around everything it runs (docs/memory-protection.md
# "The helper core"). QEMU has no H755, but it has a board with a Cortex-M4 and its 8 MPU regions,
# `mps2-an386`. This builds system_full's h755_node_m4 with the addresses that board has instead of the
# H755's, and nothing else changed, and scripts/fence/check.py runs it: the image works inside its fence,
# and each access outside is refused, recorded and restarts the core.
#
# Builds a scratch copy of the tracked tree, so the checkout is never touched. Needs the ARM toolchain,
# QEMU (qemu-system-arm) and `make deps` (third_party/), as the cross job has.
#
#   scripts/fence_check.sh
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
"$repo/scripts/scratch_tree.sh" "$tmp"

# change FILE FROM TO: every FROM in FILE, of which there has to be one
change() {
	grep -qF -- "$2" "$tmp/$1" || { echo "fence_check: $1 no longer has: $2" >&2; exit 1; }
	FROM="$2" TO="$3" perl -pi -e 's/\Q$ENV{FROM}\E/$ENV{TO}/g' "$tmp/$1"
}
board=boards/h755zi
# its program and RAM: the machine's two memories. The rest lies in its PSRAM, which is plain RAM: the
# memory shared with the Cortex-M7 at 0x21000000, and in place of three peripherals some words after it
change $board/cm4_threadx.ld 'ORIGIN = 0x08100000' 'ORIGIN = 0x00100000'
change $board/cm4_threadx.ld 'ORIGIN = 0x10000000' 'ORIGIN = 0x20000000'
change $board/bootmap.h 0x081C0000u 0x001C0000u
change $board/bootmap.h 0x081E0000u 0x001E0000u
change $board/bootmap.h 0x38000F00u 0x21000F00u
change $board/xcore.h 0x38000000u 0x21000000u
change $board/xcore.h 0x58024598u 0x21100000u # RCC_C2
change $board/xcore.h 0x40024400u 0x21100010u # ART
change $board/xcore.h '#ifdef RCC_C2_BASE' '#if 0'
change $board/doorbell.c '#include "xcore.h"' $'#include "xcore.h"\n#undef HSEM_BASE\n#define HSEM_BASE 0x21100100u'
change $board/mpu_map.h '{0x08100000u,' '{0x00100000u,'
change $board/mpu_map.h '0x08100000u + 6u' '0x00100000u + 6u'
change $board/mpu_map.h '{0x10000000u,' '{0x20000000u,'
# no cycle counter runs in QEMU: the machine's free-running 25 MHz counter takes the one region left
change $board/mpu_map.h '{0x58026400u,' $'{0x40028000u, MPU_256B | MPU_CONST | MPU_DEV},\n\t{0x21100100u,'
change $board/board.mk '-DCORE_CM4 -DTRACE_CPU_MHZ=200 -DSYSTEM_CLOCK=200000000' \
	'-DCORE_CM4 -DTRACE_CPU_MHZ=25 -DTRACE_CLOCK_ADDR=0x40028018u -DTRACE_CLOCK_MHZ=25 -DSYSTEM_CLOCK=25000000'
glue=examples/system_full/nodes/h755_node_m4/m4_glue.c
change $glue 'now = *(volatile uint32_t *)0xE0001004u' 'now = *(volatile uint32_t *)0x40028018u'
change $glue 'g_cpu_mhz = 200;' 'g_cpu_mhz = 25;'

node="$tmp/examples/system_full/nodes/h755_node_m4"
make -C "$node/../h755_node" gen
make -C "$node"
"$repo/scripts/fence/check.py" "$node/build" "$node/../h755_node/gen/xcore_gen.h"
