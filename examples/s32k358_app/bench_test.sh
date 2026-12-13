#!/usr/bin/env bash
# On-target test for examples/s32k358_app on the FRDM-A-S32K358: the generated bare-metal superloop
# as the single-core trace runner, over SWD through scripts/jlink.sh and nothing else. The image is
# examples/h735_app's on another board, so this is h735_app/bench_test.sh's test with jlink.sh's
# reads in place of st-flash's.
#
# No CAN adapter and no host command: the generated superloop ARMS the ring at boot, and the Load
# handler's periodic spike (every 512th run, ~0.5 s) runs past its 500 us budget, so the overrun
# trigger freezes the ring by itself. This script flashes the image and reads that frozen window
# straight out of RAM (g_trace_ring, in-RAM trace.Record) from sessions that attach without halting
# the core or writing its RAM (jlink.sh says how), asserting what only a working runner produces:
#
#   1. the right board and a sound boot: the chip reads part 358 (else SKIP), board_clock_init
#      reached the PLL (g_cpu_mhz 240, g_clock_fault 0, g_core_khz 240000 within 1%),
#      board_timebase_init put STM_0 on the crystal (g_timebase_src 2) and
#      board_can_clock_pins_init completed (g_can_fault 0)
#   2. the ring holds FB records, every id one the trace manifest names
#   3. the ring is FROZEN, identical across reads, while the core runs thread code: DHCSR neither
#      halted nor locked up and ICSR.VECTACTIVE 0, so not a fault handler; with no command sent, it
#      armed itself at boot and something stopped it on target
#   4. at least one record carries flag_overran: the freeze came with the trigger's culprit
#
# ALWAYS flashes: jlink.sh flash ends with a reset, and a fresh boot is what makes the RAM window
# meaningful (TraceBuffer's start() rewinds the ring without clearing it, so after a host re-arm a
# read-only look could see records from an earlier capture). What it does NOT separate: a deliberate
# host stop landing after the trigger; with nothing on the bus sending 0x7EC that does not happen.
#
# Durations are REPORTED, not bounded: the trip time and the overrunning duration depend on the
# Governor's ramp and the core's timing (app/fbs.v says how its constants were measured here).
#
# What needs the bus (the CpuLoad cadence, the trace tool's op_ident and dump) is test/bus_bench.sh's.
#
# Exit: 0 = pass, 1 = a check FAILED or the tooling failed, 2 = SKIP (no --flash, no
# BLOB_S32K358_SERIAL, that J-Link not on USB, or the chip is not an S32K358). Needs scripts/jlink.sh's
# tools (JLinkExe, flock, timeout, arm-none-eabi-readelf/nm), awk and make.
#
# Usage: BLOB_S32K358_SERIAL=<S/N> [V=<v>] ./bench_test.sh --flash
#   This overwrites what the board's code flash holds at 0x00400000 (docs/s32k358.md: restoring the
#   factory image).
#
# Sources: [ARM] ARMv7-M Architecture Reference Manual.
set -uo pipefail
cd "$(dirname "$0")" || exit 1
REPO=../..
JLINK=$REPO/scripts/jlink.sh
ELF=build/app.elf
MAN=gen/trace-manifest.csv

[ "${1:-}" = "--flash" ] || { echo "SKIP: this test flashes the board — pass --flash"; exit 2; }
SERIAL=${BLOB_S32K358_SERIAL:-}
[ -n "$SERIAL" ] || { echo "SKIP: BLOB_S32K358_SERIAL not set (the J-Link's S/N: the probe moves between boards)"; exit 2; }
[[ $SERIAL =~ ^[0-9]+$ ]] || { echo "FAIL: BLOB_S32K358_SERIAL '$SERIAL' is not a J-Link S/N (decimal digits)"; exit 1; }
for t in arm-none-eabi-nm awk make; do
  command -v "$t" >/dev/null 2>&1 || { echo "FAIL: $t not found — bench tooling missing (infrastructure)"; exit 1; }
done

