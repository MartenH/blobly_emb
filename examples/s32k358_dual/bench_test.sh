#!/usr/bin/env bash
# On-target test for the S32K358 two-core image (plan PR 3, "Passing looks like"): examples/
# s32k358_dual on the FRDM-A-S32K358, over SWD through scripts/jlink.sh and nothing else. It flashes
# both cores' images in one session and reads them while they run, from sessions that attach without
# halting a core (jlink.sh says how), but for the two steps that are about a debugger halting one.
# Both images' globals are read through CM7_0's access port, which reaches all of SRAM: a session
# on CM7_2's port now and then ends in a debugger's reset of the chip (docs/s32k358.md), so only
# the checks that are about that port use it. A restart of the chip during the run is a failure,
# named as one, with the reset MC_RGM recorded:
#
#   1. MC_ME PRTN0_CORE4 shows CM7_2 running from its own vector table, started by CM7_0
#      (g_core2_fault 0: it was found stopped and the start went through)
#   2. a full connect to CM7_2 (jlink.sh connect: the session J-Link's S32K3 support runs its RAM
#      initialisation in) returns its CPUID and a PC inside its image, and MSCM CPXNUM read through
#      each core's access port says 0 for CM7_0 and 2 for CM7_2
#   3. after that connect CM7_2's heartbeat advances and both canaries are intact
#   4. CM7_0's tally of CM7_2's pattern: at least 200,000 values read, none torn, none older than
#      the one before
#   5. the doorbells: no ring timed out on either core, and the rings one core sent agree with the
#      rings the other took (read CM7_0, CM7_2, CM7_0 in turn: the middle count lies between the
#      outer two, less the one ring that may be in flight)
#   6. DCMROD4 bit 31 (CM7_2 lockup) is clear, live and in the boot snapshot
#   8. what XRDC and SEMA42 hold unconfigured is printed, as CM7_0 read it at boot (dual.h
#      dual_domains_read); SEMA42's clock gate must have opened for it
#   9. two GDB servers on the one probe, one per core: each attaches, reads a PC inside its core's
#      image, resumes its core and detaches (needs gdb-multiarch and JLinkGDBServerCLExe; without
#      them it is by hand, README.md)
#   7. after jlink.sh reset CM7_0 starts CM7_2 again
#  10. a soak of SOAK_S seconds when given (the plan's is 600): every 30 s both canaries, the tally
#      and the doorbells as above, CM7_2's pattern count and both uptimes advancing, the boot's
#      reset count (g_boot_frec) as it was
# and at the end, soak or not, the memory-error status (ERM_0 and ERM_1 SR0..SR2, their gates opened
# at boot by dual.h dual_erm_open) reads 0, and FCCU NCF_S0 is printed beside its boot value.
#
# The board checks proper (the IVT, the clock against host time, the boot snapshot, DEMCR) are
# examples/s32k358_can/bench_test.sh's and are not repeated here.
#
# Exit: 0 = pass, 1 = a check FAILED or the tooling failed, 2 = SKIP (no --flash, no
# BLOB_S32K358_SERIAL, that J-Link not on USB, or the chip is not an S32K358). Needs scripts/
# jlink.sh's tools (JLinkExe, flock, timeout, arm-none-eabi-readelf/nm), awk and make.
#
# Usage: BLOB_S32K358_SERIAL=<S/N> [SOAK_S=600] [V=<v>] ./bench_test.sh --flash
#   This overwrites what the board's code flash holds from 0x00400000 and from 0x00480000
#   (docs/s32k358.md: restoring the factory image).
#
# Sources: [HAL] hal_nxp@76ba66a6 s32/drivers/s32k3/BaseNXP/header; [ARM] ARMv7-M Architecture
# Reference Manual.
set -uo pipefail
cd "$(dirname "$0")" || exit 1
REPO=../..
JLINK=$REPO/scripts/jlink.sh
ELF_O=build/cm7_0.elf
ELF_S=build/cm7_2.elf
SOAK_S=${SOAK_S:-0}

