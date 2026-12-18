#!/usr/bin/env bash
# On-target test for examples/s32k358_threadx on the FRDM-A-S32K358: the generated ThreadX image on
# CM7_0, over SWD through scripts/jlink.sh. It flashes the image and reads it while it runs, from
# sessions that attach without halting the core (jlink.sh says how), but for the reset item, which
# is about the image resetting the chip:
#
#   1. a sound boot: the chip reads part 358 (else SKIP), board_clock_init reached the PLL
#      (g_cpu_mhz 240, g_clock_fault 0, g_core_khz 240000 within 1%), board_timebase_init put STM_0
#      on the crystal and board_can_clock_pins_init completed (g_can_fault 0)
#   2. the kernel runs: the three threads the trace manifest names exist, the core is neither
#      halted nor locked up, and the ThreadX tick advances 1000 a second against host time (within
#      2% over WINDOW_S seconds; the attach latency of the two reads is what the allowance is for)
#   3. the recorder runs: records are pushed (g_head advances) and the core's load is measured
#      (g_load_bp), which only the kernel's execution-change hooks on the trace clock (STM_0) give
#   4. FlexCAN0's Rx interrupt is armed: line 110 enabled in the NVIC, the enhanced FIFO's
#      data-available interrupt enabled whenever the comm thread waits
#   5. with LOOPBACK=1 (the image built to hear its own frames inside the chip, for a bench with
#      nothing wired to J15): no error counted (ECR 0), the two CpuLoad frames a second each wake
#      the comm thread through the interrupt (g_comm_can_irqs, 2 a second, 2 either way for the
#      ends of the window), and the comm thread empties the FIFO. Without it ECR is printed, not
#      judged: it says whether anything acknowledges on J15
#   6. the image's own reset (diag_sys_reset, what a tester's 0x11 ends in) restarts the chip and
#      the image returns, RESETS times in a row: the boot snapshot names a software functional
#      reset (MC_RGM FES SW_FUNC, DES 0), counted once (FREC 1 at boot), and the count is cleared
#      again by the boot (FREC 0 live), so repeated resets do not escalate. Run through a GDB
#      server, which sets the PC to diag_sys_reset and lets the core go (needs gdb-multiarch and
#      JLinkGDBServerCLExe; without them the item is not run, and said so)
#   7. after jlink.sh reset the image starts again
#
# What needs the bus (0x10, 0x22, 0x3E, 0x11 from a tester, the shell, the trace tool) is
# test/bus_bench.sh's.
#
# Exit: 0 = pass, 1 = a check FAILED or the tooling failed, 2 = SKIP (no --flash, no
# BLOB_S32K358_SERIAL, that J-Link not on USB, or the chip is not an S32K358). Needs scripts/
# jlink.sh's tools (JLinkExe, flock, timeout, arm-none-eabi-readelf/nm), awk and make.
#
# Usage: BLOB_S32K358_SERIAL=<S/N> [LOOPBACK=1] [WINDOW_S=20] [RESETS=3] [V=<v>] ./bench_test.sh --flash
#   This overwrites what the board's code flash holds at 0x00400000 (docs/s32k358.md: restoring the
#   factory image). With LOOPBACK=1 the image left on the board sends nothing to J15.
#
# Sources: [HAL] hal_nxp@76ba66a6 s32/drivers/s32k3/BaseNXP/header; [ARM] ARMv7-M Architecture
# Reference Manual.
set -uo pipefail
cd "$(dirname "$0")" || exit 1
REPO=../..
JLINK=$REPO/scripts/jlink.sh
ELF=build/app.elf
MAN=gen/trace-manifest.csv
LOOPBACK=${LOOPBACK:-0}
WINDOW_S=${WINDOW_S:-20}
RESETS=${RESETS:-3}