# The J-Link on USB, from sysfs alone (no tool, no probe): SEGGER's vendor id is 0x1366, and its USB
# serial string is the S/N zero-padded to 12 digits (examples/s32k358_can/bench_test.sh). Absent: a
# SKIP. Without sysfs (not Linux), the identity read below decides.
usb_serials() {
  local d
  for d in /sys/bus/usb/devices/*/; do
    [ "$(cat "${d}idVendor" 2>/dev/null)" = 1366 ] && cat "${d}serial" 2>/dev/null
  done
}
if [ -d /sys/bus/usb/devices ]; then
  SEEN=$(usb_serials)
  if ! grep -qxE "0*$SERIAL" <<<"$SEEN"; then
    echo "SKIP: J-Link $SERIAL not on USB (SEGGER serials seen: $(tr '\n' ' ' <<<"${SEEN:-none}")) — on-target test not run"
    exit 2
  fi
fi

TMP=$(mktemp -d) || { echo "FAIL: mktemp failed (infrastructure)"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

# the device and flash range jlink.sh is run with: board.mk's, the one statement of them
board_var() { awk -v k="$1" '$1 == k && $2 == "=" { print $3; exit }' "$REPO/boards/s32k358frdm/board.mk"; }
DEVICE=$(board_var JLINK_DEVICE)
RANGE=$(board_var JLINK_FLASH_RANGE)
[ -n "$DEVICE" ] && [ -n "$RANGE" ] || { echo "FAIL: JLINK_DEVICE / JLINK_FLASH_RANGE not read from boards/s32k358frdm/board.mk"; exit 1; }
# jl <args>: one jlink.sh call; stdout to the caller, stderr kept and shown when it fails
jl() {
  "$JLINK" --device "$DEVICE" --range "$RANGE" "$@" 2>"$TMP/jl.err"
  local rc=$?
  [ $rc = 0 ] || { echo "  jlink.sh $* exited $rc:"; tail -n 20 "$TMP/jl.err" | sed 's/^/    /'; } >&2
  return $rc
}
mono_ms() { awk '{ printf "%d", $1 * 1000 }' /proc/uptime; }
hex() { printf '0x%08x' "$1"; }

rc=0
fail() { echo "  FAIL: $*"; rc=1; }
ok() { echo "  ok: $*"; }
infra() { echo "FAIL: $* (infrastructure)"; exit 1; }

# --- 1. the chip -----------------------------------------------------------------------------------
ID=$(jl probe) || infra "jlink.sh probe failed"
PART=$(awk '$1 == "MIDR1" { print $4 }' <<<"$ID")
[ "$PART" = 358 ] || { echo "SKIP: the chip on J-Link $SERIAL is part ${PART:-?}, not an S32K358 — on-target test not run"; exit 2; }
echo "S32K358 on J-Link $SERIAL: $(tr '\n' ' ' <<<"$ID")"

echo "building + flashing s32k358_app ..."
make all >"$TMP/build.log" 2>&1 || { echo "FAIL: build error:"; tail -15 "$TMP/build.log"; exit 1; }
[ -f "$MAN" ] || infra "$MAN missing after the build"

# Every symbol read, address and size from the ELF about to be flashed (nm -S), resolved BEFORE
# flashing so a failure here costs no flash; never from ecu.toml, which can drift from what was
# compiled in.
SYMS=(g_trace_ring g_cpu_mhz g_clock_fault g_clock_fault_reg g_core_khz g_timebase_src g_timebase_fault
  g_can_fault g_can_fault_reg)
declare -A ADDR SIZE
while read -r a s _ n; do
  ADDR[$n]=$((16#$a)) SIZE[$n]=$((16#$s))
done < <(arm-none-eabi-nm -S "$ELF" | awk 'NF == 4')
for s in "${SYMS[@]}"; do
  [ -n "${ADDR[$s]:-}" ] || infra "no symbol $s (with a size) in $ELF"
done
RING=${ADDR[g_trace_ring]} RSIZE=${SIZE[g_trace_ring]}
NREC=$((RSIZE / 8))
[ $NREC -gt 0 ] && [ $((RING % 4)) = 0 ] || infra "g_trace_ring in $ELF has size $RSIZE at $(hex "$RING")"
# the span of RAM holding them all, read in one session so the ring and the globals are of one moment
LO=-1 HI=0
for s in "${SYMS[@]}"; do
  a=${ADDR[$s]} e=$((ADDR[$s] + SIZE[$s]))
  { [ "$LO" = -1 ] || [ "$a" -lt "$LO" ]; } && LO=$a
  [ "$e" -gt $HI ] && HI=$e
done
LO=$((LO & ~3))
NW=$(((HI - LO + 3) / 4))
[ $NW -le 1024 ] || infra "the globals read spread over $((NW * 4)) bytes of RAM, more than one read should take"

jl flash "$ELF" >/dev/null || { echo "FAIL: jlink.sh flash failed"; exit 1; }
ok "jlink.sh flash returned 0 with a clean log; the image was reset into"

# read_block: one session over the span; W indexed by address (arithmetic subscripts)
declare -a W
read_block() {
  local out a w
  out=$(jl mem "$(hex $LO)" $NW) || infra "the SWD read of the ring and the globals failed"
  W=()
  while read -r a w; do W[a]=$((w)); done <<<"$out"
  for s in "${SYMS[@]}"; do
    [ -n "${W[${ADDR[$s]}]:-}" ] || infra "the read came back without $s"
  done
}
g() { echo "${W[${ADDR[$1]}]}"; } # g <sym>: a 4-byte global from the last read_block
# the ring's words from the last read_block, one a line
ring_words() {
  local i
  for ((i = 0; i < RSIZE / 4; i++)); do echo "${W[RING + 4 * i]}"; done
}

# --- 2/3. wait for the ring to freeze: two identical reads ------------------------------------------
# Load runs every 1 ms, so a capturing ring changes between any two reads a second apart; identical
# reads mean it stopped. Bounded by a deadline, MONOTONIC so a clock step cannot cut it short. After
# the reset the trip lands within the first second or so of boot.
DEADLINE=$(($(mono_ms) + 15000))
PREV="" FROZEN=0 READS=0
while :; do
  read_block
  CUR=$(ring_words)
  READS=$((READS + 1))
  if [ -n "$PREV" ] && [ "$CUR" = "$PREV" ]; then FROZEN=1; break; fi
  PREV=$CUR
  [ "$(mono_ms)" -ge $DEADLINE ] && break
  sleep 0.5
done

echo "--- the boot (item 1)"
MHZ=$(g g_cpu_mhz) CF=$(g g_clock_fault)
[ "$MHZ" = 240 ] && [ "$CF" = 0 ] && ok "board_clock_init reached PLL PHI0: g_cpu_mhz 240, g_clock_fault 0" \
  || fail "g_cpu_mhz $MHZ, g_clock_fault $CF (board.c CLOCK_FAULT_*), g_clock_fault_reg $(hex "$(g g_clock_fault_reg)")"
KHZ=$(g g_core_khz)
awk -v k="$KHZ" 'BEGIN { exit !(k >= 237600 && k <= 242400) }' \
  && ok "g_core_khz $KHZ: the core runs at 240 MHz within 1% against STM_0" \
  || fail "g_core_khz $KHZ: the core's cycles in 1 ms of STM_0, want 240000 within 1%"
[ "$(g g_timebase_src)" = 2 ] && [ "$(g g_timebase_fault)" = 0 ] && ok "STM_0 on FXOSC: g_timebase_src 2, g_timebase_fault 0" \
  || fail "g_timebase_src $(g g_timebase_src) (2 is FXOSC), g_timebase_fault $(g g_timebase_fault): the time base is not on the crystal"
[ "$(g g_can_fault)" = 0 ] && ok "board_can_clock_pins_init completed: g_can_fault 0" \
  || fail "g_can_fault $(g g_can_fault) (board.c CAN_FAULT_*), g_can_fault_reg $(hex "$(g g_can_fault_reg)")"

# An unchanged ring also describes a core that faulted or stopped after recording. The superloop runs
# in thread mode with no interrupt armed, so DHCSR must show neither S_HALT (bit 17) nor S_LOCKUP
# (bit 19), and ICSR.VECTACTIVE (bits 8:0) must read 0 ([ARM]) — sampled a few times, since one read
# could land in a transient. A thread-mode hang is not separated from a healthy loop by this; the
# fault case is.
ACTIVE=0 STOPPED=0
for _ in 1 2 3; do
  DHCSR=$(jl mem 0xE000EDF0 | awk '{ print $2 }') && ICSR=$(jl mem 0xE000ED04 | awk '{ print $2 }') \
    || infra "the SWD read of DHCSR/ICSR failed"
  ((DHCSR & (1 << 17 | 1 << 19))) && STOPPED=$DHCSR
  ((ICSR & 0x1FF)) && ACTIVE=$((ICSR & 0x1FF))
  sleep 0.2
done

# in-RAM trace.Record: entity_id u16 | cpu_us u16 | tsinfo u32 (start_us bits 0-23, info 24-31),
# little endian: word 0 = eid | cpu_us << 16, word 1 = tsinfo
IDS=$(awk -F, '/^[0-9]+,/ { print $1 }' "$MAN" | tr '\n' ' ')
read -r NFB NOVR NBAD OVR_ID OVR_US MAXUS < <(awk -v ids="$IDS" '
  BEGIN { n = split(ids, a, " "); for (k = 1; k <= n; k++) known[a[k]] = 1 }
  NR % 2 == 1 { w0 = $1; next }
  { eid = w0 % 65536; cpu = int(w0 / 65536); info = int($1 / 16777216)
    if (int(eid / 16384) != 2) next                       # FB records only (epochs etc. skipped)
    id = eid % 16384; fb++; if (cpu > mx) mx = cpu
    if (!(id in known)) bad++
    if (info % 2 == 1) { ovr++; if (ovr == 1) { oid = id; ous = cpu } } }
  END { print fb + 0, ovr + 0, bad + 0, (oid == "" ? "-" : oid), ous + 0, mx + 0 }' <<<"$CUR")

echo "--- the trace ring (items 2-4)"
if [ "$NFB" -gt 0 ]; then
  ok "$NFB FB record(s) in the ${NREC}-record ring"
  [ "$NBAD" = 0 ] && ok "every FB record's id is one $MAN names" \
    || fail "$NBAD FB record(s) carry an id the manifest does not name"
else
  fail "no FB records in g_trace_ring — the ring was never armed, or nothing was recorded"
fi
# "unchanged" only means frozen for a ring that RECORDED something on a core still running thread
# code: a never-armed ring is all zeros and a faulted core stops writing — neither may read as
# "armed at boot"
if [ "$NFB" = 0 ]; then
  fail "ring empty — nothing to judge frozen-vs-capturing by (see the FB-record check above)"
elif [ "$STOPPED" != 0 ]; then
  fail "DHCSR $(hex "$STOPPED"): the core is halted or locked up — an unchanged ring there is a stopped CPU, not a frozen trace"
elif [ "$ACTIVE" != 0 ]; then
  fail "the core is in exception $ACTIVE (ICSR.VECTACTIVE) — an unchanged ring there is a stopped CPU, not a frozen trace"
elif [ "$FROZEN" = 1 ]; then
  ok "ring frozen (identical across reads, $READS read(s)), core in thread mode, no command sent — armed at boot"
else
  fail "ring still changing after 15 s — the overrun trigger never froze it"
fi
if [ "$NOVR" -gt 0 ]; then
  NAME=$(awk -F, -v id="$OVR_ID" '$1 == id { print $4 "." $5; exit }' "$MAN")
  ok "$NOVR OVERRAN record(s) — first: handler $OVR_ID ($NAME) at ${OVR_US}us (reported, not bounded)"
else
  fail "no record carries flag_overran — the freeze was not the overrun trigger"
fi
echo "  (longest FB duration in the window: ${MAXUS}us)"

[ $rc = 0 ] && echo "PASS: s32k358_app — the generated bare-metal superloop armed its ring at boot and the overrun trigger froze it (the bus checks: test/bus_bench.sh)" \
  || echo "FAILED"
exit $rc