[ "${1:-}" = "--flash" ] || { echo "SKIP: this test flashes the board — pass --flash"; exit 2; }
SERIAL=${BLOB_S32K358_SERIAL:-}
[ -n "$SERIAL" ] || { echo "SKIP: BLOB_S32K358_SERIAL not set (the J-Link's S/N: the probe moves between boards)"; exit 2; }
[[ $SERIAL =~ ^[0-9]+$ ]] || { echo "FAIL: BLOB_S32K358_SERIAL '$SERIAL' is not a J-Link S/N (decimal digits)"; exit 1; }
[[ $SOAK_S =~ ^[0-9]{1,9}$ ]] || { echo "FAIL: SOAK_S '$SOAK_S' is not a whole number of seconds"; exit 1; }
SOAK_S=$((10#$SOAK_S)) # decimal: bash arithmetic would read 0600 as octal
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
GDB_PIDS=()
cleanup() {
  local p
  for p in "${GDB_PIDS[@]}"; do kill "$p" 2>/dev/null; done
  rm -rf "$TMP"
}
trap cleanup EXIT

# the devices and flash range jlink.sh is run with: board.mk's, the one statement of them
board_var() { awk -v k="$1" '$1 == k && $2 == "=" { print $3; exit }' "$REPO/boards/s32k358frdm/board.mk"; }
DEV_O=$(board_var JLINK_DEVICE)
DEV_S=$(board_var JLINK_DEVICE_SAT)
RANGE=$(board_var JLINK_FLASH_RANGE)
[ -n "$DEV_O" ] && [ -n "$DEV_S" ] && [ -n "$RANGE" ] \
  || { echo "FAIL: JLINK_DEVICE / JLINK_DEVICE_SAT / JLINK_FLASH_RANGE not read from boards/s32k358frdm/board.mk"; exit 1; }
# jld <device> <args>: one jlink.sh call; stdout to the caller, stderr kept and shown when it fails
jld() {
  local dev=$1
  shift
  "$JLINK" --device "$dev" --range "$RANGE" "$@" 2>"$TMP/jl.err"
  local rc=$?
  [ $rc = 0 ] || { echo "  jlink.sh --device $dev $* exited $rc:"; tail -n 20 "$TMP/jl.err" | sed 's/^/    /'; } >&2
  return $rc
}
jl() { jld "$DEV_O" "$@"; }
mono_us() { awk '{ printf "%.0f", $1 * 1000000 }' /proc/uptime; }
sleep_until() { # <mono us>
  local now
  now=$(mono_us)
  [ "$1" -gt "$now" ] && sleep "$(awk -v d=$(($1 - now)) 'BEGIN { printf "%.3f", d / 1e6 }')"
  return 0
}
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

echo "building + flashing s32k358_dual ..."
make all >"$TMP/build.log" 2>&1 || { echo "FAIL: build error:"; tail -15 "$TMP/build.log"; exit 1; }

# The globals read, per image (O: CM7_0's, S: CM7_2's), address and size from the ELFs about to be
# flashed, resolved before flashing so a failure here costs no flash.
SYMS_O=(g_canary g_blink g_uptime_us g_cpu_mhz g_clock_fault g_clock_fault_reg g_core_khz g_timebase_src
  g_timebase_fault g_core2_fault g_core2_fault_reg g_cpxnum g_sat_up g_hb g_reads g_tears g_regress
  g_half_us g_peer_taken g_peer_rung g_bell_timeouts g_doorbell_rung g_doorbell_taken g_domains
  g_erm_open g_boot_des g_boot_fes g_boot_frec g_boot_dcmrod4 g_boot_ncf_s0)
SYMS_S=(g_canary g_blink g_uptime_us g_cpu_mhz g_core_khz g_timebase_src g_timebase_fault g_cpxnum
  g_itcmcr g_dtcmcr g_release_id g_n g_half_us g_peer_taken g_bell_timeouts g_doorbell_rung
  g_doorbell_taken)
declare -A ADDR SIZE LO NW
load_syms() { # <O|S> <elf> <sym...>
  local tag=$1 elf=$2 a s n e lo=-1 hi=0
  shift 2
  while read -r a s _ n; do
    ADDR[$tag:$n]=$((16#$a)) SIZE[$tag:$n]=$((16#$s))
  done < <(arm-none-eabi-nm -S "$elf" | awk 'NF == 4')
  for n in "$@"; do
    [ -n "${ADDR[$tag:$n]:-}" ] || infra "no symbol $n (with a size) in $elf"
    a=${ADDR[$tag:$n]}
    e=$((a + ${SIZE[$tag:$n]}))
    { [ "$lo" = -1 ] || [ "$a" -lt "$lo" ]; } && lo=$a
    [ "$e" -gt $hi ] && hi=$e
  done
  # the span of RAM holding them all, read in one session so the values are of one moment
  LO[$tag]=$((lo & ~3))
  NW[$tag]=$(((hi - ${LO[$tag]} + 3) / 4))
  [ "${NW[$tag]}" -le 1024 ] || infra "the globals read from $elf spread over $((${NW[$tag]} * 4)) bytes of RAM"
  a=$(arm-none-eabi-nm "$elf" | awk '$3 == "__vector_table" { print $1; exit }')
  [ -n "$a" ] || infra "no symbol __vector_table in $elf"
  ADDR[$tag:__vector_table]=$((16#$a))
}
load_syms O "$ELF_O" "${SYMS_O[@]}"
load_syms S "$ELF_S" "${SYMS_S[@]}"
VT_O=${ADDR[O:__vector_table]} VT_S=${ADDR[S:__vector_table]}
IMG=$((0x80000)) # each core's half megabyte of block 0 (bare.ld, bare_cm7_2.ld)
in_image() { [ $(($1)) -ge "$2" ] && [ $(($1)) -lt $(($2 + IMG)) ]; } # <address> <image start>

jl flash "$ELF_O" "$ELF_S" >/dev/null || { echo "FAIL: jlink.sh flash failed"; exit 1; }
FLASHED=$(mono_us)
ok "jlink.sh flash loaded both images in one session and the IVT read back before the reset"

# read_block <name> <O|S>: one session over that image's globals, through CM7_0's access port;
# V[name:sym] the values (an array's words V[name:sym.i]), T0/T1[name] the host time around it
declare -A V T0 T1
read_block() {
  local name=$1 tag=$2 out a w s t0 t1 i
  local -a syms W=()
  if [ "$tag" = O ]; then syms=("${SYMS_O[@]}"); else syms=("${SYMS_S[@]}"); fi
  t0=$(mono_us)
  out=$(jl mem "$(hex "${LO[$tag]}")" "${NW[$tag]}") || infra "the SWD read of the $tag image's globals failed"
  t1=$(mono_us)
  while read -r a w; do W[a]=$((w)); done <<<"$out"
  for s in "${syms[@]}"; do
    a=${ADDR[$tag:$s]}
    [ -n "${W[$a]:-}" ] || infra "the read of the globals came back without $s"
    case ${SIZE[$tag:$s]} in
    4) V[$name:$s]=${W[$a]} ;;
    8) V[$name:$s]=$(((W[a + 4] << 32) | W[a])) ;;
    *) for ((i = 0; i < ${SIZE[$tag:$s]} / 4; i++)); do V[$name:$s.$i]=${W[$((a + 4 * i))]}; done ;;
    esac
  done
  T0[$name]=$t0 T1[$name]=$t1
}
v() { echo "${V[$1:$2]}"; } # v <name> <sym>
mid() { echo $(((${T0[$1]} + ${T1[$1]}) / 2)); }
# reg <device> <addr> [words]: one session, the words one a line
reg() { jld "$1" mem "$2" "${3:-1}" | awk '{ print $2 }'; }

CANARY_O=$((0xB10B1E55)) CANARY_S=$((0xB10B1E72))
canaries() { # <CM7_0 read> <CM7_2 read> <when>
  [ "$(v "$1" g_canary)" = $CANARY_O ] && [ "$(v "$2" g_canary)" = $CANARY_S ] && ok "both canaries intact $3" \
    || fail "$3: g_canary reads $(hex "$(v "$1" g_canary)") on CM7_0 (want $(hex $CANARY_O)), $(hex "$(v "$2" g_canary)") on CM7_2 (want $(hex $CANARY_S)) — an image is not running, or its RAM was written"
}
# tally <CM7_0 read> <when>: the pattern's reads so far, none torn, none out of order; and no ring
# CM7_2 left untaken
tally() {
  local r t g
  r=$(v "$1" g_reads) t=$(v "$1" g_tears) g=$(v "$1" g_regress)
  [ "$t" = 0 ] && [ "$g" = 0 ] && ok "$2: $r pattern values read, 0 torn, 0 out of order" \
    || fail "$2: of $r pattern values read, $t torn and $g not newer than the one before"
}
# continuous <earlier CM7_0 read> <later one> <when>: nothing restarted the chip between the two.
# The boot snapshot (MC_RGM DES and FES as this boot found them; bit 30 of either is a debugger's
# reset) is the same, and CM7_0's uptime advanced with host time: a restart drops it to near 0. The
# time base stands still while a debugger holds a core halted, which the 10 % allows for.
continuous() {
  local du dt
  du=$(($(v "$2" g_uptime_us) - $(v "$1" g_uptime_us)))
  dt=$(($(mid "$2") - $(mid "$1")))
  [ "$(v "$1" g_boot_des)" = "$(v "$2" g_boot_des)" ] && [ "$(v "$1" g_boot_fes)" = "$(v "$2" g_boot_fes)" ] \
    && awk -v u=$du -v t=$dt 'BEGIN { exit !(u >= 0.9 * t - 500000 && u <= 1.1 * t + 500000) }' && return 0
  fail "$3: g_uptime_us went $(v "$1" g_uptime_us) -> $(v "$2" g_uptime_us) us in $dt us of host time: the chip restarted (boot snapshot DES $(hex "$(v "$2" g_boot_des)"), FES $(hex "$(v "$2" g_boot_fes)"))"
  return 1
}
# core4: MC_ME PRTN0_CORE4 PCONF, PUPD, STAT, ADDR at 0x402DC1C0 ([HAL] S32K358_MC_ME.h): CM7_2's
# enable, its status and the vector table it was started at
core4() { # <when>
  local out
  out=$(reg "$DEV_O" 0x402DC1C0 4) || infra "the SWD read of MC_ME PRTN0_CORE4 failed"
  mapfile -t C4 <<<"$out"
  [ ${#C4[@]} = 4 ] || infra "the PRTN0_CORE4 read came back short"
  if (((C4[0] & 1) && (C4[2] & 1))) && [ $((C4[3])) = "$VT_S" ]; then
    ok "$1: PRTN0_CORE4 PCONF ${C4[0]}, STAT ${C4[2]}, ADDR ${C4[3]} — CM7_2 runs from its vector table"
  else
    fail "$1: PRTN0_CORE4 PCONF ${C4[0]}, STAT ${C4[2]}, ADDR ${C4[3]}; want CCE and CCS set and ADDR $(hex "$VT_S")"
  fi
}
# thread_mode <device> <core>: not halted, not locked up, in no exception ([ARM] DHCSR S_HALT bit
# 17, S_LOCKUP bit 19; ICSR VECTACTIVE bits 8:0; the doorbell's handler is the one exception these
# images take, and it returns in well under a microsecond). The core's own registers, so through
# its own access port, in one session: ICSR at 0xE000ED04 to DHCSR at 0xE000EDF0, 60 words
thread_mode() {
  local d i out
  out=$(reg "$1" 0xE000ED04 60) || infra "the SWD read of ICSR..DHCSR through $1 failed"
  i=$(sed -n 1p <<<"$out") d=$(sed -n 60p <<<"$out")
  [ -n "$d" ] || infra "the ICSR..DHCSR read through $1 came back short"
  if ((d & (1 << 17 | 1 << 19))) || (((i & 0x1FF) != 0 && (i & 0x1FF) != 16)); then
    fail "$2: DHCSR $d, ICSR $i — halted, locked up or in exception $((i & 0x1FF))"
  else
    ok "$2 runs: DHCSR $d, ICSR $i"
  fi
}

# --- 1. both cores, as the first reads find them ---------------------------------------------------
sleep_until $((FLASHED + 2000000))
read_block A O
read_block SA S
echo "--- both cores after the flash"
canaries A SA "after the flash"
MHZ=$(v A g_cpu_mhz) CF=$(v A g_clock_fault)
[ "$MHZ" = 240 ] && [ "$CF" = 0 ] && ok "CM7_0: board_clock_init reached PLL PHI0 (g_cpu_mhz 240, g_clock_fault 0)" \
  || fail "CM7_0: g_cpu_mhz $MHZ, g_clock_fault $CF, g_clock_fault_reg $(hex "$(v A g_clock_fault_reg)")"
[ "$(v A g_timebase_src)" = 2 ] && [ "$(v A g_timebase_fault)" = 0 ] && ok "CM7_0: STM_0 on FXOSC (g_timebase_src 2, g_timebase_fault 0)" \
  || fail "CM7_0: g_timebase_src $(v A g_timebase_src), g_timebase_fault $(v A g_timebase_fault)"
C2F=$(v A g_core2_fault)
[ "$C2F" = 0 ] && [ "$(v A g_sat_up)" = 1 ] && ok "CM7_0 found CM7_2 stopped, started it and saw its heartbeat (g_core2_fault 0, g_sat_up 1)" \
  || fail "g_core2_fault $C2F (board.c CORE2_FAULT_*), g_core2_fault_reg $(hex "$(v A g_core2_fault_reg)"), g_sat_up $(v A g_sat_up)"
core4 "item 1"
[ "$(v A g_cpxnum)" = 0 ] && [ "$(v SA g_cpxnum)" = 2 ] && ok "MSCM CPXNUM as each core read it: 0 on CM7_0, 2 on CM7_2" \
  || fail "MSCM CPXNUM read $(v A g_cpxnum) on CM7_0 and $(v SA g_cpxnum) on CM7_2, want 0 and 2 (board.c MSCM_CP_*)"
KHZ=$(v SA g_core_khz)
[ "$(v SA g_cpu_mhz)" = 240 ] && [ "$(v SA g_timebase_fault)" = 0 ] && awk -v k="$KHZ" 'BEGIN { exit !(k >= 237600 && k <= 242400) }' \
  && ok "CM7_2 on CM7_0's clock and time base: g_cpu_mhz 240, g_core_khz $KHZ, g_timebase_fault 0" \
  || fail "CM7_2: g_cpu_mhz $(v SA g_cpu_mhz), g_core_khz $KHZ (want 240000 within 1%), g_timebase_fault $(v SA g_timebase_fault) (board.c TIMEBASE_FAULT_*)"
# ITCMCR/DTCMCR: EN bit 0, SZ bits 6:3 ([ARM]): 64 KB and 128 KB are 7 and 8
IT=$(v SA g_itcmcr) DT=$(v SA g_dtcmcr)
(((IT & 1) && (DT & 1))) && ok "CM7_2's own TCMs enabled: ITCMCR $(hex "$IT"), DTCMCR $(hex "$DT")" \
  || fail "CM7_2: ITCMCR $(hex "$IT"), DTCMCR $(hex "$DT") — a TCM is not enabled"
[ "$(v SA g_release_id)" != 0 ] && ok "CM7_2 started under CM7_0's release $(hex "$(v SA g_release_id)")" \
  || fail "CM7_2's g_release_id is 0: it ran without CM7_0's release"

# --- 2, 3. a debugger's connect to CM7_2 -----------------------------------------------------------
echo "--- a connect to CM7_2"
out=$(jld "$DEV_S" connect) || infra "jlink.sh connect to $DEV_S failed"
CPUID_S=$(awk '$1 == "CPUID" { print $2 }' <<<"$out") PC_S=$(awk '$1 == "PC" { print $2 }' <<<"$out")
CPUID_O=$(reg "$DEV_O" 0xE000ED00) || infra "the SWD read of CM7_0's CPUID failed"
# a Cortex-M7: implementer 0x41, part number 0xC27 ([ARM] CPUID)
if [ $((CPUID_S & 0xFF00FFF0)) = $((0x4100C270)) ] && [ $((CPUID_S)) = $((CPUID_O)) ]; then
  ok "CM7_2's CPUID $CPUID_S: a Cortex-M7, as CM7_0's"
else
  fail "CM7_2's CPUID reads ${CPUID_S:-nothing}, CM7_0's $CPUID_O"
fi
in_image "$PC_S" "$VT_S" && ok "CM7_2 was halted at PC $PC_S, inside its image, and resumed" \
  || fail "CM7_2 was halted at PC ${PC_S:-?}, outside its image at $(hex "$VT_S")"
XO=$(reg "$DEV_O" 0x40260004) && XS=$(reg "$DEV_S" 0x40260004) || infra "the SWD read of MSCM CPXNUM failed"
[ $((XO)) = 0 ] && [ $((XS)) = 2 ] && ok "MSCM CPXNUM through each core's access port: $XO and $XS" \
  || fail "MSCM CPXNUM reads $XO through $DEV_O and $XS through $DEV_S, want 0 and 2"
read_block SB S
read_block B O
canaries B SB "after the connect"
[ "$(v SB g_n)" -gt "$(v SA g_n)" ] && [ "$(v B g_hb)" -gt "$(v A g_hb)" ] \
  && ok "CM7_2's heartbeat advances after the connect ($(v A g_hb) -> $(v B g_hb) as CM7_0 reads it)" \
  || fail "CM7_2's heartbeat did not advance after the connect: g_n $(v SA g_n) -> $(v SB g_n), CM7_0's g_hb $(v A g_hb) -> $(v B g_hb)"

# --- 4. the tally -----------------------------------------------------------------------------------
echo "--- the pattern"
tally B "item 4"
[ "$(v B g_reads)" -ge 200000 ] || fail "only $(v B g_reads) pattern values read so far, want 200,000"

# --- 5. the doorbells: CM7_2, CM7_0, CM7_2, CM7_0 in turn -------------------------------------------
echo "--- the doorbells"
read_block SC S
read_block C O
bells() { # <CM7_2 before> <CM7_0 between> <CM7_2 between> <CM7_0 after> <when>
  local good=1
  [ "$(v "$2" g_bell_timeouts)" = 0 ] && [ "$(v "$3" g_bell_timeouts)" = 0 ] \
    || { fail "$5: rings not taken within 100 ms: $(v "$2" g_bell_timeouts) of CM7_0's, $(v "$3" g_bell_timeouts) of CM7_2's"; good=0; }
  # CM7_0 took what CM7_2 rang: between CM7_2's count before, less the ring in flight, and after
  [ "$(v "$2" g_doorbell_taken)" -ge $(($(v "$1" g_doorbell_rung) - 1)) ] && [ "$(v "$2" g_doorbell_taken)" -le "$(v "$3" g_doorbell_rung)" ] \
    || { fail "$5: CM7_0 took $(v "$2" g_doorbell_taken) rings; CM7_2 had rung $(v "$1" g_doorbell_rung) before that read and $(v "$3" g_doorbell_rung) after"; good=0; }
  [ "$(v "$3" g_doorbell_taken)" -ge $(($(v "$2" g_doorbell_rung) - 1)) ] && [ "$(v "$3" g_doorbell_taken)" -le "$(v "$4" g_doorbell_rung)" ] \
    || { fail "$5: CM7_2 took $(v "$3" g_doorbell_taken) rings; CM7_0 had rung $(v "$2" g_doorbell_rung) before that read and $(v "$4" g_doorbell_rung) after"; good=0; }
  [ "$(v "$4" g_doorbell_rung)" -gt "$(v "$2" g_doorbell_rung)" ] && [ "$(v "$3" g_doorbell_rung)" -gt "$(v "$1" g_doorbell_rung)" ] \
    || { fail "$5: the rings do not advance (CM7_0 $(v "$2" g_doorbell_rung) -> $(v "$4" g_doorbell_rung), CM7_2 $(v "$1" g_doorbell_rung) -> $(v "$3" g_doorbell_rung))"; good=0; }
  [ $good = 1 ] && ok "$5: CM7_0 rang $(v "$4" g_doorbell_rung) and CM7_2 took $(v "$3" g_doorbell_taken); CM7_2 rang $(v "$3" g_doorbell_rung) and CM7_0 took $(v "$2" g_doorbell_taken); 0 timeouts"
}
bells SB B SC C "item 5"
# the command channel: CM7_0 turns between two half-periods every 4 s, so the two reads may differ
HALF=$(v SC g_half_us)
{ [ "$HALF" = 125000 ] || [ "$HALF" = 500000 ]; } && ok "CM7_2 blinks at a half-period CM7_0 commanded ($HALF us; CM7_0 now commands $(v C g_half_us))" \
  || fail "CM7_2's half-period is $HALF us, which CM7_0 never commands (125000 or 500000)"

# --- 6. DCMROD4 -------------------------------------------------------------------------------------
echo "--- lockup, domains"
ROD4=$(reg "$DEV_O" 0x402AC20C) || infra "the SWD read of DCMROD4 failed"
SNAP4=$(v A g_boot_dcmrod4)
((ROD4 >> 31 || SNAP4 >> 31)) && fail "DCMROD4 bit 31 (CM7_2 lockup) set: live $ROD4, at boot $(hex "$SNAP4")" \
  || ok "DCMROD4 bit 31 (CM7_2 lockup) clear: live $ROD4, at boot $(hex "$SNAP4")"

# --- 8. XRDC and SEMA42 as CM7_0 found them (dual.h dual_domains_read's layout) -----------------------
d() { hex "$(v A "g_domains.$1")"; }
note "XRDC CR $(d 0) (GVLD, bit 0: $(($(v A g_domains.0) & 1))), HWCFG0..2 $(d 1) $(d 2) $(d 3)"
note "XRDC MDA_W0_0..7 $(d 4) $(d 5) $(d 6) $(d 7) $(d 8) $(d 9) $(d 10) $(d 11)"
note "MC_ME PRTN2_COFB0_STAT $(d 12) as found, $(d 13) after SEMA42's gate (REQ24) was asked for"
if (($(v A g_domains.13) & (1 << 24))); then
  ok "SEMA42 read behind its opened gate: GATE0..15 $(d 14) $(d 15) $(d 16) $(d 17), RSTGT $(d 18)"
else
  fail "SEMA42's clock gate did not open (PRTN2_COFB0_STAT $(d 13)): its gates were not read"
fi

# --- 9. two GDB servers on the one probe ------------------------------------------------------------
echo "--- two GDB servers"
gdb_server() { # <core> <log>: started in the background, its pid in GDB_PIDS
  "$JLINK" --device "$DEV_O" --range "$RANGE" gdbserver --core "$1" >"$2" 2>&1 &
  GDB_PIDS+=($!)
}
gdb_ready() { # <log> <pid>
  local i
  for i in $(seq 100); do
    grep -q 'Waiting for GDB connection' "$1" 2>/dev/null && return 0
    kill -0 "$2" 2>/dev/null || return 1
    sleep 0.2
  done
  return 1
}
# attaches (which halts the core), prints the PC, resumes the core and detaches. `monitor go` first:
# a detach from a halted core leaves it on a breakpoint of J-Link's own (docs/s32k358.md). GDB's
# output is taken whole, so it runs to its detach, and nothing is printed for a session that failed.
gdb_pc() { # <elf> <port>
  local out
  out=$(timeout 30 gdb-multiarch -q -batch "$1" -ex "target remote :$2" -ex 'info registers pc' -ex 'monitor go' -ex 'detach' 2>&1) || return 1
  awk '$1 == "pc" { print $2; exit }' <<<"$out"
}
if command -v gdb-multiarch >/dev/null 2>&1 && command -v JLinkGDBServerCLExe >/dev/null 2>&1; then
  gdb_server m7_0 "$TMP/gdb0.log"
  gdb_ready "$TMP/gdb0.log" "${GDB_PIDS[0]}" || { fail "the GDB server for CM7_0 did not come up:"; tail -5 "$TMP/gdb0.log" | sed 's/^/    /'; }
  gdb_server m7_2 "$TMP/gdb2.log"
  if gdb_ready "$TMP/gdb2.log" "${GDB_PIDS[1]}"; then
    ok "a second GDB server, for CM7_2, came up beside the first on the one probe"
    PC0=$(gdb_pc "$ELF_O" 2331) || PC0=
    PC2=$(gdb_pc "$ELF_S" 2341) || PC2=
    in_image "${PC0:-0}" "$VT_O" && in_image "${PC2:-0}" "$VT_S" \
      && ok "GDB halted each core through its own server: CM7_0 at $PC0, CM7_2 at $PC2, each inside its image" \
      || fail "GDB read PC ${PC0:-nothing} for CM7_0 and ${PC2:-nothing} for CM7_2, want one inside each image"
  else
    fail "the GDB server for CM7_2 did not come up beside CM7_0's:"
    tail -5 "$TMP/gdb2.log" | sed 's/^/    /'
  fi
  for p in "${GDB_PIDS[@]}"; do kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; done
  GDB_PIDS=()
  thread_mode "$DEV_O" "CM7_0, after its GDB session"
  thread_mode "$DEV_S" "CM7_2, after its GDB session"
  read_block SD S
  read_block D O
  canaries D SD "after the GDB sessions"
  [ "$(v D g_hb)" -gt "$(v C g_hb)" ] && [ "$(v D g_reads)" -gt "$(v C g_reads)" ] && ok "both cores run on after them" \
    || fail "after the GDB sessions CM7_2's heartbeat went $(v C g_hb) -> $(v D g_hb) and CM7_0's reads $(v C g_reads) -> $(v D g_reads)"
  tally D "after the GDB sessions"
else
  note "gdb-multiarch or JLinkGDBServerCLExe not found: item 9 is by hand (README.md)"
fi

# the sessions on CM7_2's port above (the connect, its GDB server) may have restarted the chip, and
# the reset below would hide it
read_block E O
continuous A E "through the debugger's sessions" \
  && ok "no restart since the flash: CM7_0's uptime is $(($(v E g_uptime_us) / 1000000)) s, $((($(mid E) - $(mid A)) / 1000000)) s after the first read at $(($(v A g_uptime_us) / 1000000)) s"

# --- 7. jlink.sh reset ------------------------------------------------------------------------------
echo "--- jlink.sh reset"
RESET0=$(mono_us)
jl reset >/dev/null || { echo "FAIL: jlink.sh reset failed"; exit 1; }
sleep_until $(($(mono_us) + 2000000))
read_block R O
read_block SR S
canaries R SR "after the reset"
SINCE=$((${T1[R]} - RESET0))
[ "$(v R g_uptime_us)" -lt $SINCE ] && ok "g_uptime_us $(v R g_uptime_us): CM7_0 started again" \
  || fail "g_uptime_us $(v R g_uptime_us) us, more than the $SINCE us since the reset: CM7_0 did not restart"
[ "$(v R g_core2_fault)" = 0 ] && [ "$(v R g_sat_up)" = 1 ] && ok "CM7_0 found CM7_2 stopped by the reset and started it again (g_core2_fault 0, g_sat_up 1)" \
  || fail "after the reset: g_core2_fault $(v R g_core2_fault) (1: CM7_2 was still running), g_core2_fault_reg $(hex "$(v R g_core2_fault_reg)"), g_sat_up $(v R g_sat_up)"
core4 "item 7"
note "the reset that started this boot: DES $(hex "$(v R g_boot_des)"), FES $(hex "$(v R g_boot_fes)")"

# --- 10. the soak -----------------------------------------------------------------------------------
PO=R PS=SR
if [ "$SOAK_S" -gt 0 ]; then
  echo "--- soak, $SOAK_S s"
  START=$(mid R)
  END=$((START + SOAK_S * 1000000))
  n=0 soak_ok=1 rc_before=$rc
  while [ "$(mono_us)" -lt "$END" ]; do
    sleep_until $(($(mid $PO) + 30000000))
    n=$((n + 1))
    read_block "O$n" O
    read_block "S$n" S
    at="soak +$((($(mid "O$n") - START) / 1000000)) s"
    [ "$(v "O$n" g_canary)" = $CANARY_O ] && [ "$(v "S$n" g_canary)" = $CANARY_S ] || fail "$at: a canary changed"
    [ "$(v "O$n" g_tears)" = 0 ] && [ "$(v "O$n" g_regress)" = 0 ] || fail "$at: $(v "O$n" g_tears) torn, $(v "O$n" g_regress) out of order"
    [ "$(v "O$n" g_bell_timeouts)" = 0 ] && [ "$(v "S$n" g_bell_timeouts)" = 0 ] || fail "$at: doorbell timeouts $(v "O$n" g_bell_timeouts) and $(v "S$n" g_bell_timeouts)"
    # 32-bit counts, which wrap in a soak of hours: a difference of 0 is what stopped means
    ((($(v "S$n" g_n) - $(v $PS g_n)) & 0xFFFFFFFF)) && ((($(v "O$n" g_reads) - $(v $PO g_reads)) & 0xFFFFFFFF)) || fail "$at: CM7_2's pattern count or CM7_0's reads stopped"
    # a reset would drop uptime to near 0; 10% a step leaves room for the sessions' own jitter
    for pair in "O$n:$PO:CM7_0" "S$n:$PS:CM7_2"; do
      IFS=: read -r cur prev who <<<"$pair"
      du=$(($(v "$cur" g_uptime_us) - $(v "$prev" g_uptime_us)))
      dt=$(($(mid "$cur") - $(mid "$prev")))
      awk -v u=$du -v t=$dt 'BEGIN { exit !(u >= 0.9 * t && u <= 1.1 * t) }' \
        || fail "$at: $who's g_uptime_us advanced $du us in $dt us of host time"
    done
    # a functional reset is counted in the next boot's FREC, which the bench's debugger reset is not
    [ "$(v "O$n" g_boot_frec)" = "$(v R g_boot_frec)" ] || fail "$at: g_boot_frec $(v R g_boot_frec) -> $(v "O$n" g_boot_frec): the chip took a functional reset"
    PO="O$n" PS="S$n"
  done
  [ $rc = $rc_before ] && soak_ok=1 || soak_ok=0
  DT=$(($(mid $PO) - START))
  [ $soak_ok = 1 ] && ok "$((DT / 1000000)) s in $n reads: canaries intact, $(v $PO g_reads) values read with 0 torn and 0 out of order, $(v $PO g_doorbell_rung) + $(v $PS g_doorbell_rung) rings with 0 timeouts, both uptimes continuous, no reset counted"
fi

# --- the end: the tally, the doorbells, memory errors ------------------------------------------------
echo "--- at the end"
# before the last reads, so that a restart the session on CM7_2's port caused is seen by them
thread_mode "$DEV_O" CM7_0
thread_mode "$DEV_S" CM7_2
read_block SY S
read_block Y O
read_block SZ S
read_block Z O
canaries Z SZ "at the end"
if continuous R Y "since the reset" && continuous Y Z "at the end"; then
  ok "no restart since jlink.sh reset: CM7_0's uptime is $(($(v Z g_uptime_us) / 1000000)) s"
  tally Z "at the end"
  bells SY Y SZ Z "at the end"
fi
# ERM SR0..SR2 at +0x10 ([HAL] S32K358_ERM.h:77-79), ERM_0 at 0x4025C000 and ERM_1 at 0x4000C000;
# each event bit is a memory's correctable or non-correctable error since the gate opened
EO=$(v Z g_erm_open)
if [ "$EO" = 3 ]; then
  E0=$(reg "$DEV_O" 0x4025C010 3) && E1=$(reg "$DEV_O" 0x4000C010 3) || infra "the SWD read of the ERM status registers failed"
  E0=$(tr '\n' ' ' <<<"$E0") E1=$(tr '\n' ' ' <<<"$E1")
  bad=0
  for w in $E0 $E1; do [ $((w)) = 0 ] || bad=1; done
  [ $bad = 0 ] && ok "no memory error on record: ERM_0 SR0..2 ${E0% }, ERM_1 SR0..2 ${E1% }" \
    || fail "a memory error is on record: ERM_0 SR0..2 ${E0% }, ERM_1 SR0..2 ${E1% }"
else
  fail "g_erm_open $EO: an ERM clock gate did not open at boot (bit 0 ERM_0, bit 1 ERM_1), so its status was not read"
fi
# FCCU NCF_S0 at 0x40384080 ([HAL] S32K358_FCCU.h:91)
NCF=$(reg "$DEV_O" 0x40384080) || infra "the SWD read of FCCU NCF_S0 failed"
note "FCCU NCF_S0: $NCF live, $(hex "$(v Z g_boot_ncf_s0)") at boot"
ROD4=$(reg "$DEV_O" 0x402AC20C) || infra "the SWD read of DCMROD4 failed"
((ROD4 >> 31)) && fail "DCMROD4 $ROD4: CM7_2 lockup (bit 31) set at the end" || ok "DCMROD4 $ROD4 at the end: no CM7_2 lockup"

[ $rc = 0 ] && echo "PASS: S32K358 two-core image — CM7_0 starts CM7_2, the pattern crosses untorn, the doorbells ring both ways, and a debugger on either core leaves both running" || echo "FAILED"
exit $rc