[ "${1:-}" = "--flash" ] || { echo "SKIP: this test flashes the board — pass --flash"; exit 2; }
SERIAL=${BLOB_S32K358_SERIAL:-}
[ -n "$SERIAL" ] || { echo "SKIP: BLOB_S32K358_SERIAL not set (the J-Link's S/N: the probe moves between boards)"; exit 2; }
[[ $SERIAL =~ ^[0-9]+$ ]] || { echo "FAIL: BLOB_S32K358_SERIAL '$SERIAL' is not a J-Link S/N (decimal digits)"; exit 1; }
[[ $LOOPBACK =~ ^[01]$ ]] || { echo "FAIL: LOOPBACK '$LOOPBACK' is not 0 or 1"; exit 1; }
[[ $WINDOW_S =~ ^[1-9][0-9]{0,3}$ ]] || { echo "FAIL: WINDOW_S '$WINDOW_S' is not a whole number of seconds above 0"; exit 1; }
[[ $RESETS =~ ^[0-9]$ ]] || { echo "FAIL: RESETS '$RESETS' is not 0..9"; exit 1; }
for t in arm-none-eabi-nm awk make; do
  command -v "$t" >/dev/null 2>&1 || { echo "FAIL: $t not found — bench tooling missing (infrastructure)"; exit 1; }
done

