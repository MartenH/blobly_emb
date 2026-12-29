#!/usr/bin/env bash
# On-target test for examples/s32k358_threadx and examples/s32k358_cm7_2_app on the FRDM-A-S32K358:
# the generated ThreadX node on CM7_0 and CM7_2, over SWD through scripts/jlink.sh. It flashes the
# boot manager, the application and CM7_2's image (`make flash`: boot/boot.mk's boot-flash) and
# reads them while they run, from sessions on CM7_0's access port that attach without halting a
# core (jlink.sh says how; CM7_2's memory and the shared window are read through the same port),
# but for the reset items, which are about the image resetting the chip:
#
#   0. the boot manager with no valid application: flashed first with one byte of the
#      application's image changed, so its check fails. The boot manager stays (the info cell
#      says so; nothing was requested), on its own clock and time base, with CM7_2 not started,
#      and is still there 12 s later: without an application there is nothing to return to
#   1. a sound boot: the chip reads part 358 (else SKIP), board_clock_init reached the PLL
#      (g_cpu_mhz 240, g_clock_fault 0, g_core_khz 240000 within 1%), board_timebase_init put STM_0
#      on the crystal, board_can_clock_pins_init completed (g_can_fault 0), and CM7_0 started
#      CM7_2 (g_core2_fault 0), which took the time base as it runs and measures the same clock
#   2. the kernels run: on each core the threads the trace manifest names for it exist and the
#      ThreadX tick advances 1000 a second against host time (within 2% over WINDOW_S seconds; the
#      attach latency of the two reads is what the allowance is for); CM7_0 is neither halted nor
#      locked up
#   3. the recorders run: each core pushes records (its g_head advances) and the load is measured:
#      CM7_0's (g_load_bp), which only the kernel's execution-change hooks on the trace clock
#      (STM_0) give, and CM7_2's, as it publishes it to CM7_0 (the load slot of the shared window)
#   4. FlexCAN0's Rx interrupt is armed: line 110 enabled in the NVIC, the enhanced FIFO's
#      data-available interrupt enabled whenever the comm thread waits
#   5. with LOOPBACK=1 (the image built to hear its own frames inside the chip, for a bench with
#      nothing wired to J15): no error counted (ECR 0), the 42 frames a second the node sends (the
#      two CpuLoad frames once a second, SatLoadFrame, XcoreFrame, BusFrame and its NM frame ten times each)
#      wake the comm thread through the interrupt (g_comm_can_irqs: 42 a second, down to a tenth
#      fewer where frames sent together share a wake, 2 either way for the ends of the window),
#      and the comm thread empties the FIFO. Without it ECR is printed, not judged: it says whether anything
#      acknowledges on J15
#   6. the two cores, read out of the shared window (boards/common/xcore_map.h; the channel
#      formats are boards/common/xioc.h's):
#      - the layout handshake completed for this build: CM7_2 acknowledged CM7_0's request with the
#        generated layout id (gen/xcore_gen.h)
#      - the lifecycle crosses: CM7_2 acknowledged the manager's newest command, under this boot's
#        identity
#      - an FB's signal crosses: SatCount (CM7_2's SatLoad, 100 a second) advances
#      - neither direction tears, over WINDOW_S seconds: XcoreBad.bad stays 0 while its seen follows
#        CM7_0's OwnBeat, and OwnBeat's up_bad stays 0 while its up_reads follows CM7_2's SatStress
#        (app/xcore_fbs.v says what each counts)
#  13. CM7_2's own bus, FlexCAN1, which hears its own frames inside the chip (the board wires it to
#      nothing, so this shows neither a transceiver nor another node): over WINDOW_S seconds its two
#      frames every 10 ms, one CM7_2 builds and one CM7_0, are received on CM7_2 through its interrupt
#      and handed to CM7_0, 200 a second at each, none refused or lost between the cores; and the turns
#      FBs of the two cores make over it advance with none late, damaged or lost (BusTurns:
#      app/xcore_fbs.v). The turns are looked at again after every restart of items 7, 8, 10 and 11
#   9. the journal (boards/s32k358frdm/flash_c40.c, the C40 data flash): LoadCmd, the persisted
#      signal, is written within a write floor of the boot, and after every reset of items 7 and 8
#      the value restored before the first activation is the one the journal held (the flash
#      driver's and the journal's corner cases are nvm_bench.sh's)
#   7. the image's own reset (diag_sys_reset, what a tester's 0x11 ends in) restarts the chip and
#      both images return, RESETS times in a row: the boot snapshot names a software functional
#      reset (MC_RGM FES SW_FUNC, DES 0), counted once (FREC 1 at boot), and the count is cleared
#      again by the boot (FREC 0 live), so repeated resets do not escalate; the chip's own start-up
#      code, which stops at the ninth reset unless told not to, has been told (DCMRWP1 bits 22 and
#      23, reset.S), so RESETS is nine or more unless you are in a hurry; CM7_0 has started CM7_2
#      again, which ticks, has acknowledged the new boot's layout request, and no value was torn.
#      Run through a GDB server, which sets the PC to diag_sys_reset and lets the core go (needs
#      gdb-multiarch and JLinkGDBServerCLExe; without them the item is not run, and said so)
#  11. a hang of CM7_2 (docs/watchdog.md), run after item 7: its watchdog is made to look for the
#      passes of its thread sat_main, the second it judges, in a word that stands still (jlink.sh write,
#      one word, with neither core halted). It finds the thread late, records a hang and asks for the restart: its
#      word over message unit 2 interrupts CM7_0, which ends in the same reset as item 7's
#      (boards/s32k358frdm/mu2.h, xcore_release.c). Both images return as in item 7, CM7_2's record
#      holds the hang and CM7_0's has not changed. Not through CM7_2's GDB server: a debugger stops
#      that core, and CM7_0 then finds it silent and restarts the chip by itself, 100 ms later
#   8. after jlink.sh reset both images start again
#  10. the boot manager and the application (boards/s32k358frdm/bootmap.h): the application was
#      started by the boot manager (the info cell: a normal start), sits behind its image header,
#      and its reset snapshot is the four words the boot manager's reset entry left for it. Then
#      the programming handoff as a tester's 0x10 02 ends (boot_handoff_request, then the reset;
#      through GDB, as item 7): the boot manager takes the request and stays, CM7_2 not started,
#      and once its session and the tester-silence window have run out it returns to the
#      application, which reads a software functional reset counted once
#  12. no other crash since the flash: the two records hold what they held then, and item 11's hang
#
# What needs the bus (0x10, 0x22, 0x3E, 0x11 from a tester, the shell, the trace tool) is
# test/bus_bench.sh's.
#
# Exit: 0 = pass, 1 = a check FAILED or the tooling failed, 2 = SKIP (no --flash, no
# BLOB_S32K358_SERIAL, that J-Link not on USB, or the chip is not an S32K358). Needs scripts/
# jlink.sh's tools (JLinkExe, flock, timeout, arm-none-eabi-readelf/nm), awk and make.
#
# Usage: BLOB_S32K358_SERIAL=<S/N> [LOOPBACK=1] [WINDOW_S=20] [RESETS=9] [V=<v>] ./bench_test.sh --flash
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
BOOT_ELF=build/boot/boot.elf
BMAP=$REPO/boards/s32k358frdm/bootmap.h
SAT_DIR=../s32k358_cm7_2_app
SAT_ELF=$SAT_DIR/build/app.elf
MAN=gen/trace-manifest.csv
XGEN=gen/xcore_gen.h
LOOPBACK=${LOOPBACK:-0}
WINDOW_S=${WINDOW_S:-20}
RESETS=${RESETS:-9}

