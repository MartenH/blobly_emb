#!/usr/bin/env bash
# On-target test for the S32K358 bring-up (plan PR 1, "Passing looks like"): examples/s32k358_bringup
# on the FRDM-A-S32K358, over SWD through scripts/jlink.sh and nothing else. It flashes the image
# and reads it while it runs, from sessions that attach without halting the core or writing its RAM
# (jlink.sh says how), and asserts what the plan's pass list makes scriptable:
#
#   1. the chip reads part 358 (jlink.sh probe), or the test is SKIPPED: another board is no failure
#   2. jlink.sh flash returns 0 with a clean log (jlink.sh reads it), which says the IVT read back
#      BEFORE the first reset matched the image's (jlink.sh compares it in the load session and
#      resets only on a match); and after the reset the IVT and the vector table's SP and reset words
#      read back as the ELF has them
#   3. the clocks against host time. The time base: g_uptime_us, STM_0's count on the 16 MHz
#      crystal (board.c, THE TIME BASE), in two sessions ~55 s apart advances with host time within
#      3%, and board_timebase_init put it on FXOSC (g_timebase_src 2, g_timebase_fault 0). The core:
#      g_core_khz, SysTick's core cycles in 1 ms of STM_0, is 240000 within 1%, and
#      board_clock_init reached the PLL (g_cpu_mhz 240, g_clock_fault 0). Never CYCCNT: the DWT
#      counts only while a probe is attached (docs/s32k358.md)
#   4. g_blink advances between two sessions while g_canary, the boot snapshot and the live MC_RGM
#      DES/FES (cleared by reset.S, so 0) stay as they were: a connect neither reset the core nor
#      wrote its RAM
#   5. FREC is 0 and uptime continuous: over SOAK_S seconds when given (the plan's is 600)
#   7. the boot snapshot is printed whole; SWT_0's CR was read with WEN 0, and SWT_1's and SWT_2's
#      with WEN 0 too, or not at all because their clock gate was closed (a gated watchdog cannot
#      count; board.c opens no partition-2 gate)
#   8. DEMCR is printed, and VC_CORERESET (bit 0) armed FAILS: jlink.sh flash and reset write DEMCR
#      back to TRCENA alone after g and fail if the catch stays armed, so armed here means it was
#      armed again since
#  10. after jlink.sh reset the snapshot names a reset kind, and the live DES/FES read 0 again
# Also: the core runs in thread mode, neither halted nor locked up (DHCSR, ICSR), VTOR is the
# image's table, HSE_CONFIG_GPR3 bit 5 (SBAF recovery) is 0, and MVFR0 is single precision (D6).
# Item 6 (FCCU NCF_S0) is printed, both the boot copy and the live value, for the bench to record
# against its power-cycle baseline; items 9, 11 and 12, and what a failed LoadFile prints (item 2),
# are by hand (README.md).
#
# Exit: 0 = pass, 1 = a check FAILED or the tooling failed, 2 = SKIP (no --flash, no
# BLOB_S32K358_SERIAL, that J-Link not on USB, or the chip is not an S32K358). Nothing touches the
# probe before the SKIP checks but the identity read. Needs scripts/jlink.sh's tools (JLinkExe,
# flock, timeout, arm-none-eabi-readelf/nm) and arm-none-eabi-objcopy, od, gawk or mawk.
#
# Usage: BLOB_S32K358_SERIAL=<S/N> [SOAK_S=600] [V=<v>] ./bench_test.sh --flash
#   This overwrites what the board's code flash holds at 0x00400000 (docs/s32k358.md: restoring the
#   factory image).
#
# Sources: [HAL] hal_nxp@76ba66a6 s32/drivers/s32k3/BaseNXP/header; [ARM] ARMv7-M Architecture
# Reference Manual; [ST0] the step-0 bench reads (plan §3, docs/s32k358.md).
set -uo pipefail
cd "$(dirname "$0")" || exit 1
REPO=../..
JLINK=$REPO/scripts/jlink.sh
ELF=build/app.elf
SOAK_S=${SOAK_S:-0}

