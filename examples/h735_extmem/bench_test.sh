#!/usr/bin/env bash
# On-target test of the STM32H735G-DK's external memories (README.md), over SWD only: flashes the
# image, resets, waits for it to finish and reads g_extmem (extmem.c) out of RAM.
#
# Speeds and times are REPORTED, not bounded: only the checks decide.
#
# Exit: 0 = pass, 1 = FAILED or tooling missing, 2 = SKIP (no --flash, no serial, or no board).
#
# Usage: BLOB_H735_SERIAL=<serial> ./bench_test.sh --flash
#   Overwrites the start of the internal flash (on the system_full bench: h735_node's bootloader;
#   reflash it from examples/system_full/nodes/h735_node afterwards) and the LAST 64 KB of the
#   external flash.
set -uo pipefail
cd "$(dirname "$0")" || exit 1
ELF=build/app.elf
BIN=build/app.bin

[ "${1:-}" = "--flash" ] || { echo "SKIP: this test flashes the board — pass --flash"; exit 2; }
for t in st-info st-flash arm-none-eabi-nm od; do
  command -v "$t" >/dev/null 2>&1 || { echo "FAIL: $t not found — bench tooling missing (infrastructure)"; exit 1; }
done
[ -n "${BLOB_H735_SERIAL:-}" ] || { echo "SKIP: BLOB_H735_SERIAL not set (an H735 and an H723 look alike to st-info)"; exit 2; }
SERIAL=$BLOB_H735_SERIAL
PROBE=$(st-info --probe 2>&1) || { echo "FAIL: st-info --probe failed (infrastructure)"; exit 1; }
grep -q "$SERIAL" <<<"$PROBE" || { echo "SKIP: ST-LINK $SERIAL not attached — on-target test not run"; exit 2; }

mkdir -p build
echo "building + flashing h735_extmem ..."
make all >build/bench.log 2>&1 || { echo "FAIL: build error:"; tail -15 build/bench.log; exit 1; }
ADDR=$(arm-none-eabi-nm "$ELF" | awk '$3 == "g_extmem" {print "0x"$1; exit}')
[ -n "$ADDR" ] || { echo "FAIL: could not resolve g_extmem in $ELF"; exit 1; }
st-flash --serial "$SERIAL" write "$BIN" 0x08000000 >/dev/null 2>&1 || { echo "FAIL: flash error"; exit 1; }
st-flash --serial "$SERIAL" reset >/dev/null 2>&1 \
  || { echo "FAIL: st-flash reset failed — the board may still run the previous image (infrastructure)"; exit 1; }

# g_extmem's 14 words, in extmem.c's order, until the image says it is done
N=14
DONE=0
for _ in $(seq 40); do
  sleep 0.5
  st-flash --serial "$SERIAL" read build/extmem.rd "$ADDR" $((N * 4)) >/dev/null 2>&1 \
    || { echo "FAIL: SWD read failed (infrastructure)"; exit 1; }
  mapfile -t W < <(od -An -tu4 -v -w4 build/extmem.rd | tr -d ' ')
  [ "${#W[@]}" = "$N" ] || { echo "FAIL: short SWD read (infrastructure)"; exit 1; }
  [ "${W[0]}" = $((0x444F4E45)) ] && { DONE=1; break; }
done

rc=0
check() { if [ "$2" = 1 ]; then echo "  ok: $1"; else echo "  FAIL: $1"; rc=1; fi; }
check "the image ran to its end" "$DONE"
check "HyperRAM: driver self-test" "${W[1]}"
check "HyperRAM: all 16 MB, a pattern and its complement" "${W[2]}"
check "HyperRAM: byte and halfword writes leave their neighbours" "${W[3]}"
echo "  (HyperRAM write ${W[4]} kB/s, read ${W[5]} kB/s)"
printf '  (NOR flash id 0x%06X, want 0xC2853A)\n' "${W[6]}"
check "NOR flash: id, and 8-line DTR answers" "${W[7]}"
check "NOR flash: last 64 KB block erased, reads 0xFF" "${W[8]}"
check "NOR flash: block programmed, reads back" "${W[9]}"
check "NOR flash: initialised again from 8-line DTR, still reads back" "${W[10]}"
echo "  (NOR flash block erase ${W[11]} us, program ${W[12]} us, each with its read-back; mapped read ${W[13]} kB/s)"

[ "$rc" = 0 ] && echo "PASS: both external memories" || echo "FAILED"
exit $rc