[ "${1:-}" = "--flash" ] || { echo "SKIP: this test flashes the board — pass --flash"; exit 2; }
SERIAL=${BLOB_S32K358_SERIAL:-}
[ -n "$SERIAL" ] || { echo "SKIP: BLOB_S32K358_SERIAL not set (the J-Link's S/N: the probe moves between boards)"; exit 2; }
[[ $SERIAL =~ ^[0-9]+$ ]] || { echo "FAIL: BLOB_S32K358_SERIAL '$SERIAL' is not a J-Link S/N (decimal digits)"; exit 1; }
[[ $LOOPBACK =~ ^[01]$ ]] || { echo "FAIL: LOOPBACK '$LOOPBACK' is not 0 or 1"; exit 1; }
[[ $WINDOW_S =~ ^[1-9][0-9]{0,3}$ ]] || { echo "FAIL: WINDOW_S '$WINDOW_S' is not a whole number of seconds above 0"; exit 1; }
[[ $RESETS =~ ^([0-9]|[1-9][0-9])$ ]] || { echo "FAIL: RESETS '$RESETS' is not 0..99"; exit 1; }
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

echo "building + flashing s32k358_threadx$([ "$LOOPBACK" = 1 ] && echo ' (LOOPBACK=1)') and s32k358_cm7_2_app ..."
make LOOPBACK="$LOOPBACK" all >"$TMP/build.log" 2>&1 || { echo "FAIL: build error:"; tail -15 "$TMP/build.log"; exit 1; }
make -C "$SAT_DIR" all >"$TMP/build.log" 2>&1 || { echo "FAIL: build error (s32k358_cm7_2_app):"; tail -15 "$TMP/build.log"; exit 1; }
make LOOPBACK="$LOOPBACK" image >"$TMP/build.log" 2>&1 || { echo "FAIL: build error (the image containers):"; tail -15 "$TMP/build.log"; exit 1; }

# the 4-byte globals read, their addresses from the ELF about to be flashed
SYMS=(g_cpu_mhz g_clock_fault g_clock_fault_reg g_core_khz g_timebase_src g_timebase_fault g_can_fault
  g_can_fault_reg g_boot_des g_boot_fes g_boot_frec g_boot_swt0_cr _tx_timer_system_clock _tx_thread_created_count
  g_head g_load_bp g_comm_can_irqs diag_sys_reset g_core2_fault g_core2_fault_reg
  g_nvm_load_cmd_a g_nvm_load_cmd_t g_nvmres_load_cmd g_nvmres_load_cmd_n g_rx_count g_raw_can1_up_lost)