[ "${1:-}" = "--flash" ] || { echo "SKIP: this test flashes the board — pass --flash"; exit 2; }
SERIAL=${BLOB_S32K358_SERIAL:-}
[ -n "$SERIAL" ] || { echo "SKIP: BLOB_S32K358_SERIAL not set (the J-Link's S/N: the probe moves between boards)"; exit 2; }
[[ $SERIAL =~ ^[0-9]+$ ]] || { echo "FAIL: BLOB_S32K358_SERIAL '$SERIAL' is not a J-Link S/N (decimal digits)"; exit 1; }
[[ $SOAK_S =~ ^[0-9]{1,9}$ ]] || { echo "FAIL: SOAK_S '$SOAK_S' is not a whole number of seconds"; exit 1; }
SOAK_S=$((10#$SOAK_S)) # decimal: bash arithmetic would read 0600 as octal
for t in arm-none-eabi-nm arm-none-eabi-objcopy od awk make; do
  command -v "$t" >/dev/null 2>&1 || { echo "FAIL: $t not found — bench tooling missing (infrastructure)"; exit 1; }
done

# The J-Link on USB, from sysfs alone (no tool, no probe): SEGGER's vendor id is 0x1366 (usb.ids),
# and its USB serial string is the S/N zero-padded to 12 digits (bench, V10.10a firmware). Absent:
# this bench has no such probe attached, a SKIP. Without sysfs (not Linux), the identity read below
# decides.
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
# host time in microseconds, monotonic; /proc/uptime's 10 ms steps are noise at these intervals
mono_us() { awk '{ printf "%.0f", $1 * 1000000 }' /proc/uptime; }
sleep_until() { # <mono us>
  local now; now=$(mono_us)
  [ "$1" -gt "$now" ] && sleep "$(awk -v d=$(($1 - now)) 'BEGIN { printf "%.3f", d / 1e6 }')"
  return 0
}
hex() { printf '0x%08x' "$1"; }

rc=0
fail() { echo "  FAIL: $*"; rc=1; }
ok() { echo "  ok: $*"; }
note() { echo "  note: $*"; }
infra() { echo "FAIL: $* (infrastructure)"; exit 1; }

# --- 1. the chip ---------------------------------------------------------------------------------
ID=$(jl probe) || infra "jlink.sh probe failed"
PART=$(awk '$1 == "MIDR1" { print $4 }' <<<"$ID")
[ "$PART" = 358 ] || { echo "SKIP: the chip on J-Link $SERIAL is part ${PART:-?}, not an S32K358 — on-target test not run"; exit 2; }
echo "S32K358 on J-Link $SERIAL: $(tr '\n' ' ' <<<"$ID")"

echo "building + flashing s32k358_bringup ..."
make all >"$TMP/build.log" 2>&1 || { echo "FAIL: build error:"; tail -15 "$TMP/build.log"; exit 1; }

# Every symbol read, address and size from the ELF about to be flashed (nm -S), resolved BEFORE
# flashing so a failure here costs no flash. The boot snapshot's names are s32k358frdm.h's.
SNAP=(g_boot_des g_boot_fes g_boot_frec g_boot_swt0_cr g_boot_swt1_cr g_boot_swt2_cr g_boot_ncf_s0
  g_boot_dcmrod4 g_boot_dcmrof19 g_boot_dcmrof20 g_boot_mvfr0 g_boot_rwsc_before)
SYMS=(g_canary g_blink g_uptime_us g_cpu_mhz g_clock_fault g_clock_fault_reg g_core_khz g_timebase_src
  g_timebase_fault g_timebase_fault_reg "${SNAP[@]}")
declare -A ADDR SIZE
while read -r a s _ n; do
  ADDR[$n]=$((16#$a)) SIZE[$n]=$((16#$s))
done < <(arm-none-eabi-nm -S "$ELF" | awk 'NF == 4')
for s in "${SYMS[@]}"; do
  [ -n "${ADDR[$s]:-}" ] || infra "no symbol $s (with a size) in $ELF"
done
for s in __vector_table board_reset_entry; do
  a=$(arm-none-eabi-nm "$ELF" | awk -v s="$s" '$3 == s { print $1; exit }')
  [ -n "$a" ] || infra "no symbol $s in $ELF"
  ADDR[$s]=$((16#$a))
done
# the span of RAM holding them all, read in one session so the values are of one moment
LO=-1 HI=0
for s in "${SYMS[@]}"; do
  a=${ADDR[$s]} e=$((ADDR[$s] + SIZE[$s]))
  { [ "$LO" = -1 ] || [ "$a" -lt "$LO" ]; } && LO=$a
  [ "$e" -gt $HI ] && HI=$e
done
LO=$((LO & ~3))
NW=$(((HI - LO + 3) / 4))
[ $NW -le 1024 ] || infra "the globals read spread over $((NW * 4)) bytes of RAM, more than one read should take"

# the IVT and the vector table's first two words as linked
arm-none-eabi-objcopy -O binary -j .ivt "$ELF" "$TMP/ivt.bin" && arm-none-eabi-objcopy -O binary -j .isr_vector "$ELF" "$TMP/vec.bin" \
  || infra "objcopy could not extract .ivt/.isr_vector from $ELF"
words_of() { od -An -v -tx4 --endian=little "$1" | tr -s ' ' '\n' | sed '/^$/d; s/^/0x/'; }
mapfile -t IVT_ELF < <(words_of "$TMP/ivt.bin")
mapfile -t VEC_ELF < <(words_of "$TMP/vec.bin" | head -2)
[ ${#IVT_ELF[@]} = 64 ] && [ ${#VEC_ELF[@]} = 2 ] || infra "$ELF: .ivt is not 256 bytes, or .isr_vector is short"
[ $((VEC_ELF[1])) = $((ADDR[board_reset_entry] | 1)) ] \
  || fail "$ELF: the reset slot holds ${VEC_ELF[1]}, not board_reset_entry ($(hex $((ADDR[board_reset_entry] | 1))))"

jl flash "$ELF" >/dev/null || { echo "FAIL: jlink.sh flash failed"; exit 1; }
FLASHED=$(mono_us)
ok "jlink.sh flash returned 0 with a clean log, the IVT read back before the reset (item 2)"

# read_block <tag>: one session over the globals' span; V_<tag>[sym] the values, T0_<tag>/T1_<tag>
# the host time around it. W is indexed by address, so its subscripts are arithmetic.
declare -a W
read_block() {
  local out a w s t0 t1
  t0=$(mono_us)
  out=$(jl mem "$(hex $LO)" $NW) || infra "the SWD read of the globals failed"
  t1=$(mono_us)
  W=()
  while read -r a w; do W[a]=$((w)); done <<<"$out"
  declare -gA "V_$1"
  for s in "${SYMS[@]}"; do
    a=${ADDR[$s]}
    [ -n "${W[$a]:-}" ] || infra "the read of the globals came back without $s"
    if [ "${SIZE[$s]}" = 8 ]; then
      eval "V_$1[\$s]=\$(( (W[a + 4] << 32) | W[a] ))"
    else
      eval "V_$1[\$s]=\$(( W[a] ))"
    fi
  done
  eval "T0_$1=$t0 T1_$1=$t1"
}
v() { local -n m="V_$1"; echo "${m[$2]}"; } # v <tag> <sym>
mid() { local -n a="T0_$1" b="T1_$1"; echo $(((a + b) / 2)); }

# reg <addr> [words]: one session, the words one a line
reg() { jl mem "$1" "${2:-1}" | awk '{ print $2 }'; }
# the MC_RGM status: DES (+0x0), then FES, FERD, FBRE, FREC, FRET, DRET (+0x8..+0x1C) ([HAL]
# S32K358_MC_RGM.h:72-84; +0x4 is reserved, so two reads)
rgm() { # sets DES FES FREC
  DES=$(reg 0x4028C000) || infra "the SWD read of MC_RGM DES failed"
  local r; r=$(reg 0x4028C008 6) || infra "the SWD read of MC_RGM FES..DRET failed"
  FES=$(sed -n 1p <<<"$r") FREC=$(sed -n 4p <<<"$r")
}

# A canary that reads back says the image is the one that wrote it and nothing has written its RAM
CANARY=$((0xB10B1E55))
canary_ok() { [ "$(v "$1" g_canary)" = $CANARY ]; }

sleep_until $((FLASHED + 2000000)) # past the clock bring-up
read_block A
echo "--- the image, as the first read found it"
canary_ok A && ok "g_canary = $(hex $CANARY): the image runs" \
  || fail "g_canary = $(hex "$(v A g_canary)"), want $(hex $CANARY) — the image is not running, or its RAM was written"
MHZ=$(v A g_cpu_mhz) CF=$(v A g_clock_fault)
if [ "$MHZ" = 240 ] && [ "$CF" = 0 ]; then
  ok "board_clock_init reached PLL PHI0: g_cpu_mhz 240, g_clock_fault 0"
else
  fail "g_cpu_mhz $MHZ, g_clock_fault $CF (board.c CLOCK_FAULT_*), g_clock_fault_reg $(hex "$(v A g_clock_fault_reg)") — a step of the clock tree faulted (board.c's header says where the core is then)"
fi
TBS=$(v A g_timebase_src) TBF=$(v A g_timebase_fault)
if [ "$TBS" = 2 ] && [ "$TBF" = 0 ]; then
  ok "board_timebase_init started STM_0 on FXOSC: g_timebase_src 2, g_timebase_fault 0"
else
  fail "g_timebase_src $(hex "$TBS") (MUX_1 SELSTAT: 2 FXOSC, 0 FIRC), g_timebase_fault $TBF (board.c TIMEBASE_FAULT_*), g_timebase_fault_reg $(hex "$(v A g_timebase_fault_reg)") — the time base is not on the crystal"
fi
KHZ=$(v A g_core_khz)
awk -v k="$KHZ" 'BEGIN { exit !(k >= 237600 && k <= 242400) }' \
  && ok "g_core_khz $KHZ: the core runs at $(awk -v k="$KHZ" 'BEGIN { printf "%.3f", k / 1000 }') MHz against STM_0 (240 within 1%)" \
  || fail "g_core_khz $KHZ: the core's cycles in 1 ms of STM_0, want 240000 within 1% (0: STM_0 did not count)"

# item 7: the snapshot, whole; 0xFFFFFFFF is "not read" (s32k358frdm.h)
echo "  boot snapshot:"
for s in "${SNAP[@]}"; do printf '    %-20s %s\n' "$s" "$(hex "$(v A "$s")")"; done
SNAP_DES=$(v A g_boot_des) SNAP_FES=$(v A g_boot_fes)
note "reset that started this boot: DES $(hex "$SNAP_DES")$( ((SNAP_DES & 1)) && echo ' (F_POR: power-on)'), FES $(hex "$SNAP_FES"), FREC $(v A g_boot_frec)"
for s in g_boot_swt0_cr g_boot_swt1_cr g_boot_swt2_cr; do
  cr=$(v A $s)
  if [ "$cr" = $((0xFFFFFFFF)) ] && [ $s = g_boot_swt0_cr ]; then
    fail "$s not read: the image ran on a core other than CM7_0"
  elif [ "$cr" = $((0xFFFFFFFF)) ]; then
    # board.c reads SWT_1 and SWT_2 only where their partition-2 gate is already open, and opens
    # none: a watchdog whose clock is gated cannot count, which is what item 7 asks of it
    ok "$s not read: its partition-2 clock gate was closed at boot, so it cannot count"
  elif ((cr & 1)); then # SWT CR.WEN, bit 0 ([HAL] S32K358_SWT.h:116)
    fail "$s = $(hex "$cr"): WEN = 1 at reset (item 7 expects 0; SWT_0 is disabled by reset.S, SWT_1/2 by nobody)"
  else
    ok "$s = $(hex "$cr"): WEN = 0"
  fi
done
[ "$(v A g_boot_mvfr0)" = $((0x10110021)) ] && ok "MVFR0 0x10110021: single-precision FPU, as -mfpu=fpv5-sp-d16 builds for (D6)" \
  || fail "MVFR0 $(hex "$(v A g_boot_mvfr0)"), want 0x10110021 ([ST0])"
r19=$(v A g_boot_dcmrof19) r20=$(v A g_boot_dcmrof20)
note "DCMROF19 $(hex "$r19") LOCKSTEP_EN $(((r19 >> 29) & 1)); DCMROF20 $(hex "$r20") POR_WDG_EN $((r20 & 1)) ([ST0]: bit 29, bit 0)"

# item 2: the boot header and the reset path as flashed, from the IVT to the vector table's two
# first words, in one session
VT=${ADDR[__vector_table]}
NV=$(((VT + 8 - 0x00400000) / 4))
out=$(reg 0x00400000 $NV) || infra "the SWD read of the IVT failed"
mapfile -t FL <<<"$out"
[ ${#FL[@]} = "$NV" ] || infra "the IVT read came back short"
bad=0
for i in $(seq 0 63); do [ $((FL[i])) = $((IVT_ELF[i])) ] || bad=$((bad + 1)); done
[ $bad = 0 ] && ok "IVT at 0x00400000 reads back as ivt.S built it (boot word ${FL[1]}, vector table ${FL[3]})" \
  || fail "$bad IVT word(s) at 0x00400000 differ from the ELF's .ivt (first: ${FL[0]} ${FL[1]} ${FL[2]} ${FL[3]})"
[ $((FL[3])) = "$VT" ] || fail "IVT +0x0C holds ${FL[3]}, the vector table is linked at $(hex "$VT")"
i=$(((VT - 0x00400000) / 4))
[ $((FL[i])) = $((VEC_ELF[0])) ] && [ $((FL[i + 1])) = $((VEC_ELF[1])) ] \
  && ok "vector table at $(hex "$VT"): SP ${FL[i]}, reset ${FL[i + 1]} (board_reset_entry)" \
  || fail "vector table at $(hex "$VT") reads SP ${FL[i]}, reset ${FL[i + 1]}; the ELF has ${VEC_ELF[0]}, ${VEC_ELF[1]}"

# the core: running thread code, on the image's table
DHCSR=$(reg 0xE000EDF0) || infra "the SWD read of DHCSR failed"
# S_HALT bit 17, S_LOCKUP bit 19 ([ARM] DHCSR)
((DHCSR & (1 << 17 | 1 << 19))) && fail "DHCSR $DHCSR: the core is halted or locked up" || ok "DHCSR $DHCSR: running, not locked up"
out=$(reg 0xE000ED00 3) || infra "the SWD read of CPUID/ICSR/VTOR failed"
mapfile -t SCB3 <<<"$out"
[ ${#SCB3[@]} = 3 ] || infra "the CPUID/ICSR/VTOR read came back short"
# ICSR.VECTACTIVE, bits 8:0 ([ARM]): 0 in thread mode, where the main loop runs with no interrupt armed
(((SCB3[1] & 0x1FF) == 0)) && ok "ICSR ${SCB3[1]}: thread mode" \
  || fail "ICSR ${SCB3[1]}: in exception $((SCB3[1] & 0x1FF)) — a fault handler, not the loop"
[ $((SCB3[2])) = "$VT" ] && ok "VTOR ${SCB3[2]}: the image's table (set by reset.S)" || fail "VTOR ${SCB3[2]}, want $(hex "$VT")"
# item 8: DEMCR, VC_CORERESET bit 0 ([ARM]); TRCENA (bit 24) is the probe's: J-Link sets it on a
# connect and clears DEMCR when a session ends
DEMCR=$(reg 0xE000EDFC) || infra "the SWD read of DEMCR failed"
note "DEMCR $DEMCR ([ST0] read 0x01000000)"
((DEMCR & 1)) && fail "DEMCR VC_CORERESET is armed again since jlink.sh cleared it: a reset halts the core at its reset vector (the start session's log in ~/.cache/blob-jlink shows the write)"
# 0x4039C028 bit 5: SBAF recovery ([ST0] read 0xC0, bit 5 clear; not in hal_nxp's CONFIGURATION_GPR layout)
GPR3=$(reg 0x4039C028) || infra "the SWD read of HSE_CONFIG_GPR3 failed"
((GPR3 & 0x20)) && fail "HSE_CONFIG_GPR3 $GPR3: bit 5 set, SBAF is in recovery" || ok "HSE_CONFIG_GPR3 $GPR3: bit 5 clear, not in SBAF recovery"
# item 6: FCCU NCF_S0 at 0x40384080 ([HAL] S32K358_FCCU.h:91, :131)
NCF=$(reg 0x40384080) || infra "the SWD read of FCCU NCF_S0 failed"
note "FCCU NCF_S0: $NCF live, $(hex "$(v A g_boot_ncf_s0)") at boot — record against the power-cycle baseline (item 6)"
rgm
DES_A=$DES FES_A=$FES
[ $((DES)) = 0 ] && [ $((FES)) = 0 ] && ok "live MC_RGM DES $DES, FES $FES: cleared at boot" \
  || fail "live MC_RGM DES $DES, FES $FES, want 0: reset.S's write-1-to-clear (R3) did not clear them"
[ $((FREC)) = 0 ] && ok "MC_RGM FREC 0" || fail "MC_RGM FREC $FREC: functional resets escalated"

# --- 3, 4. ~55 s after the first read: near the top of the plan's 30-60 s, since a session's own
# length is the ratio's error and a longer interval divides it down -----------------------------
sleep_until $(($(mid A) + 55000000))
read_block C
rgm
DU=$(($(v C g_uptime_us) - $(v A g_uptime_us)))
DT=$(($(mid C) - $(mid A)))
echo "--- two sessions $((DT / 1000000)) s apart"
# the advance's bounds, from the sessions' edges: each value was read somewhere inside its session
LOB=$(awk -v u=$DU -v t=$((T1_C - T0_A)) 'BEGIN { printf "%.4f", u / t }')
HIB=$(awk -v u=$DU -v t=$((T0_C - T1_A)) 'BEGIN { printf "%.4f", u / t }')
RATIO=$(awk -v u=$DU -v t=$DT 'BEGIN { printf "%.4f", u / t }')
awk -v r="$RATIO" 'BEGIN { exit !(r >= 0.97 && r <= 1.03) }' \
  && ok "g_uptime_us advanced ${DU} us in ${DT} us of host time: x$RATIO (bounds $LOB..$HIB): the time base keeps host time" \
  || fail "g_uptime_us advanced ${DU} us in ${DT} us of host time: x$RATIO (bounds $LOB..$HIB), outside 3% — STM_0 does not count at the 16 MHz board.c divides by"
DB=$(($(v C g_blink) - $(v A g_blink)))
[ $DB -gt 0 ] && ok "g_blink advanced by $DB (D16 toggles)" \
  || fail "g_blink did not advance ($(v A g_blink) -> $(v C g_blink)): the loop is not running, or STM_0 does not count and board_now_us() has no time base"
canary_ok C && ok "g_canary unchanged" || fail "g_canary now $(hex "$(v C g_canary)"): the core reset, or a connect wrote its RAM"
same=1
for s in "${SNAP[@]}"; do [ "$(v A "$s")" = "$(v C "$s")" ] || { same=0; fail "$s changed: $(hex "$(v A "$s")") -> $(hex "$(v C "$s")") (a reset re-took the snapshot)"; }; done
[ $same = 1 ] && ok "the boot snapshot unchanged"
[ $((DES)) = $((DES_A)) ] && [ $((FES)) = $((FES_A)) ] && ok "live DES/FES unchanged ($DES, $FES)" \
  || fail "live DES $DES_A -> $DES, FES $FES_A -> $FES between two sessions"
[ $((FREC)) = 0 ] || fail "MC_RGM FREC $FREC"

# --- 5. the soak ----------------------------------------------------------------------------------
if [ "$SOAK_S" -gt 0 ]; then
  echo "--- soak, $SOAK_S s"
  END=$(($(mid A) + SOAK_S * 1000000))
  prev=C n=0 soak_ok=1
  while [ "$(mono_us)" -lt "$END" ]; do
    sleep_until $(($(mid $prev) + 30000000))
    n=$((n + 1))
    t=S$n
    read_block $t
    FREC=$(reg 0x4028C014) || infra "the SWD read of MC_RGM FREC failed"
    du=$(($(v $t g_uptime_us) - $(v $prev g_uptime_us)))
    dt=$(($(mid $t) - $(mid $prev)))
    # a reset would drop uptime to near 0; 10% per step leaves room for the sessions' own jitter
    if ! awk -v u=$du -v t=$dt 'BEGIN { exit !(u >= 0.9 * t && u <= 1.1 * t) }'; then
      fail "soak +$((($(mid $t) - $(mid A)) / 1000000)) s: g_uptime_us advanced $du us in $dt us of host time"
      soak_ok=0
    fi
    canary_ok $t || { fail "soak: g_canary $(hex "$(v $t g_canary)")"; soak_ok=0; }
    [ "$(v $t g_boot_des)" = "$(v A g_boot_des)" ] && [ "$(v $t g_boot_fes)" = "$(v A g_boot_fes)" ] \
      || { fail "soak: the boot snapshot changed (DES $(hex "$(v $t g_boot_des)"), FES $(hex "$(v $t g_boot_fes)")): the core reset"; soak_ok=0; }
    [ $((FREC)) = 0 ] || { fail "soak: MC_RGM FREC $FREC"; soak_ok=0; }
    unset "V_$prev"
    prev=$t
  done
  DU=$(($(v $prev g_uptime_us) - $(v A g_uptime_us)))
  DT=$(($(mid $prev) - $(mid A)))
  RATIO=$(awk -v u=$DU -v t=$DT 'BEGIN { printf "%.5f", u / t }')
  [ $soak_ok = 1 ] && ok "uptime continuous over $((DT / 1000000)) s in $n reads (x$RATIO of host time), FREC 0, no reset"
  awk -v r="$RATIO" 'BEGIN { exit !(r >= 0.97 && r <= 1.03) }' || fail "over the soak g_uptime_us ran at x$RATIO of host time"
fi

# --- 10. jlink.sh reset ---------------------------------------------------------------------------
echo "--- jlink.sh reset"
RESET0=$(mono_us)
jl reset >/dev/null || { echo "FAIL: jlink.sh reset failed"; exit 1; }
sleep_until $(($(mono_us) + 2000000))
read_block R
rgm
canary_ok R && ok "g_canary written again: the image runs" || fail "g_canary $(hex "$(v R g_canary)") after the reset"
SINCE=$((T1_R - RESET0)) # the reset ran inside the jlink.sh call, after RESET0
[ "$(v R g_uptime_us)" -lt $SINCE ] && ok "g_uptime_us $(v R g_uptime_us): the image started again" \
  || fail "g_uptime_us $(v R g_uptime_us) us, more than the $SINCE us since the reset: the core did not restart"
RD=$(v R g_boot_des) RF=$(v R g_boot_fes)
if [ "$RD" != 0 ]; then
  ok "the reset was destructive: snapshot DES $(hex "$RD"), FES $(hex "$RF")"
elif [ "$RF" != 0 ]; then
  ok "the reset was functional: snapshot FES $(hex "$RF")"
else
  fail "the snapshot names no reset (DES 0, FES 0): reset.S read neither register as set"
fi
[ $((DES)) = 0 ] && [ $((FES)) = 0 ] && ok "live MC_RGM DES/FES 0 again" \
  || fail "live MC_RGM DES $DES, FES $FES after the reset, want 0 (R3)"

[ $rc = 0 ] && echo "PASS: S32K358 bring-up — flashed, on PLL PHI0 at 240 MHz, running and read without disturbing it" || echo "FAILED"
exit $rc