# The J-Link on USB, from sysfs alone: SEGGER's vendor id is 0x1366, its USB serial string the S/N
# zero-padded to 12 digits. Absent: no such probe on this bench, a SKIP.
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
GDB_PID=
cleanup() {
  [ -n "$GDB_PID" ] && kill "$GDB_PID" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT

# the device and flash range jlink.sh is run with: board.mk's, the one statement of them
board_var() { awk -v k="$1" '$1 == k && $2 == "=" { print $3; exit }' "$REPO/boards/s32k358frdm/board.mk"; }
DEV=$(board_var JLINK_DEVICE)
RANGE=$(board_var JLINK_FLASH_RANGE)
[ -n "$DEV" ] && [ -n "$RANGE" ] || { echo "FAIL: JLINK_DEVICE / JLINK_FLASH_RANGE not read from boards/s32k358frdm/board.mk"; exit 1; }
# jl <args>: one jlink.sh call; stdout to the caller, stderr kept and shown when it fails
jl() {
  "$JLINK" --device "$DEV" --range "$RANGE" "$@" 2>"$TMP/jl.err"
  local rc=$?
  [ $rc = 0 ] || { echo "  jlink.sh $* exited $rc:"; tail -n 20 "$TMP/jl.err" | sed 's/^/    /'; } >&2
  return $rc
}
mono_us() { awk '{ printf "%.0f", $1 * 1000000 }' /proc/uptime; }
hex() { printf '0x%08x' "$1"; }

rc=0
fail() { echo "  FAIL: $*"; rc=1; }
ok() { echo "  ok: $*"; }
note() { echo "  note: $*"; }
infra() { echo "FAIL: $* (infrastructure)"; exit 1; }

# --- the chip -------------------------------------------------------------------------------------
ID=$(jl probe) || infra "jlink.sh probe failed"
PART=$(awk '$1 == "MIDR1" { print $4 }' <<<"$ID")
[ "$PART" = 358 ] || { echo "SKIP: the chip on J-Link $SERIAL is part ${PART:-?}, not an S32K358 — on-target test not run"; exit 2; }
echo "S32K358 on J-Link $SERIAL: $(tr '\n' ' ' <<<"$ID")"

echo "building + flashing s32k358_threadx$([ "$LOOPBACK" = 1 ] && echo ' (LOOPBACK=1)') ..."
make LOOPBACK="$LOOPBACK" all >"$TMP/build.log" 2>&1 || { echo "FAIL: build error:"; tail -15 "$TMP/build.log"; exit 1; }

# the 4-byte globals read, their addresses from the ELF about to be flashed
SYMS=(g_cpu_mhz g_clock_fault g_clock_fault_reg g_core_khz g_timebase_src g_timebase_fault g_can_fault
  g_can_fault_reg g_boot_des g_boot_fes g_boot_frec _tx_timer_system_clock _tx_thread_created_count
  g_head g_load_bp g_comm_can_irqs diag_sys_reset)
declare -A ADDR
while read -r a s _ n; do ADDR[$n]=$((16#$a)); done < <(arm-none-eabi-nm -S "$ELF" | awk 'NF == 4')
for n in "${SYMS[@]}"; do [ -n "${ADDR[$n]:-}" ] || infra "no symbol $n (with a size) in $ELF"; done
# reg <addr>: one word, one session
reg() { jl mem "$(hex "$1")" 1 | awk '{ print $2 }'; }
# rd <var> <sym> [<var> <sym> ...]: globals read now, each into its variable. Not a $(...): a
# failed read must end the script, not a subshell
rd() {
  local w
  while [ $# -ge 2 ]; do
    w=$(reg "${ADDR[$2]}") && [ -n "$w" ] || infra "the SWD read of $2 failed"
    printf -v "$1" '%d' "$w"
    shift 2
  done
}
# timed <name> <sym>: a global and the host time around its read, in T_<name> and V_<name>
declare -A TV TT
timed() {
  local t0 t1
  t0=$(mono_us)
  rd "TV[$1]" "$2"
  t1=$(mono_us)
  TT[$1]=$(((t0 + t1) / 2))
}

jl flash "$ELF" >/dev/null || { echo "FAIL: jlink.sh flash failed"; exit 1; }
ok "jlink.sh flash returned 0 with a clean log; the image was reset into"
sleep 2

# --- 1. the boot ------------------------------------------------------------------------------------
echo "--- the boot (item 1)"
rd MHZ g_cpu_mhz CF g_clock_fault CFREG g_clock_fault_reg
[ "$MHZ" = 240 ] && [ "$CF" = 0 ] && ok "board_clock_init reached PLL PHI0: g_cpu_mhz 240, g_clock_fault 0" \
  || fail "g_cpu_mhz $MHZ, g_clock_fault $CF (board.c CLOCK_FAULT_*), g_clock_fault_reg $(hex "$CFREG")"
rd KHZ g_core_khz
[ "$KHZ" -ge 237600 ] && [ "$KHZ" -le 242400 ] && ok "g_core_khz $KHZ: the core runs at 240 MHz within 1% against STM_0" \
  || fail "g_core_khz $KHZ: the core's cycles in 1 ms of STM_0, want 240000 within 1%"
rd SRC g_timebase_src TF g_timebase_fault
[ "$SRC" = 2 ] && [ "$TF" = 0 ] && ok "STM_0 on FXOSC: g_timebase_src 2, g_timebase_fault 0" \
  || fail "g_timebase_src $SRC (2 is FXOSC), g_timebase_fault $TF: the time base is not on the crystal"
rd CANF g_can_fault CANFREG g_can_fault_reg BDES g_boot_des BFES g_boot_fes BFREC g_boot_frec
[ "$CANF" = 0 ] && ok "board_can_clock_pins_init completed: g_can_fault 0" \
  || fail "g_can_fault $CANF (board.c CAN_FAULT_*), g_can_fault_reg $(hex "$CANFREG")"
note "reset that started this boot: DES $(hex "$BDES"), FES $(hex "$BFES"), FREC $BFREC"

# --- 2/3/5. the kernel, the trace hooks and the Rx interrupt over one window ------------------------
echo "--- the kernel and the trace hooks (items 2, 3)"
NTHR=$(awk -F, '$1 == "thread" { n++ } END { print n + 0 }' "$MAN")
rd MADE _tx_thread_created_count
[ "$MADE" = "$NTHR" ] && ok "$MADE threads exist, the $NTHR $MAN names" \
  || fail "_tx_thread_created_count $MADE, and $MAN names $NTHR threads"
timed irqA g_comm_can_irqs
timed tickA _tx_timer_system_clock
rd HEAD_A g_head
STOPPED=0
END=$((TT[tickA] + WINDOW_S * 1000000))
while [ "$(mono_us)" -lt $END ]; do
  DHCSR=$(reg 0xE000EDF0) || infra "the SWD read of DHCSR failed"
  ((DHCSR & (1 << 17 | 1 << 19))) && STOPPED=$DHCSR
  sleep 1
done
timed irqB g_comm_can_irqs
timed tickB _tx_timer_system_clock
rd HEAD_B g_head
[ "$STOPPED" = 0 ] && ok "the core ran through the window: DHCSR never showed S_HALT or S_LOCKUP" \
  || fail "DHCSR $(hex "$STOPPED"): the core was halted or locked up"
DTICK=$((TV[tickB] - TV[tickA])) DT=$((TT[tickB] - TT[tickA]))
RATE=$(awk -v n=$DTICK -v us=$DT 'BEGIN { printf "%.1f", n * 1e6 / us }')
awk -v r="$RATE" 'BEGIN { exit !(r >= 980 && r <= 1020) }' \
  && ok "the ThreadX tick advanced $DTICK in $(awk -v us=$DT 'BEGIN { printf "%.1f", us / 1e6 }') s of host time: $RATE a second" \
  || fail "the ThreadX tick advanced $DTICK in $((DT / 1000)) ms of host time: $RATE a second, want 1000 within 2%"
[ $((HEAD_B)) -gt $((HEAD_A)) ] && ok "the trace ring records: g_head $HEAD_A to $HEAD_B" \
  || fail "g_head $HEAD_A, then $HEAD_B: no record was pushed in the window"
rd LOAD g_load_bp
[ "$LOAD" -le 10000 ] && ok "the core's load is measured: $(awk -v b="$LOAD" 'BEGIN { printf "%.1f", b / 100 }')% busy over the last window" \
  || fail "g_load_bp $(hex "$LOAD"): no load window closed (the execution-change hooks did not fire, or the trace clock stands)"

echo "--- FlexCAN0 (items 4, 5)"
CAN=$((0x40304000)) # [HAL] S32K358_FLEXCAN.h: ECR +0x1C, ESR1 +0x20, ERFIER +0xC10, ERFSR +0xC14
ISER3=$(reg 0xE000E10C) || infra "the SWD read of NVIC ISER3 failed"
((ISER3 & (1 << 14))) && ok "IRQ 110 (FlexCAN0_1) is enabled in the NVIC" \
  || fail "NVIC ISER3 $ISER3: IRQ 110 (FlexCAN0_1) is not enabled"
ARMED=0 EMPTY=0
for _ in 1 2 3 4 5; do
  ERFIER=$(reg $((CAN + 0xC10))) && ERFSR=$(reg $((CAN + 0xC14))) || infra "the SWD read of FlexCAN0 failed"
  ((ERFIER & 0x10000000)) && ARMED=1
  ((ERFSR & 0x00020000)) && EMPTY=1
done
[ $ARMED = 1 ] && ok "the enhanced Rx FIFO's data-available interrupt is enabled (ERFIER.ERFDAIE)" \
  || fail "ERFIER read $ERFIER five times: the Rx interrupt is never armed again"
ECR=$(reg $((CAN + 0x1C))) ESR1=$(reg $((CAN + 0x20))) || infra "the SWD read of FlexCAN0 failed"
DIRQ=$((TV[irqB] - TV[irqA])) DTI=$((TT[irqB] - TT[irqA]))
if [ "$LOOPBACK" = 1 ]; then
  [ $((ECR)) = 0 ] && ok "no error counted in loopback: ECR 0" || fail "ECR $ECR in loopback (ESR1 $ESR1)"
  IRATE=$(awk -v n=$DIRQ -v us=$DTI 'BEGIN { printf "%.2f", n * 1e6 / us }')
  # the two frames come together once a second, so a window's ends may each cut a pair: 2 either
  # way, beside 2% for the clocks
  awk -v n=$DIRQ -v us=$DTI 'BEGIN { w = 2 * us / 1e6; d = n - w; if (d < 0) d = -d; exit !(d <= 2 + 0.02 * w) }' \
    && ok "the Rx interrupt woke the comm thread $DIRQ times in the window: $IRATE a second, the two CpuLoad frames" \
    || fail "g_comm_can_irqs advanced $DIRQ in $((DTI / 1000)) ms: $IRATE a second, want 2 a second (2 either way for the window's ends)"
  [ $EMPTY = 1 ] && ok "the comm thread empties the FIFO (ERFSR.ERFE seen)" \
    || fail "ERFSR $ERFSR: the FIFO never read empty in five reads"
else
  note "ECR $ECR, ESR1 $ESR1, $DIRQ Rx interrupts in the window (TXERRCNT 128 with nothing received: nobody acknowledges on J15)"
fi

# --- 6. the image's own reset -----------------------------------------------------------------------
echo "--- the image's reset (item 6)"
# gdb_ready <log>: the server listens
gdb_ready() {
  local i
  for ((i = 0; i < 50; i++)); do
    grep -q 'Waiting for GDB connection' "$1" 2>/dev/null && return 0
    kill -0 "$GDB_PID" 2>/dev/null || return 1
    sleep 0.2
  done
  return 1
}
# self_reset: the core is sent into diag_sys_reset through a GDB server, which is then ended
self_reset() {
  "$JLINK" --device "$DEV" --range "$RANGE" gdbserver >"$TMP/gdb.log" 2>&1 &
  GDB_PID=$!
  local r=0
  if gdb_ready "$TMP/gdb.log"; then
    timeout 30 gdb-multiarch -q -batch "$ELF" -ex 'target remote :2331' -ex 'set $pc = diag_sys_reset' \
      -ex 'monitor go' -ex 'detach' >"$TMP/gdb.out" 2>&1 || r=1
  else
    r=1
  fi
  sleep 1
  kill "$GDB_PID" 2>/dev/null
  wait "$GDB_PID" 2>/dev/null
  GDB_PID=
  return $r
}
if [ "$RESETS" = 0 ]; then
  note "RESETS=0: item 6 not run"
elif command -v gdb-multiarch >/dev/null 2>&1 && command -v JLinkGDBServerCLExe >/dev/null 2>&1; then
  good=0
  for ((i = 1; i <= RESETS; i++)); do
    rd BEFORE _tx_timer_system_clock
    self_reset || { fail "reset $i: the GDB session did not run:"; tail -5 "$TMP/gdb.log" "$TMP/gdb.out" 2>/dev/null | sed 's/^/    /'; break; }
    sleep 2
    rd AFTER _tx_timer_system_clock DES g_boot_des FES g_boot_fes FREC0 g_boot_frec
    FREC=$(reg 0x4028C014) || infra "the SWD read of MC_RGM FREC failed"
    # MC_RGM FES bit 29 is SW_FUNC ([HAL] S32K358_MC_RGM.h)
    if [ "$AFTER" -lt "$BEFORE" ] && [ "$DES" = 0 ] && [ "$FES" = $((0x20000000)) ] && [ "$FREC0" = 1 ] && [ $((FREC)) = 0 ]; then
      good=$((good + 1))
    else
      fail "reset $i: tick $BEFORE then $AFTER, boot DES $(hex "$DES") FES $(hex "$FES") FREC $FREC0, live FREC $FREC (want a restart, DES 0, FES 0x20000000, FREC 1 then 0)"
    fi
  done
  [ $good = "$RESETS" ] && ok "$RESETS resets in a row: each a software functional reset (FES SW_FUNC, DES 0), counted once and the count cleared by the boot (FREC 0), the image running again"
else
  note "gdb-multiarch or JLinkGDBServerCLExe not found: item 6 is not run (README.md says how by hand)"
fi

# --- 7. a debugger's reset --------------------------------------------------------------------------
echo "--- jlink.sh reset (item 7)"
jl reset >/dev/null || infra "jlink.sh reset failed"
sleep 2
timed r1 _tx_timer_system_clock
sleep 1
timed r2 _tx_timer_system_clock
rd FES g_boot_fes CF g_clock_fault BFREC g_boot_frec
[ "${TV[r2]}" -gt "${TV[r1]}" ] && [ "${TV[r1]}" -lt 10000 ] && [ "$CF" = 0 ] \
  && ok "after jlink.sh reset the image runs again: tick ${TV[r1]} then ${TV[r2]}, boot FES $(hex "$FES"), FREC $BFREC" \
  || fail "after jlink.sh reset: tick ${TV[r1]} then ${TV[r2]}, g_clock_fault $CF, boot FES $(hex "$FES")"

[ $rc = 0 ] && echo "PASS: s32k358_threadx — the generated ThreadX image boots, ticks, records and resets on CM7_0 (the bus checks: test/bus_bench.sh)" \
  || echo "FAILED"
exit $rc