declare -A ADDR
while read -r a s _ n; do ADDR[$n]=$((16#$a)); done < <(arm-none-eabi-nm -S "$ELF" | awk 'NF == 4')
for n in "${SYMS[@]}"; do [ -n "${ADDR[$n]:-}" ] || infra "no symbol $n (with a size) in $ELF"; done
# CM7_2's, under sat:<symbol>
SAT_SYMS=(g_core_khz g_timebase_fault _tx_timer_system_clock _tx_thread_created_count g_head
  g_watch g_start_ms g_rx_count g_comm_can_irqs g_raw_can1_down_unsent)
while read -r a s _ n; do ADDR[sat:$n]=$((16#$a)); done < <(arm-none-eabi-nm -S "$SAT_ELF" | awk 'NF == 4')
for n in "${SAT_SYMS[@]}"; do [ -n "${ADDR[sat:$n]:-}" ] || infra "no symbol $n (with a size) in $SAT_ELF"; done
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
# jrd <var> <sym> <bytes> [...]: as rd, for a global of another size or alignment (jlink.sh read)
jrd() {
  local w
  while [ $# -ge 3 ]; do
    w=$(jl read "$ELF" "$2" "$3" | tail -n 1) && [ -n "$w" ] || infra "the SWD read of $2 failed"
    printf -v "$1" '%d' "$w"
    shift 3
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

# --- the shared window (boards/common/xcore_map.h, from this board's XCORE_BASE), read as boards/common/xioc.h lays it out -----
xdef() { awk -v k="$1" '$1 == "#define" && $2 == k { print $3; exit }' "$2" | tr -d 'u'; }
XBASE=$(xdef XCORE_BASE "$REPO/boards/s32k358frdm/xcore.h")
LAYOUT_ID=$(xdef XCORE_LAYOUT_ID "$XGEN")
OWN_BEAT_OFF=$(xdef XCORE_OW_OWN_BEAT_OFF "$XGEN")
[ -n "$XBASE" ] && [ -n "$LAYOUT_ID" ] && [ -n "$OWN_BEAT_OFF" ] || infra "XCORE_BASE, XCORE_LAYOUT_ID or XCORE_OW_OWN_BEAT_OFF not read"
X_LAYOUT_REQ=$((XBASE + 0x10)) X_LAYOUT_ACK=$((XBASE + 0x8014)) X_PAIRS=$((XBASE + 0x8020))
X_LOAD=$((XBASE + 0x8C10)) X_LIFE_ACK=$((XBASE + 0x8C40))
X_OW_NONCE=$((XBASE + 0x1004)) X_LIFE_CMD=$((XBASE + 0x1020)) X_OWN_BEAT=$((XBASE + 0x10A0 + OWN_BEAT_OFF))
# slot <signal>: its pair channel, from the manifest's duo signals
slot() { awk -F, -v k="$1" '/^# duo signals/ { on = 1; next } /^#/ { on = 0 } on && $1 == k { print $2; exit }' "$MAN"; }
S_COUNT=$(slot SatCount) S_BAD=$(slot XcoreBad) S_TURNS=$(slot BusTurns)
[[ $S_COUNT =~ ^[0-9]+$ ]] && [[ $S_BAD =~ ^[0-9]+$ ]] && [[ $S_TURNS =~ ^[0-9]+$ ]] \
  || infra "SatCount, XcoreBad or BusTurns has no pair slot in $MAN"
# words <addr> <n>: n words, one session, into W
words() {
  mapfile -t W < <(jl mem "$(hex "$1")" "$2" | awk '{ print $2 }')
  [ "${#W[@]}" = "$2" ] || infra "the SWD read of $2 words at $(hex "$1") failed"
}
# pair <slot>: the newest whole value of a pair channel (xioc_t: four slots of {seq, a, b, pad},
# then latest, which this read takes last) into PA and PB; 1 when nothing was published yet
pair() {
  local i n s
  for i in 1 2 3 4 5; do
    words $((X_PAIRS + $1 * 96)) 17
    n=$((W[16]))
    [ $n != 0 ] || return 1
    s=$((n % 4 * 4))
    if [ $((W[s])) = $n ]; then
      PA=$((W[s + 1])) PB=$((W[s + 2]))
      return 0
    fi
  done
  infra "pair channel $1: no whole value in five reads"
}
# wide <addr> <words>: the newest value of a wide channel (xioc_n_t: latest, wseq, words, five pad
# words, then four slots of {seq, the lanes}) into L; 1 when nothing was published yet. A read
# across a publish can mix two values' lanes, which the caller rules out where it matters.
wide() {
  local i n s
  for i in 1 2 3 4 5; do
    words "$1" $((8 + 4 * (1 + $2)))
    n=$((W[0]))
    [ $n != 0 ] || return 1
    [ $((W[2])) = "$2" ] || infra "the wide channel at $(hex "$1") holds $((W[2])) words, want $2"
    s=$((8 + n % 4 * (1 + $2)))
    if [ $((W[s])) = $n ]; then
      L=("${W[@]:s+1:$2}")
      return 0
    fi
  done
  infra "wide channel at $(hex "$1"): no whole value in five reads"
}
# own_beat: OwnBeat's lanes, one publish's (chk binds the other three: app/xcore_fbs.v own_chk),
# into SEQ, UP_READS and UP_BAD
own_beat() {
  local i
  for i in 1 2 3 4 5; do
    if wide $X_OWN_BEAT 4 && [ $((L[1])) = $((~(L[0] ^ (L[2] * 0x9E3779B1) ^ (L[3] * 0x85EBCA6B)) & 0xFFFFFFFF)) ]; then
      SEQ=$((L[0])) UP_READS=$((L[2])) UP_BAD=$((L[3]))
      return 0
    fi
  done
  return 1
}
# cores_joined: CM7_2 runs under this boot of CM7_0 and for this build — started, ticking, its
# acknowledgement of the layout request the one this build's id gives. Its words in JOIN.
cores_joined() {
  local c2 t1 t2 req ack want
  rd c2 g_core2_fault t1 sat:_tx_timer_system_clock
  sleep 0.5
  rd t2 sat:_tx_timer_system_clock
  req=$(reg $X_LAYOUT_REQ) && ack=$(reg $X_LAYOUT_ACK) || infra "the SWD read of the layout cells failed"
  want=$(((req ^ LAYOUT_ID) & 0xFFFFFFFF))
  [ $want != 0 ] || want=$((0x4C594F31)) # xcore_map.h xcore_ow_ack
  JOIN="g_core2_fault $c2, CM7_2's tick $t1 then $t2, layout request $(hex "$req") acknowledged $(hex "$ack") (want $(hex $want))"
  [ "$c2" = 0 ] && [ "$t2" -gt "$t1" ] && [ $((ack)) = $want ]
}
# judged_clean: CM7_2's SatCheck is judging CM7_0's values now (XcoreBad.seen advances) and
# neither direction has counted a bad read; the text in JUDGE
judged_clean() {
  local s0=-1
  pair "$S_BAD" && s0=$PB
  sleep 0.3
  pair "$S_BAD" || { JUDGE="XcoreBad not published"; return 1; }
  JUDGE="XcoreBad.bad $PA, judged $s0 then $PB"
  [ "$s0" -ge 0 ] && [ "$PB" -gt "$s0" ] && [ "$PA" = 0 ]
}
# turns_clean: the turns over CM7_2's bus advance and none went wrong; the text in TURNS
turns_clean() {
  local n0=-1
  pair "$S_TURNS" && n0=$PA
  sleep 0.3
  pair "$S_TURNS" || { TURNS="BusTurns not published"; return 1; }
  TURNS="BusTurns $n0 then $PA, bad $PB"
  [ "$n0" -ge 0 ] && [ "$PA" -gt "$n0" ] && [ "$PB" = 0 ]
}

# --- the boot manager's cells and state (bootmap.h) --------------------------------------------------
APP_BASE=$(xdef APP_BASE "$BMAP") C_REQ=$(xdef BOOTCELL_REQ_ADDR "$BMAP") C_INFO=$(xdef BOOTCELL_INFO_ADDR "$BMAP")
C_CAUSE=$(xdef BOOT_CAUSE_ADDR "$BMAP") INFO_MAGIC=$(xdef BOOTCELL_INFO_MAGIC "$BMAP")
[ -n "$APP_BASE" ] && [ -n "$C_REQ" ] && [ -n "$C_INFO" ] && [ -n "$C_CAUSE" ] && [ -n "$INFO_MAGIC" ] \
  || infra "the layout and the cells were not read from $BMAP"
# crash_record <core>: a core's crash record (boards/common/crash.h), its 16 words in W and its count in
# CRASHES, 0 where there is none
CRASH=$(xdef CRASH_ADDR "$BMAP") CRASH_MAGIC=$(xdef CRASH_MAGIC "$REPO/boards/common/crash.h")
CRASH_HUNG=$(xdef CRASH_HUNG "$REPO/boards/common/crash.h")
[ -n "$CRASH" ] && [ -n "$CRASH_MAGIC" ] && [ -n "$CRASH_HUNG" ] || infra "the crash records' place was not read from $BMAP and crash.h"
crash_record() {
  words $((CRASH + $1 * 64)) 16
  CRASHES=0
  [ $((W[0])) = $((CRASH_MAGIC)) ] && CRASHES=$((W[1]))
  return 0
}
# info_reason: the info cell's reason into REASON, -1 without its magic (bootmap.h BOOT_REASON_*:
# 0 a normal start, 2 the boot manager stayed)
info_reason() {
  words "$C_INFO" 2
  REASON=-1
  [ $((W[0])) = $((INFO_MAGIC)) ] && REASON=$((W[1]))
  return 0
}
# brd <var> <sym> <bytes> [...]: a global of the boot manager's image, read while it is the one running
brd() {
  local w
  while [ $# -ge 3 ]; do
    w=$(jl read "$BOOT_ELF" "$2" "$3" | tail -n 1) && [ -n "$w" ] || infra "the SWD read of the boot manager's $2 failed"
    printf -v "$1" '%d' "$w"
    shift 3
  done
}
# sat_still: CM7_2's tick does not move (its image is not running); the two reads in SAT_TICKS
sat_still() {
  local a b
  rd a sat:_tx_timer_system_clock
  sleep 0.5
  rd b sat:_tx_timer_system_clock
  SAT_TICKS="CM7_2's tick $a then $b"
  [ "$a" = "$b" ]
}

# --- 0. the boot manager without a valid application ----------------------------------------------
echo "--- the boot manager without a valid application (item 0)"
cp build/app-factory.img "$TMP/bad.img" || infra "cannot copy build/app-factory.img"
# one byte of the application changed, 4 KB in: past the image header and the vector table
B=$(od -An -tu1 -j 4096 -N 1 "$TMP/bad.img" | tr -d ' ')
[ -n "$B" ] || infra "build/app-factory.img is shorter than 4 KB"
printf "\\x$(printf '%02x' $((B ^ 0xFF)))" | dd of="$TMP/bad.img" bs=1 seek=4096 conv=notrunc status=none || infra "dd failed"
make LOOPBACK="$LOOPBACK" "$TMP/bad.img.elf" >"$TMP/build.log" 2>&1 || { echo "FAIL: build error (the changed image's ELF):"; tail -15 "$TMP/build.log"; exit 1; }
jl flash "$BOOT_ELF" "$TMP/bad.img.elf" "$SAT_ELF" >/dev/null || { echo "FAIL: jlink.sh flash failed (the changed image)"; exit 1; }
sleep 2
info_reason
brd B_REQ g_requested 1 B_OK g_app_ok 1 B_MHZ g_cpu_mhz 4 B_TF g_timebase_fault 4 B_CANF g_can_fault 4
[ "$REASON" = 2 ] && [ "$B_REQ" = 0 ] && [ "$B_OK" = 0 ] \
  && ok "the boot manager stayed: info cell reason 2, nothing requested, the application's check failed" \
  || fail "info cell reason $REASON (want 2), the boot manager's g_requested $B_REQ and g_app_ok $B_OK (want 0, 0)"
[ "$B_MHZ" = 240 ] && [ "$B_TF" = 0 ] && [ "$B_CANF" = 0 ] \
  && ok "on its own bring-up: g_cpu_mhz 240, the time base started, FlexCAN0's clock and pins set" \
  || fail "the boot manager's g_cpu_mhz $B_MHZ, g_timebase_fault $B_TF, g_can_fault $B_CANF (want 240, 0, 0)"
sat_still && ok "CM7_2 is not started: $SAT_TICKS" || fail "CM7_2 runs beside the boot manager: $SAT_TICKS"
sleep 12
info_reason
brd B_OK g_app_ok 1
STM1=$(reg 0x40274004) && sleep 0.2 && STM2=$(reg 0x40274004) || infra "the SWD read of STM_0 failed"
FREC=$(reg 0x4028C014) || infra "the SWD read of MC_RGM FREC failed"
[ "$REASON" = 2 ] && [ "$B_OK" = 0 ] && [ $((STM1)) != $((STM2)) ] && [ $((FREC)) = 0 ] \
  && ok "and is still there 12 s later (reason 2, its time base counting, no reset counted)" \
  || fail "12 s later: info cell reason $REASON, g_app_ok $B_OK, STM_0 $STM1 then $STM2, FREC $FREC (want 2, 0, a count that moves, 0)"

make LOOPBACK="$LOOPBACK" flash >"$TMP/flash.log" 2>&1 || { echo "FAIL: make flash failed:"; tail -15 "$TMP/flash.log"; exit 1; }
ok "make flash (boot-flash) returned 0: the boot manager, the application's factory image and CM7_2's image, reset into"
sleep 2
crash_record 0
RECS0=$CRASHES
note "CM7_0's record: $RECS0 crashes, the last ${W[*]}"
crash_record 1
RECS1=$CRASHES
note "CM7_2's record: $RECS1 crashes, the last ${W[*]}"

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
rd C2F g_core2_fault C2REG g_core2_fault_reg KHZ2 sat:g_core_khz TF2 sat:g_timebase_fault
[ "$C2F" = 0 ] && ok "CM7_0 started CM7_2: g_core2_fault 0" \
  || fail "g_core2_fault $C2F (s32k358frdm.h CORE2_FAULT_*), g_core2_fault_reg $(hex "$C2REG")"
[ "$TF2" = 0 ] && [ "$KHZ2" -ge 237600 ] && [ "$KHZ2" -le 242400 ] \
  && ok "CM7_2 took the time base as it runs and measures its core at $KHZ2 kHz against it" \
  || fail "CM7_2: g_timebase_fault $TF2, g_core_khz $KHZ2 (want 0 and 240000 within 1%)"

# --- 2/3/5. the kernel, the trace hooks and the Rx interrupt over one window ------------------------
echo "--- the kernel and the trace hooks (items 2, 3)"
NTHR=$(awk -F, '$1 == "thread" && $4 == 0 { n++ } END { print n + 0 }' "$MAN")
NTHR2=$(awk -F, '$1 == "thread" && $4 == 1 { n++ } END { print n + 0 }' "$MAN")
rd MADE _tx_thread_created_count MADE2 sat:_tx_thread_created_count
[ "$MADE" = "$NTHR" ] && [ "$MADE2" = "$NTHR2" ] && ok "$MADE threads exist on CM7_0 and $MADE2 on CM7_2, the ones $MAN names for each" \
  || fail "_tx_thread_created_count $MADE on CM7_0 and $MADE2 on CM7_2, and $MAN names $NTHR and $NTHR2"
timed irqA g_comm_can_irqs
timed rxA g_rx_count
timed rx2A sat:g_rx_count
timed irq2A sat:g_comm_can_irqs
pair "$S_TURNS" && TURNS_A=$PA || TURNS_A=0
timed tickA _tx_timer_system_clock
timed tick2A sat:_tx_timer_system_clock
rd HEAD_A g_head HEAD2_A sat:g_head
pair "$S_COUNT" && COUNT_A=$PA || COUNT_A=0
pair "$S_BAD" && SEEN_A=$PB || SEEN_A=0
own_beat && UPR_A=$UP_READS || UPR_A=0
STOPPED=0
END=$((TT[tickA] + WINDOW_S * 1000000))
while [ "$(mono_us)" -lt $END ]; do
  DHCSR=$(reg 0xE000EDF0) || infra "the SWD read of DHCSR failed"
  ((DHCSR & (1 << 17 | 1 << 19))) && STOPPED=$DHCSR
  sleep 1
done
timed irqB g_comm_can_irqs
timed rxB g_rx_count
timed rx2B sat:g_rx_count
timed irq2B sat:g_comm_can_irqs
pair "$S_TURNS" && TURNS_B=$PA TBAD_B=$PB || TURNS_B=0 TBAD_B=-1
rd UPLOST g_raw_can1_up_lost UNSENT sat:g_raw_can1_down_unsent
timed tickB _tx_timer_system_clock
timed tick2B sat:_tx_timer_system_clock
rd HEAD_B g_head HEAD2_B sat:g_head
pair "$S_COUNT" && COUNT_B=$PA || COUNT_B=0
pair "$S_BAD" && BAD_B=$PA SEEN_B=$PB || BAD_B=-1 SEEN_B=0
own_beat && UPR_B=$UP_READS UPBAD_B=$UP_BAD || UPR_B=0 UPBAD_B=-1
[ "$STOPPED" = 0 ] && ok "CM7_0 ran through the window: DHCSR never showed S_HALT or S_LOCKUP" \
  || fail "DHCSR $(hex "$STOPPED"): CM7_0 was halted or locked up"
# tick_rate <core's name> <A> <B>: the tick between two timed reads, 1000 a second within 2%
tick_rate() {
  local n=$((TV[$3] - TV[$2])) us=$((TT[$3] - TT[$2])) r
  r=$(awk -v n=$n -v us=$us 'BEGIN { printf "%.1f", n * 1e6 / us }')
  awk -v r="$r" 'BEGIN { exit !(r >= 980 && r <= 1020) }' \
    && ok "$1's ThreadX tick advanced $n in $(awk -v us=$us 'BEGIN { printf "%.1f", us / 1e6 }') s of host time: $r a second" \
    || fail "$1's ThreadX tick advanced $n in $((us / 1000)) ms of host time: $r a second, want 1000 within 2%"
}
tick_rate CM7_0 tickA tickB
tick_rate CM7_2 tick2A tick2B
[ $((HEAD_B)) -gt $((HEAD_A)) ] && [ $((HEAD2_B)) -gt $((HEAD2_A)) ] \
  && ok "the trace rings record: g_head $HEAD_A to $HEAD_B on CM7_0, $HEAD2_A to $HEAD2_B on CM7_2" \
  || fail "g_head $HEAD_A then $HEAD_B on CM7_0, $HEAD2_A then $HEAD2_B on CM7_2: a core pushed no record in the window"
rd LOAD g_load_bp
[ "$LOAD" -le 10000 ] && ok "CM7_0's load is measured: $(awk -v b="$LOAD" 'BEGIN { printf "%.1f", b / 100 }')% busy over the last window" \
  || fail "g_load_bp $(hex "$LOAD"): no load window closed (the execution-change hooks did not fire, or the trace clock stands)"
# xcore_map.h XCORE_LOAD_ADDR: a per-mille u16 a core, CM7_2's the second
words $X_LOAD 1
LOAD2=$((W[0] >> 16 & 0xFFFF))
[ $LOAD2 -ge 50 ] && [ $LOAD2 -le 600 ] && ok "CM7_2's load reaches CM7_0: $(awk -v p=$LOAD2 'BEGIN { printf "%.1f", p / 10 }')% (its FBs' work is about a tenth of the core)" \
  || fail "CM7_2's load slot reads $LOAD2 per mille, want 50..600 (SatLoad and SatChurn together are about a tenth of the core)"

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
  # 42 frames a second: the two CpuLoad frames together once a second, SatLoadFrame, XcoreFrame, BusFrame and
  # the NM frame ten times each. Those sent together may share a wake (a tenth fewer), a window's ends may each
  # cut a pair (2 either way), and the clocks differ (2%).
  awk -v n=$DIRQ -v us=$DTI 'BEGIN { w = 42 * us / 1e6; exit !(n >= 0.9 * w - 2 && n <= 1.02 * w + 2) }' \
    && ok "the Rx interrupt woke the comm thread $DIRQ times in the window: $IRATE a second, the node's 42 frames" \
    || fail "g_comm_can_irqs advanced $DIRQ in $((DTI / 1000)) ms: $IRATE a second, want 42 a second (a tenth fewer at most, 2 either way for the window's ends)"
  [ $EMPTY = 1 ] && ok "the comm thread empties the FIFO (ERFSR.ERFE seen)" \
    || fail "ERFSR $ERFSR: the FIFO never read empty in five reads"
else
  note "ECR $ECR, ESR1 $ESR1, $DIRQ Rx interrupts in the window (TXERRCNT 128 with nothing received: nobody acknowledges on J15)"
fi

# --- 6. the two cores -------------------------------------------------------------------------------
echo "--- the two cores (item 6)"
cores_joined && ok "the layout handshake completed for this build: $JOIN" || fail "the cores did not join: $JOIN"
# the manager's command {boot, wake, seq, mode} and CM7_2's acknowledgement {boot, wake, seq} (ecu/link.v)
NONCE=$(reg $X_OW_NONCE) || infra "the SWD read of the owner nonce failed"
if wide $X_LIFE_CMD 4; then
  CMD=("${L[@]}")
  L=()
  if wide $X_LIFE_ACK 3 && [ $((L[0])) = $((CMD[0])) ] && [ $((L[2])) = $((CMD[2])) ] && [ $((CMD[0])) = $((NONCE)) ]; then
    ok "the lifecycle crosses the cores: CM7_2 acknowledged command $((CMD[2])) (mode $((CMD[3]))) under this boot's identity $(hex "$NONCE")"
  else
    fail "the lifecycle command is {boot $(hex "${CMD[0]}"), seq $((CMD[2])), mode $((CMD[3]))} under owner nonce $(hex "$NONCE"); CM7_2's acknowledgement reads {${L[*]:-nothing}}"
  fi
else
  fail "no lifecycle command in the owner's window"
fi
DCOUNT=$((COUNT_B - COUNT_A)) DSEEN=$((SEEN_B - SEEN_A)) DUPR=$((UPR_B - UPR_A))
WIN_US=$((TT[tick2B] - TT[tick2A]))
# per_s <count>: a count over the window, a second
per_s() { awk -v n="$1" -v us=$WIN_US 'BEGIN { printf "%.0f", n * 1e6 / us }'; }
# near <count> <rate>: the count is that rate over the window within a tenth
near() { awk -v n="$1" -v r="$2" -v us=$WIN_US 'BEGIN { w = r * us / 1e6; exit !(n >= 0.9 * w && n <= 1.1 * w) }'; }
near $DCOUNT 100 && ok "an FB's signal crosses: SatCount advanced $DCOUNT in the window, $(per_s $DCOUNT) a second (SatLoad's 10 ms)" \
  || fail "SatCount advanced $DCOUNT in the window: $(per_s $DCOUNT) a second, want 100"
[ "$BAD_B" = 0 ] && near $DSEEN 1000 \
  && ok "CM7_0 to CM7_2: SatCheck judged $DSEEN reads of OwnBeat in the window ($(per_s $DSEEN) a second), and XcoreBad.bad is 0: none torn or out of order since boot, in either direction" \
  || fail "XcoreBad: bad $BAD_B (want 0), judged $DSEEN reads in the window ($(per_s $DSEEN) a second, want 1000)"
[ "$UPBAD_B" = 0 ] && near $DUPR 500 \
  && ok "CM7_2 to CM7_0: XcoreCheck took $DUPR SatStress values in the window ($(per_s $DUPR) a second), up_bad 0" \
  || fail "OwnBeat: up_bad $UPBAD_B (want 0), up_reads advanced $DUPR in the window ($(per_s $DUPR) a second, want 500)"

# --- 13. CM7_2's own bus ------------------------------------------------------------------------------
echo "--- CM7_2's bus, FlexCAN1 in loopback (item 13)"
# rate <name>: what a counter read as <name>A and <name>B advanced a second
rate() { awk -v n=$((TV[${1}B] - TV[${1}A])) -v us=$((TT[${1}B] - TT[${1}A])) 'BEGIN { printf "%.1f", n * 1e6 / us }'; }
# rate_ok <a second>: 200 within 2%, and a pair more or less at each end of the window
rate_ok() { awk -v r="$1" -v w="$WINDOW_S" 'BEGIN { d = 4 + 4 / w; exit !(r >= 200 - d && r <= 200 + d) }'; }
RX=$(rate rx) RX2=$(rate rx2)
rate_ok "$RX2" && [ $((TV[irq2B] - TV[irq2A])) -gt 0 ] && [ "$UNSENT" = 0 ] \
  && ok "CM7_2 sends and hears its bus: $RX2 frames a second, of the two every 10 ms, $(rate irq2) Rx interrupts a second, none of CM7_0's left unsent" \
  || fail "CM7_2's g_rx_count advanced $RX2 a second (want 200), its g_comm_can_irqs $(rate irq2), g_raw_can1_down_unsent $UNSENT (want 0)"
rate_ok "$RX" && [ "$UPLOST" = 0 ] && ok "and CM7_0 gets them: $RX a second, none lost between the cores" \
  || fail "CM7_0 got $RX frames a second from CM7_2's bus (want 200), g_raw_can1_up_lost $UPLOST (want 0)"
DTURNS=$((TURNS_B - TURNS_A))
awk -v n=$DTURNS -v us=$WIN_US 'BEGIN { exit !(n * 1e6 / us >= 20) }' && [ "$TBAD_B" = 0 ] \
  && ok "the turns over it, asked on CM7_2 and answered on CM7_0 with E2E, advanced $DTURNS in the window ($(per_s $DTURNS) a second), none late, damaged or lost since boot" \
  || fail "BusTurns advanced $DTURNS in the window ($(per_s $DTURNS) a second, want 20 at least), bad $TBAD_B (want 0)"

# --- 9. the journal -----------------------------------------------------------------------------------
echo "--- the journal (item 9)"
# the write floor ([nvm] min_write_ms): the comm thread journals a changed LoadCmd a floor after
# the boot, then a floor after each write
FLOOR_MS=$(awk '/^\[nvm\]/ { on = 1; next } /^\[/ { on = 0 } on && $1 == "min_write_ms" { print $3; exit }' ecu.toml)
[[ $FLOOR_MS =~ ^[0-9]+$ ]] || infra "[nvm] min_write_ms not read from ecu.toml"
# journal_last: the value the journal holds for LoadCmd, in LAST, read when no write is due for
# 15 s, so that the reset which follows, several probe sessions later, cannot race one. A write
# that is due and does not come is a failure.
journal_last() {
  local t now due tries
  for ((tries = 0; tries < 3; tries++)); do
    jrd t g_nvm_load_cmd_t 8 LAST g_nvm_load_cmd_a 4
    rd now _tx_timer_system_clock
    due=$((FLOOR_MS - (now - t / 1000)))
    [ $due -ge 15000 ] && return 0
    sleep $((due > 0 ? due / 1000 + 2 : 2))
  done
  fail "a journal write of LoadCmd is due and does not come: the last attempt $((t / 1000)) ms into the run, the tick at $now"
  return 1
}
# restored_last: this boot restored LAST, the whole 4-byte value; its words in RESTORED
restored_last() {
  local n v
  jrd n g_nvmres_load_cmd_n 2 v g_nvmres_load_cmd 4
  RESTORED="restored $n bytes, LoadCmd $v (the journal held $LAST)"
  [ "$n" = 4 ] && [ "$v" = "$LAST" ]
}
# a write in this run: the value last persisted is no longer the one the boot restored (the comm
# thread moves it only on a put the journal took; the time of the last attempt moves on a refused
# one too)
jrd RES_N g_nvmres_load_cmd_n 2 RES_V g_nvmres_load_cmd 4
[ "$RES_N" = 4 ] || RES_V=0
for ((i = 0; i < FLOOR_MS / 1000 + 10; i += 2)); do
  jrd PUT_T g_nvm_load_cmd_t 8 LAST g_nvm_load_cmd_a 4
  [ "$LAST" != "$RES_V" ] && break
  sleep 2
done
[ "$LAST" != "$RES_V" ] \
  && ok "LoadCmd is journaled, last $((PUT_T / 1000)) ms into the run (the floor is $FLOOR_MS ms): $LAST, the boot restored $RES_V" \
  || fail "no journal write took within $((FLOOR_MS / 1000 + 10)) s: the last attempt $((PUT_T / 1000)) ms into the run, the value still the boot's $RES_V (a journal with both halves full refuses every write: nvm_bench.sh --erase-journal empties it)"

# --- 7. the image's own reset -----------------------------------------------------------------------
echo "--- the image's reset (item 7)"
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
# self_reset [<gdb arguments>]: CM7_0 is sent into its image's diag_sys_reset through its GDB server,
# which is then ended; the arguments are GDB's, run first with the core halted (J-Link's flash
# breakpoints and flash download off, so a `call` there writes no flash). RESET_US is the host time as
# GDB let the core go.
self_reset() {
  "$JLINK" --device "$DEV" --range "$RANGE" gdbserver >"$TMP/gdb.log" 2>&1 &
  GDB_PID=$!
  local r=0
  if gdb_ready "$TMP/gdb.log"; then
    timeout 30 gdb-multiarch -q -batch "$ELF" -ex 'target remote :2331' -ex 'monitor flash breakpoints = 0' \
      -ex 'monitor flash download = 0' "$@" -ex 'set $pc = diag_sys_reset' \
      -ex 'monitor go' -ex 'detach' >"$TMP/gdb.out" 2>&1 || r=1
    RESET_US=$(mono_us)
  else
    r=1
  fi
  sleep 1
  kill "$GDB_PID" 2>/dev/null
  wait "$GDB_PID" 2>/dev/null
  GDB_PID=
  return $r
}
# came_back <what>: the chip was restarted by the image's own reset since the tick read BEFORE, and both
# images run as before it, LAST restored; a failure that says what is not so
came_back() {
  sleep 2
  rd AFTER _tx_timer_system_clock DES g_boot_des FES g_boot_fes FREC0 g_boot_frec
  FREC=$(reg 0x4028C014) || infra "the SWD read of MC_RGM FREC failed"
  # MC_RGM FES bit 29 is SW_FUNC ([HAL] S32K358_MC_RGM.h)
  if [ "$AFTER" -lt "$BEFORE" ] && [ "$DES" = 0 ] && [ "$FES" = $((0x20000000)) ] && [ "$FREC0" = 1 ] && [ $((FREC)) = 0 ] \
    && cores_joined && judged_clean && turns_clean && restored_last; then
    return 0
  fi
  cores_joined
  judged_clean
  turns_clean
  restored_last
  fail "$1: tick $BEFORE then $AFTER, boot DES $(hex "$DES") FES $(hex "$FES") FREC $FREC0, live FREC $FREC (want a restart, DES 0, FES 0x20000000, FREC 1 then 0); $JOIN; $JUDGE (want bad 0, judged advancing); $TURNS (want bad 0, advancing); $RESTORED"
  return 1
}
if [ "$RESETS" = 0 ]; then
  note "RESETS=0: item 7 not run"
elif command -v gdb-multiarch >/dev/null 2>&1 && command -v JLinkGDBServerCLExe >/dev/null 2>&1; then
  good=0
  for ((i = 1; i <= RESETS; i++)); do
    journal_last
    rd BEFORE _tx_timer_system_clock
    self_reset || { fail "reset $i: the GDB session did not run:"; tail -5 "$TMP/gdb.log" "$TMP/gdb.out" 2>/dev/null | sed 's/^/    /'; break; }
    came_back "reset $i" && good=$((good + 1))
  done
  # DCM_GPR DCMRWP1 ([HAL] S32K358_DCM_GPR.h:141, :105; docs/s32k358.md "Recovery mode")
  RWP1=$(reg 0x402AC400) || infra "the SWD read of DCMRWP1 failed"
  (((RWP1 & 0xC00000) == 0xC00000)) \
    && ok "the chip's start-up code is told to start this image after any number of resets (DCMRWP1 $RWP1: bits 22 and 23; its counts: destructive $(((RWP1 >> 11) & 15)), recovery $(((RWP1 >> 16) & 31)))" \
    || fail "DCMRWP1 $RWP1: bits 22 and 23 are not both set (reset.S sets them)"
  [ $good = "$RESETS" ] && ok "$good resets in a row: each a software functional reset (FES SW_FUNC, DES 0), counted once and the count cleared by the boot (FREC 0), both images running again and joined, each core judging the other's values again with none torn, the turns over CM7_2's bus going on, LoadCmd restored from the journal each time"
else
  note "gdb-multiarch or JLinkGDBServerCLExe not found: item 7 is not run (README.md says how by hand)"
fi

# --- 11. a hang of CM7_2 -----------------------------------------------------------------------------
echo "--- a hang of CM7_2 (item 11)"
journal_last
crash_record 0
C0=$CRASHES
crash_record 1
C1=$CRASHES
rd BEFORE _tx_timer_system_clock
# its number in CM7_2's watchdog is its trace id's (gen/trace-manifest.csv): entries of four words, from 1
SAT_MAIN=$(awk -F, '$1 == "thread" && $3 == "sat_main" && $4 == 1 { print $2; exit }' "$MAN")
[[ $SAT_MAIN =~ ^[1-9]$ ]] || infra "sat_main is not in $MAN"
# the first word of a thread's entry says where its passes are counted, 0 for the entry itself
# (boards/common/watch.h, struct watch_thread); g_start_ms is a constant of that image's judge. Through
# CM7_2's own port: the chip lets CM7_0's read that RAM only (docs/s32k358.md "The protection between the cores")
ENTRY=${ADDR[sat:g_watch]}
DEV=${DEV%_M7_0}_M7_2 jl write "$(hex $((ENTRY + 16 * (SAT_MAIN - 1))))" "$(hex "${ADDR[sat:g_start_ms]}")" || infra "the SWD write of CM7_2's g_watch failed"
if came_back "the hang of CM7_2"; then
  crash_record 0
  N0=$CRASHES
  crash_record 1
  # r[2] is the reason, r[12] the late threads, a bit each. A count stops at 255
  [ "$N0" = "$C0" ] && [ "$CRASHES" = $((C1 < 255 ? C1 + 1 : 255)) ] && [ $((W[2])) = $((CRASH_HUNG)) ] && [ $((W[12])) = $((1 << (SAT_MAIN - 1))) ] \
    && ok "CM7_2's watchdog found sat_main late, recorded the hang and had CM7_0 restart the chip over message unit 2: a software functional reset, both images running again and joined, $RESTORED" \
    || fail "CM7_2's record ($C1 crashes before, want one more, reason $((CRASH_HUNG)), late threads $((1 << (SAT_MAIN - 1)))): ${W[*]}; CM7_0's record counts $N0 crashes, $C0 before (want the same)"
fi

# --- 8. a debugger's reset --------------------------------------------------------------------------
echo "--- jlink.sh reset (item 8)"
journal_last
jl reset >/dev/null || infra "jlink.sh reset failed"
sleep 2
timed r1 _tx_timer_system_clock
sleep 1
timed r2 _tx_timer_system_clock
rd FES g_boot_fes CF g_clock_fault BFREC g_boot_frec
[ "${TV[r2]}" -gt "${TV[r1]}" ] && [ "${TV[r1]}" -lt 10000 ] && [ "$CF" = 0 ] \
  && ok "after jlink.sh reset CM7_0's image runs again: tick ${TV[r1]} then ${TV[r2]}, boot FES $(hex "$FES"), FREC $BFREC" \
  || fail "after jlink.sh reset: tick ${TV[r1]} then ${TV[r2]}, g_clock_fault $CF, boot FES $(hex "$FES")"
if cores_joined && judged_clean && turns_clean; then
  ok "and CM7_2's: $JOIN; $JUDGE; $TURNS"
else
  cores_joined
  judged_clean
  turns_clean
  fail "after jlink.sh reset the cores did not join: $JOIN; $JUDGE; $TURNS"
fi
restored_last && ok "and the journal's value: $RESTORED" || fail "after jlink.sh reset: $RESTORED"

# --- 10. the boot manager and the application -------------------------------------------------------
echo "--- the boot manager and the application (item 10)"
info_reason
HDR=$(reg "$APP_BASE") || infra "the SWD read of the image header failed"
# 'BLBT', the image header's magic (boot/boot.v)
[ "$REASON" = 0 ] && [ $((HDR)) = $((0x54424C42)) ] \
  && ok "the application was started by the boot manager (info cell reason 0), behind its image header at $(hex "$APP_BASE")" \
  || fail "info cell reason $REASON (want 0), $(hex "$APP_BASE") reads $HDR (want the image header's magic 0x54424c42)"
words "$C_CAUSE" 4
rd DES g_boot_des FES g_boot_fes FREC0 g_boot_frec SWT g_boot_swt0_cr
[ $((W[0])) = "$DES" ] && [ $((W[1])) = "$FES" ] && [ $((W[2])) = "$FREC0" ] && [ $((W[3])) = "$SWT" ] \
  && ok "its reset snapshot is what the boot manager's reset entry left: DES $(hex "$DES"), FES $(hex "$FES"), FREC $FREC0, SWT_0 CR $(hex "$SWT")" \
  || fail "the application's snapshot (DES $(hex "$DES"), FES $(hex "$FES"), FREC $FREC0, SWT_0 CR $(hex "$SWT")) is not the boot manager's ${W[*]}"
if command -v gdb-multiarch >/dev/null 2>&1 && command -v JLinkGDBServerCLExe >/dev/null 2>&1; then
  journal_last
  if self_reset -ex 'call boot_handoff_request(0)'; then
    T0=$RESET_US
    sleep 1
    # the request cell and the info cell in one session: [request magic, kind, -, -, info magic, reason]
    words "$C_REQ" 6
    REQ=${W[0]} REASON=-1
    [ $((W[4])) = $((INFO_MAGIC)) ] && REASON=$((W[5]))
    brd B_REQ g_requested 1 B_OK g_app_ok 1 B_HAND g_handoff 4
    sat_still
    STILL=$?
    # the stay lasts 10 s (below): what was read later than 8 s into it may be the application's
    READ_S=$((($(mono_us) - T0) / 1000000))
    if [ "$READ_S" -ge 8 ]; then
      fail "the handoff: the probe took $READ_S s to read the boot manager's state, too long to judge a 10 s stay"
    else
      [ $((REQ)) = 0 ] && [ "$REASON" = 2 ] && [ "$B_REQ" = 1 ] && [ "$B_OK" = 1 ] && [ "$B_HAND" = 1 ] \
        && ok "the handoff: the boot manager took the request (the cell consumed) and stays over a valid application, the session the bus tester's" \
        || fail "after the handoff: request cell $REQ (want 0), info cell reason $REASON (want 2), the boot manager's g_requested $B_REQ, g_app_ok $B_OK, g_handoff $B_HAND (want 1, 1, 1)"
      [ $STILL = 0 ] && ok "CM7_2 is not started beside it: $SAT_TICKS" || fail "CM7_2 runs beside the boot manager: $SAT_TICKS"
    fi
    # the programming session expires after 5 s of silence (S3), the stay 10 s after the boot (boot/prog.v)
    BACK=0
    for ((i = 0; i < 30; i++)); do
      info_reason
      [ "$REASON" = 0 ] && { BACK=1; break; }
      sleep 1
    done
    STAY_S=$((($(mono_us) - T0) / 1000000))
    sleep 2
    rd AFTER _tx_timer_system_clock DES g_boot_des FES g_boot_fes FREC0 g_boot_frec
    FREC=$(reg 0x4028C014) || infra "the SWD read of MC_RGM FREC failed"
    if [ $BACK = 1 ] && [ "$STAY_S" -ge 9 ] && [ "$AFTER" -gt 0 ] && [ "$DES" = 0 ] && [ "$FES" = $((0x20000000)) ] && [ "$FREC0" = 1 ] && [ $((FREC)) = 0 ] \
      && cores_joined && judged_clean && turns_clean && restored_last; then
      ok "with no tester it returned to the application after $STAY_S s: a software functional reset counted once (FREC 1, cleared), both images running and joined, $RESTORED"
    else
      cores_joined
      judged_clean
      turns_clean
      restored_last
      fail "the return: back $BACK after $STAY_S s (want within 30 s, not before 9), tick $AFTER, boot DES $(hex "$DES") FES $(hex "$FES") FREC $FREC0, live FREC $FREC (want DES 0, FES 0x20000000, FREC 1 then 0); $JOIN; $JUDGE; $TURNS; $RESTORED"
    fi
  else
    fail "the handoff: the GDB session did not run:"
    tail -5 "$TMP/gdb.log" "$TMP/gdb.out" 2>/dev/null | sed 's/^/    /'
  fi
else
  note "gdb-multiarch or JLinkGDBServerCLExe not found: the handoff of item 10 is not run"
fi

# --- 12. no crash nobody made ---------------------------------------------------------------------
echo "--- the crash records (item 12)"
crash_record 0
[ "$CRASHES" = "$RECS0" ] && ok "CM7_0 recorded no crash since the flash" \
  || fail "CM7_0's record counts $CRASHES crashes, $RECS0 after the flash: ${W[*]}"
crash_record 1
[ "$CRASHES" = $((RECS1 < 255 ? RECS1 + 1 : 255)) ] && ok "CM7_2 recorded none but item 11's" \
  || fail "CM7_2's record counts $CRASHES crashes, $RECS1 after the flash (want item 11's one more): ${W[*]}"

[ $rc = 0 ] && echo "PASS: s32k358_threadx + s32k358_cm7_2_app — the generated ThreadX node boots, ticks and records on both cores, its signals and lifecycle cross them untorn, CM7_2 drives a bus of its own, both images return from a reset and from a hang of CM7_2 with the journaled value, and the boot manager starts the application, stays without one and on a request, and returns (the bus checks: test/bus_bench.sh)" \
  || echo "FAILED"
exit $rc
