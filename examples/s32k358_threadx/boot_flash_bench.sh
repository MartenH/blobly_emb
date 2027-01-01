#!/bin/bash
# examples/s32k358_threadx/boot_flash_bench.sh — the boot manager writing the application slot, on
# the board (boards/s32k358frdm/flash_c40.c under -DBOARD_BOOT_IMAGE, boot/prog.v), driven through
# GDB: the boot manager's own functions are called on the chip, so every flash operation here is
# one its driver made and could refuse, and the download is the one its UDS server serves.
#
# NO BUS AND NO 0x29 HERE. The board's CAN connector is not wired on this bench and the chip has
# no entropy source for the challenge (docs/s32k358.md), so the requests a tester would send are
# handed to the server's handler by the debugger, and the unlock a passed 0x29 gives is set by
# the debugger. Everything behind that is the image's own: the session, the erase a sector per
# step, the staging of TransferData, the image check with its signature, the valid mark, the reset.
#
# WHAT IT WRITES: the application slot (bootmap.h), and nothing else: item 1 checks the driver
# refuses the boot manager's own region, CM7_2's image and everything outside the slot.
#
#   1. refusals: the boot manager's region, CM7_2's image, past the slot's end, another block,
#      UTEST, data-flash sector 0, an unaligned program: each refused, no operation started,
#      every lock left set
#   2. the driver in the slot's last sector, which the image does not reach: 32 bytes and a
#      128-byte page programmed and read back, with their times; a second program of a segment
#      refused; a segment made unreadable on purpose refused by bflash_read; the sector
#      erased, with its time; the boot manager's own region still what its ELF holds
#   3. an unreadable segment inside the application's image, as a download cut by a reset can
#      leave one: after a reset the boot manager's image check returns (no fault), refuses the
#      image and stays
#   4. a download through the server: 0x10 02, erase refused while locked, 0x29 answered as a
#      board without entropy answers it, then the slot erased a sector per step, the image
#      transferred in blocks, checked, marked; the slot read back against build/app.img
#   5. 0x11: the boot manager resets and starts the application it programmed; both cores run
#   6. the boot decision, measured first: a reset with nothing requested and the application
#      whole, in core cycles from the boot manager's entry to its jump, those of the image check
#      apart. What is left beside the check is under 1 ms: it waits for nothing else
#
# Usage: BLOB_S32K358_SERIAL=<S/N> ./boot_flash_bench.sh --flash
#   --flash is required: the images are built and flashed first, so the functions GDB calls are
#   the ones in build/boot/boot.elf. Needs gdb-multiarch and scripts/jlink.sh's tools.
set -u
cd "$(dirname "$0")" || exit 1
REPO=../..
JLINK="$REPO/scripts/jlink.sh"
BOOT_ELF=build/boot/boot.elf
ELF=build/app.elf
SAT_ELF=../s32k358_cm7_2_app/build/app.elf
IMG=build/app.img
BMAP="$REPO/boards/s32k358frdm/bootmap.h"
[ "${1:-}" = --flash ] && [ $# = 1 ] || { echo "usage: $0 --flash   (builds and flashes the images first)"; exit 1; }
[ -n "${BLOB_S32K358_SERIAL:-}" ] || { echo "FAIL: BLOB_S32K358_SERIAL is not set"; exit 1; }
command -v gdb-multiarch >/dev/null || { echo "FAIL: gdb-multiarch not found"; exit 1; }

TMP=$(mktemp -d)
SRV=
cleanup() {
	[ -z "$SRV" ] || kill "$SRV" 2>/dev/null
	rm -rf "$TMP"
}
trap cleanup EXIT

fail=0
pass() { echo "  PASS: $1"; }
bad() { echo "  FAIL: $1"; fail=1; }
# val <key>: the value GDB printed as `key=value` (empty if the session never got there)
val() { sed -n "s/^$1=//p" "$TMP/gdb.log" | tail -1; }
# is <key> <want> <what>: one printed value against the one expected
is() {
	local got
	got=$(val "$1")
	if [ "$got" = "$2" ]; then pass "$3"; else bad "$3 ($1 = '${got:-nothing}', want $2)"; fi
}
# num <key>: a printed number, 0 if the session never got there
num() {
	local v
	v=$(val "$1")
	echo "${v:-0}"
}
us() { echo $(($(num "$1") / 240)); } # a printed count of cycles of the 240 MHz core clock, in microseconds
# def <name>: a #define of bootmap.h, as a number
def() { awk -v k="$1" '$1 == "#define" && $2 == k { sub(/[uU]$/, "", $3); print $3; exit }' "$BMAP"; }
# be32 <n>: four bytes, most significant first, as a UDS request carries an address
be32() { printf '%02x %02x %02x %02x' $(($1 >> 24 & 255)) $(($1 >> 16 & 255)) $(($1 >> 8 & 255)) $(($1 & 255)); }
# req <hex bytes>: GDB commands that put a request at $buf, whole words at a time
req() {
	local b=("$@") i w
	for ((i = 0; i < ${#b[@]}; i += 4)); do
		w="${b[i + 3]:-00}${b[i + 2]:-00}${b[i + 1]:-00}${b[i]}"
		echo "set {unsigned}(\$buf + $i) = 0x$w"
	done
}

APP_BASE=$(($(def APP_BASE))) APP_SIZE=$(($(def APP_SIZE))) C_REQ=$(($(def BOOTCELL_REQ_ADDR))) C_INFO=$(($(def BOOTCELL_INFO_ADDR)))
REQ_MAGIC=$(($(def BOOTCELL_REQ_MAGIC))) INFO_MAGIC=$(($(def BOOTCELL_INFO_MAGIC)))
[ "$APP_BASE" != 0 ] && [ "$APP_SIZE" != 0 ] && [ "$C_REQ" != 0 ] && [ "$C_INFO" != 0 ] && [ "$REQ_MAGIC" != 0 ] && [ "$INFO_MAGIC" != 0 ] \
	|| { echo "FAIL: the layout and the cells were not read from $BMAP"; exit 1; }
LAST=$((APP_BASE + APP_SIZE - 0x2000)) # the slot's last sector

echo "building + flashing the boot manager, s32k358_threadx and s32k358_cm7_2_app ..."
make all >"$TMP/build.log" 2>&1 || { echo "FAIL: build error:"; tail -15 "$TMP/build.log"; exit 1; }
make image >"$TMP/build.log" 2>&1 || { echo "FAIL: build error (the image containers):"; tail -15 "$TMP/build.log"; exit 1; }
make flash >"$TMP/flash.log" 2>&1 || { echo "FAIL: flash error:"; tail -15 "$TMP/flash.log"; exit 1; }
LEN=$(stat -c %s "$IMG")
[ $((LEN + 0x2000)) -le "$APP_SIZE" ] || { echo "FAIL: $IMG ($LEN bytes) reaches the slot's last sector, which item 2 writes"; exit 1; }

echo "0. the boot manager's image:"
# the wait for an operation's end is in RAM and leaves it for nothing
HV=$(arm-none-eabi-nm "$BOOT_ELF" | awk '$3 == "hv" { print $1 }')
if [ -n "$HV" ] && [ $((16#$HV)) -ge $((0x20000000)) ]; then pass "hv is linked in RAM (0x$HV)"; else bad "hv is not in RAM (${HV:-no symbol})"; fi
CALLS=$(arm-none-eabi-objdump -d --no-show-raw-insn --disassemble=hv "$BOOT_ELF" | awk '$2 ~ /^(bl|blx|bx|b\.w)$/' | wc -l)
if [ "$CALLS" = 0 ]; then pass "hv calls nothing"; else bad "hv has $CALLS call(s) out of it"; fi
if arm-none-eabi-objdump -d --disassemble=run "$BOOT_ELF" | grep -q 'cpsid'; then pass "run masks interrupts around it"; else bad "run does not mask interrupts"; fi

# the image as TransferData blocks: 0x36, the block counter, 512 bytes; each a file of whole words
BLK=512
NBLK=$(((LEN + BLK - 1) / BLK))
for ((i = 0; i < NBLK; i++)); do
	n=$((LEN - i * BLK))
	[ "$n" -gt "$BLK" ] && n=$BLK
	{
		printf "\\x36\\x$(printf '%02x' $(((i + 1) & 255)))"
		dd if="$IMG" bs=1 skip=$((i * BLK)) count="$n" status=none
		head -c $(((4 - (n + 2) % 4) % 4)) /dev/zero
	} >"$TMP/b$i.bin"
	cat <<EOF
restore $TMP/b$i.bin binary \$buf
set \$n = boot__Prog__handle(&g_prog, \$buf, $((n + 2)), \$rsp)
if \$n != 2 || {unsigned char}\$rsp != 0x76
  if \$t_bad == 0
    printf "p_first_bad=block %d: %d bytes, 0x%x 0x%x 0x%x\n", $i, \$n, {unsigned char}\$rsp, {unsigned char}(\$rsp + 1), {unsigned char}(\$rsp + 2)
  end
  set \$t_bad = \$t_bad + 1
end
EOF
done >"$TMP/blocks.gdb"

{
	cat <<EOF
set confirm off
set pagination off
set breakpoint auto-hw on
target remote :2331
monitor flash breakpoints = 0
monitor flash download = 0
monitor halt
# 6. the boot decision, on the clock the reset left
monitor reset
maintenance flush register-cache
hbreak blob_entry
hbreak boot_slot_guard
hbreak boot_jump_app
continue
set {unsigned}0xE000EDFC = {unsigned}0xE000EDFC | 0x01000000
set {unsigned}0xE0001FB0 = 0xC5ACCE55
set {unsigned}0xE0001000 = {unsigned}0xE0001000 | 1
set \$c0 = {unsigned}0xE0001004
continue
set \$c1 = {unsigned}0xE0001004
continue
set \$c2 = {unsigned}0xE0001004
continue
printf "j_at_jump=%d\n", (unsigned)\$pc - ((unsigned)&boot_jump_app & ~1) < 16
printf "j_total_cycles=%u\n", {unsigned}0xE0001004 - \$c0
printf "j_check_cycles=%u\n", \$c2 - \$c1
# the core's source (MC_CGM MUX_0_CSS), its divider (MUX_0_DC_0) and FIRC's (CONFIG_REG_GPR)
printf "j_clock=%u %u %u\n", ({unsigned}0x402D8304 >> 24) & 15, ({unsigned}0x402D8308 >> 16) & 7, {unsigned}0x4039C064 & 3
delete
# the request the application leaves for the boot manager (boards/common/bootcell.h): stay
set {unsigned}$C_REQ = $REQ_MAGIC
set {unsigned}$((C_REQ + 4)) = 1
monitor reset
maintenance flush register-cache
hbreak diag__serve_step_T_boot__Prog_can__Channel
continue
printf "s_requested=%d\n", g_requested
printf "s_app_ok=%d\n", g_app_ok
set {unsigned}0xE000EDFC = {unsigned}0xE000EDFC | 0x01000000
set {unsigned}0xE0001FB0 = 0xC5ACCE55
set {unsigned}0xE0001000 = {unsigned}0xE0001000 | 1
# scratch: CM7_2's RAM, its image not started while the boot manager stays. Written a word at a
# time before any byte of it is: requests at \$buf, answers at \$rsp, a pattern at \$pat
set \$buf = (unsigned char *)0x20440000
set \$rsp = \$buf + 0x400
set \$pat = \$buf + 0x800
set \$i = 0
while \$i < 0xC00
  set {unsigned}(\$buf + \$i) = 0x11223344 + \$i * 0x01010101
  set \$i = \$i + 4
end
set \$S = $LAST
set \$A = $APP_BASE
printf "s_locks=0x%x 0x%x 0x%x 0x%x 0x%x 0x%x 0x%x\n", {unsigned}0x40268340, {unsigned}0x40268344, {unsigned}0x40268348, {unsigned}0x4026834C, {unsigned}0x40268350, {unsigned}0x40268358, {unsigned}0x4026835C

# 1. refusals
printf "r_boot_erase=%d\n", bflash_erase(0x00400000, 0x2000)
printf "r_boot_prog=%d\n", bflash_program(0x00400000, \$pat, 32)
printf "r_boot_last=%d\n", bflash_erase(\$A - 0x2000, 0x2000)
printf "r_into_slot=%d\n", bflash_erase(\$A - 8, 16)
printf "r_sat_erase=%d\n", bflash_erase(\$A + $APP_SIZE, 0x2000)
printf "r_sat_prog=%d\n", bflash_program(\$A + $APP_SIZE, \$pat, 32)
printf "r_past_end=%d\n", bflash_erase(\$S, 0x4000)
printf "r_prog_past_end=%d\n", bflash_program(\$S + 0x1FF8, \$pat, 16)
printf "r_block1=%d\n", bflash_erase(0x00600000, 0x2000)
printf "r_utest=%d\n", bflash_program(0x1B000000, \$pat, 32)
printf "r_dflash0=%d\n", bflash_erase(0x10000000, 0x2000)
printf "r_unaligned=%d\n", bflash_program(\$S + 4, \$pat, 8)
printf "r_mcr=0x%x\n", {unsigned}0x402EC000 & 0xFFFF
printf "r_locks=0x%x 0x%x 0x%x 0x%x 0x%x 0x%x 0x%x\n", {unsigned}0x40268340, {unsigned}0x40268344, {unsigned}0x40268348, {unsigned}0x4026834C, {unsigned}0x40268350, {unsigned}0x40268358, {unsigned}0x4026835C

# 2. the driver in the slot's last sector
printf "d_erase0=%d\n", bflash_erase(\$S, 0x2000)
set \$c0 = {unsigned}0xE0001004
printf "d_prog32=%d\n", bflash_program(\$S, \$pat, 32)
printf "d_prog32_cycles=%u\n", {unsigned}0xE0001004 - \$c0
set \$c0 = {unsigned}0xE0001004
printf "d_prog128=%d\n", bflash_program(\$S + 128, \$pat + 128, 128)
printf "d_prog128_cycles=%u\n", {unsigned}0xE0001004 - \$c0
set \$d = 0
set \$i = 0
while \$i < 32
  if {unsigned}(\$S + \$i) != {unsigned}(\$pat + \$i)
    set \$d = \$d + 1
  end
  set \$i = \$i + 4
end
set \$i = 128
while \$i < 256
  if {unsigned}(\$S + \$i) != {unsigned}(\$pat + \$i)
    set \$d = \$d + 1
  end
  set \$i = \$i + 4
end
printf "d_prog_diff=%d\n", \$d
printf "d_between=0x%x\n", {unsigned}(\$S + 32)
printf "d_read=%d\n", bflash_read(\$S + 128, \$rsp, 32)
set \$d = 0
set \$i = 0
while \$i < 32
  if {unsigned}(\$rsp + \$i) != {unsigned}(\$pat + 128 + \$i)
    set \$d = \$d + 1
  end
  set \$i = \$i + 4
end
printf "d_read_diff=%d\n", \$d
printf "d_prog_again=%d\n", bflash_program(\$S, \$pat + 64, 8)
# a segment programmed with two values whose mix the ECC cannot correct
set {unsigned}(\$pat + 256) = 0xFFFFFFFE
set {unsigned}(\$pat + 260) = 0xFFFFFFFF
set {unsigned}(\$pat + 264) = 0xFFFFFFFD
set {unsigned}(\$pat + 268) = 0xFFFFFFFF
printf "d_bad_first=%d\n", bflash_program(\$S + 0x100, \$pat + 256, 8)
printf "d_bad_second=%d\n", bflash_program(\$S + 0x100, \$pat + 264, 8)
printf "d_bad_rd64=%d\n", c40_rd64(\$S + 0x100, (unsigned *)(\$pat + 272), (unsigned *)(\$pat + 276))
printf "d_bad_read=%d\n", bflash_read(\$S + 0x100, \$rsp, 8)
printf "d_bad_read_over=%d\n", bflash_read(\$S + 0xF8, \$rsp, 24)
printf "d_bad_read_beside=%d\n", bflash_read(\$S + 0x108, \$rsp, 8)
printf "d_cfsr=0x%x\n", {unsigned}0xE000ED28
set \$c0 = {unsigned}0xE0001004
printf "d_erase=%d\n", bflash_erase(\$S, 0x2000)
printf "d_erase_cycles=%u\n", {unsigned}0xE0001004 - \$c0
printf "d_healed=%d\n", c40_rd64(\$S + 0x100, (unsigned *)(\$pat + 272), (unsigned *)(\$pat + 276))
printf "d_erased=0x%x 0x%x 0x%x\n", {unsigned}\$S, {unsigned}(\$S + 0x100), {unsigned}(\$S + 0x1FFC)
printf "d_mcr=0x%x\n", {unsigned}0x402EC000 & 0xFFFF
printf "d_locks=0x%x 0x%x 0x%x 0x%x 0x%x 0x%x 0x%x\n", {unsigned}0x40268340, {unsigned}0x40268344, {unsigned}0x40268348, {unsigned}0x4026834C, {unsigned}0x40268350, {unsigned}0x40268358, {unsigned}0x4026835C
echo d_sections_begin\n
compare-sections
echo d_sections_end\n

# 3. an unreadable segment inside the image (its padding before the vector table)
printf "t_before=0x%x 0x%x\n", {unsigned}(\$A + 0x100), {unsigned}(\$A + 0x104)
printf "t_bad_first=%d\n", bflash_program(\$A + 0x100, \$pat + 256, 8)
printf "t_bad_second=%d\n", bflash_program(\$A + 0x100, \$pat + 264, 8)
printf "t_bad_rd64=%d\n", c40_rd64(\$A + 0x100, (unsigned *)(\$pat + 272), (unsigned *)(\$pat + 276))
monitor reset
maintenance flush register-cache
continue
printf "t_stayed=1\n"
printf "t_requested=%d\n", g_requested
printf "t_app_ok=%d\n", g_app_ok
printf "t_info=0x%x %d\n", {unsigned}$C_INFO, {unsigned}$((C_INFO + 4))
printf "t_cfsr=0x%x\n", {unsigned}0xE000ED28
printf "t_hfsr=0x%x\n", {unsigned}0xE000ED2C
printf "t_ccr_bfhfnmign=%d\n", ({unsigned}0xE000ED14 >> 8) & 1
printf "t_fccu=0x%x\n", {unsigned}0x40384080
printf "t_resets=0x%x 0x%x\n", {unsigned}0x4028C000, {unsigned}0x4028C008
set {unsigned}0xE000EDFC = {unsigned}0xE000EDFC | 0x01000000
set {unsigned}0xE0001FB0 = 0xC5ACCE55
set {unsigned}0xE0001000 = {unsigned}0xE0001000 | 1
set \$i = 0
while \$i < 0xC00
  set {unsigned}(\$buf + \$i) = 0
  set \$i = \$i + 4
end

# 4. a download through the server
EOF
	req 10 02
	cat <<EOF
printf "p_session=%d 0x%x\n", boot__Prog__handle(&g_prog, \$buf, 2, \$rsp), {unsigned char}\$rsp
printf "p_session_now=%d\n", g_prog.srv.session
EOF
	req 31 01 ff 00 $(be32 "$APP_BASE") $(be32 "$APP_SIZE")
	cat <<EOF
printf "p_locked=%d 0x%x 0x%x 0x%x\n", boot__Prog__handle(&g_prog, \$buf, 12, \$rsp), {unsigned char}\$rsp, {unsigned char}(\$rsp + 1), {unsigned char}(\$rsp + 2)
EOF
	req 29 01 00 00
	cat <<EOF
printf "p_auth=%d 0x%x 0x%x 0x%x\n", boot__Prog__handle(&g_prog, \$buf, 4, \$rsp), {unsigned char}\$rsp, {unsigned char}(\$rsp + 1), {unsigned char}(\$rsp + 2)
# what a passed 0x29 sets
set var g_prog.unlocked = 1
EOF
	req 31 01 ff 00 $(be32 "$APP_BASE") $(be32 "$APP_SIZE")
	cat <<EOF
printf "p_erase=%d 0x%x 0x%x 0x%x\n", boot__Prog__handle(&g_prog, \$buf, 12, \$rsp), {unsigned char}\$rsp, {unsigned char}(\$rsp + 1), {unsigned char}(\$rsp + 2)
set \$steps = 0
set \$maxc = 0
while {unsigned char}\$rsp == 0x7F && {unsigned char}(\$rsp + 2) == 0x78 && \$steps < 200
  call boot__Prog__work_left(&g_prog)
  set \$c0 = {unsigned}0xE0001004
  set \$n = boot__Prog__step(&g_prog, (unsigned long long)board_now_us(), \$rsp)
  set \$c = {unsigned}0xE0001004 - \$c0
  if \$c > \$maxc
    set \$maxc = \$c
  end
  set \$steps = \$steps + 1
end
call boot__Prog__work_left(&g_prog)
printf "p_erase_steps=%d\n", \$steps
printf "p_erase_max_cycles=%u\n", \$maxc
printf "p_erase_answer=%d 0x%x 0x%x 0x%x 0x%x 0x%x\n", \$n, {unsigned char}\$rsp, {unsigned char}(\$rsp + 1), {unsigned char}(\$rsp + 2), {unsigned char}(\$rsp + 3), {unsigned char}(\$rsp + 4)
printf "p_healed=%d\n", c40_rd64(\$A + 0x100, (unsigned *)(\$pat + 272), (unsigned *)(\$pat + 276))
printf "p_erased=0x%x 0x%x 0x%x\n", {unsigned}\$A, {unsigned}(\$A + 0x100), {unsigned}(\$A + $APP_SIZE - 4)
EOF
	req 34 00 44 $(be32 "$APP_BASE") $(be32 "$LEN")
	cat <<EOF
printf "p_download=%d 0x%x %d\n", boot__Prog__handle(&g_prog, \$buf, 11, \$rsp), {unsigned char}\$rsp, ({unsigned char}(\$rsp + 2) << 8 | {unsigned char}(\$rsp + 3)) - 2
set \$t_bad = 0
source $TMP/blocks.gdb
printf "p_bad_blocks=%d\n", \$t_bad
EOF
	req 37
	cat <<EOF
printf "p_exit=%d 0x%x\n", boot__Prog__handle(&g_prog, \$buf, 1, \$rsp), {unsigned char}\$rsp
printf "p_mark_before=0x%x\n", {unsigned}(\$A + 32)
EOF
	req 31 01 ff 01
	cat <<EOF
printf "p_check=%d 0x%x 0x%x 0x%x\n", boot__Prog__handle(&g_prog, \$buf, 4, \$rsp), {unsigned char}\$rsp, {unsigned char}(\$rsp + 1), {unsigned char}(\$rsp + 2)
call boot__Prog__work_left(&g_prog)
set \$c0 = {unsigned}0xE0001004
set \$n = boot__Prog__step(&g_prog, (unsigned long long)board_now_us(), \$rsp)
printf "p_check_cycles=%u\n", {unsigned}0xE0001004 - \$c0
call boot__Prog__work_left(&g_prog)
printf "p_check_answer=%d 0x%x 0x%x 0x%x 0x%x 0x%x\n", \$n, {unsigned char}\$rsp, {unsigned char}(\$rsp + 1), {unsigned char}(\$rsp + 2), {unsigned char}(\$rsp + 3), {unsigned char}(\$rsp + 4)
printf "p_mark=0x%x\n", {unsigned}(\$A + 32)
dump binary memory $TMP/slot.bin \$A (\$A + $LEN)
printf "p_cfsr=0x%x\n", {unsigned}0xE000ED28
printf "p_mcr=0x%x\n", {unsigned}0x402EC000 & 0xFFFF
printf "p_locks=0x%x 0x%x 0x%x 0x%x 0x%x 0x%x 0x%x\n", {unsigned}0x40268340, {unsigned}0x40268344, {unsigned}0x40268348, {unsigned}0x4026834C, {unsigned}0x40268350, {unsigned}0x40268358, {unsigned}0x4026835C

# 5. the reset the tester asks for
EOF
	req 11 01
	cat <<EOF
printf "p_reset=%d 0x%x 0x%x\n", boot__Prog__handle(&g_prog, \$buf, 2, \$rsp), {unsigned char}\$rsp, {unsigned char}(\$rsp + 1)
printf "p_reset_pending=%d\n", g_prog.reset_pending
delete
monitor go
detach
quit
EOF
} >"$TMP/run.gdb"

echo "running the bench on the chip ($NBLK blocks of $BLK bytes; about a minute) ..."
"$JLINK" --device S32K358_M7_0 gdbserver >"$TMP/srv.log" 2>&1 &
SRV=$!
for _ in $(seq 1 40); do
	grep -q 'Waiting for GDB connection' "$TMP/srv.log" && break
	sleep 0.5
done
timeout 600 gdb-multiarch -q -batch "$BOOT_ELF" -x "$TMP/run.gdb" >"$TMP/gdb.log" 2>&1
GDB_RC=$?
sleep 1
kill "$SRV" 2>/dev/null
wait "$SRV" 2>/dev/null
SRV=
[ -z "${KEEP_LOG:-}" ] || cp "$TMP/gdb.log" "$KEEP_LOG"
[ "$GDB_RC" = 0 ] || bad "the GDB session ended with $GDB_RC: $(grep -v '^\[' "$TMP/gdb.log" | tail -3 | tr '\n' ' ')"

LOCKED="0xffffffff 0xffffffff 0xffffffff 0xffffffff 0xffffffff 0x1 0xfffffff"
is s_requested 1 "the boot manager stays when asked (the request cell)"
is s_app_ok 1 "over an application it found whole"
is s_locks "$LOCKED" "every lock set to begin with"

echo "1. refusals:"
is r_boot_erase 0 "an erase of the boot manager's first sector"
is r_boot_prog 0 "a program into the boot manager's region"
is r_boot_last 0 "an erase of the sector below the slot"
is r_into_slot 0 "an erase from below the slot into it"
is r_sat_erase 0 "an erase of CM7_2's image"
is r_sat_prog 0 "a program into CM7_2's image"
is r_past_end 0 "an erase from the slot past its end"
is r_prog_past_end 0 "a program past the slot's end"
is r_block1 0 "code block 1"
is r_utest 0 "UTEST"
is r_dflash0 0 "data-flash sector 0"
is r_unaligned 0 "an unaligned program"
is r_mcr 0x0 "no operation started"
is r_locks "$LOCKED" "every lock still set"

echo "2. the driver in the slot's last sector ($(printf '0x%08x' "$LAST")):"
is d_erase0 1 "the sector erased"
is d_prog32 1 "32 bytes programmed in $(us d_prog32_cycles) us"
is d_prog128 1 "a 128-byte page programmed in $(us d_prog128_cycles) us"
is d_prog_diff 0 "both read back"
is d_between 0xffffffff "the bytes between them untouched"
is d_read 1 "bflash_read"
is d_read_diff 0 "returns them"
is d_prog_again 0 "a second program of a segment refused by the array"
is d_bad_first 1 "the segment to spoil programmed once"
is d_bad_second 0 "its second program reported failed"
is d_bad_rd64 0 "it is unreadable"
is d_bad_read 0 "bflash_read fails on it"
is d_bad_read_over 0 "and on a read that crosses it"
is d_bad_read_beside 1 "not on the segment after it"
is d_cfsr 0x0 "no fault status left behind"
is d_erase 1 "the sector erased again in $(us d_erase_cycles) us, interrupts masked for it"
is d_healed 1 "the spoiled segment readable again"
is d_erased "0xffffffff 0xffffffff 0xffffffff" "and erased"
is d_mcr 0x0 "the interface given back"
is d_locks "$LOCKED" "every lock set again"
SEC=$(sed -n '/^d_sections_begin/,/^d_sections_end/p' "$TMP/gdb.log")
if grep -q 'matched' <<<"$SEC" && ! grep -q 'MIS-MATCHED' <<<"$SEC"; then
	pass "the boot manager's own image unchanged ($(grep -c 'matched' <<<"$SEC") sections against its ELF)"
else
	bad "the boot manager's image differs from its ELF: $(grep 'MIS-MATCHED' <<<"$SEC" | tr '\n' ' ')"
fi

echo "3. an unreadable segment inside the application's image:"
is t_before "0xffffffff 0xffffffff" "the segment at image offset 0x100 is padding"
is t_bad_first 1 "programmed once"
is t_bad_second 0 "its second program reported failed"
is t_bad_rd64 0 "it is unreadable"
is t_stayed 1 "after a reset the boot manager reaches its serve loop"
is t_app_ok 0 "it found the image not whole"
is t_requested 0 "with no request to stay"
is t_info "$(printf '0x%x' "$INFO_MAGIC") 2" "the info cell says it stayed for want of an application"
is t_cfsr 0x0 "no fault status left behind"
is t_hfsr 0x0 "no HardFault"
is t_ccr_bfhfnmign 0 "the guard's CCR bit cleared again"
echo "        FCCU NCF_S0 after the unreadable read: $(val t_fccu); reset status DES/FES: $(val t_resets)"

echo "4. a download through the boot manager's server:"
is p_session "6 0x50" "0x10 02 answered"
is p_session_now 2 "the programming session"
is p_locked "3 0x7f 0x31 0x33" "an erase refused while locked (0x33)"
is p_auth "3 0x7f 0x29 0x22" "0x29 01 refused (0x22): no entropy for a challenge on this chip"
is p_erase "3 0x7f 0x31 0x78" "unlocked by the debugger, the erase answered responsePending"
is p_erase_steps $((APP_SIZE / 0x2000)) "the slot erased a sector per step"
echo "        the longest step: $(us p_erase_max_cycles) us"
is p_erase_answer "5 0x71 0x1 0xff 0x0 0x0" "the routine's answer"
is p_healed 1 "the spoiled segment readable again"
is p_erased "0xffffffff 0xffffffff 0xffffffff" "the slot erased"
is p_download "4 0x74 $BLK" "0x34 answered, $BLK bytes a block"
is p_bad_blocks 0 "$NBLK TransferData blocks taken$([ -n "$(val p_first_bad)" ] && echo " (first refused: $(val p_first_bad))")"
is p_exit "1 0x77" "0x37 answered"
is p_mark_before 0xffffffff "the valid mark still erased"
is p_check "3 0x7f 0x31 0x78" "the check answered responsePending"
is p_check_answer "5 0x71 0x1 0xff 0x1 0x0" "the image verified ($(($(num p_check_cycles) / 240000)) ms)"
is p_mark 0x444c4156 "the valid mark written"
cp "$IMG" "$TMP/want.bin" && printf 'VALD' | dd of="$TMP/want.bin" bs=1 seek=32 conv=notrunc status=none
if [ -s "$TMP/slot.bin" ] && cmp -s "$TMP/slot.bin" "$TMP/want.bin"; then
	pass "the slot holds $IMG, with the mark ($LEN bytes)"
else
	bad "the slot differs from $IMG: $(cmp "$TMP/slot.bin" "$TMP/want.bin" 2>&1 | head -1)"
fi
is p_cfsr 0x0 "no fault status"
is p_mcr 0x0 "the interface given back"
is p_locks "$LOCKED" "every lock set again"

echo "5. the reset:"
is p_reset "2 0x51 0x1" "0x11 01 answered"
is p_reset_pending 1 "the reset pending when the boot manager was let go"
sleep 4
# word <addr>: one word over SWD; sym <elf> <symbol>: a 4-byte global of an image
word() { "$JLINK" --device S32K358_M7_0 mem "$(printf '0x%08x' "$1")" 1 2>/dev/null | awk '{ print $2 }'; }
sym() { "$JLINK" --device S32K358_M7_0 read "$1" "$2" 4 2>/dev/null | tail -n 1; }
MAGIC=$(word "$C_INFO")
REASON=$(word $((C_INFO + 4)))
if [ $((MAGIC)) = "$INFO_MAGIC" ] && [ $((REASON)) = 1 ]; then
	pass "the boot manager started the application (the info cell: the first start after a download)"
else
	bad "the info cell reads ${MAGIC:-nothing} ${REASON:-nothing}, want its magic and reason 1"
fi
for core in "CM7_0 $ELF" "CM7_2 $SAT_ELF"; do
	set -- $core
	a=$(sym "$2" _tx_timer_system_clock)
	sleep 0.5
	b=$(sym "$2" _tx_timer_system_clock)
	if [ -n "$a" ] && [ -n "$b" ] && [ $((b)) -gt $((a)) ]; then
		pass "$1 runs the application (tick $((a)) then $((b)))"
	else
		bad "$1 is not running the application (tick ${a:-unread} then ${b:-unread})"
	fi
done

echo "6. the boot decision:"
is j_at_jump 1 "a reset with nothing requested goes from the boot manager's entry to its jump"
is j_clock "0 0 3" "on the 48 MHz the reset left: FIRC, divided by 1 and by 1"
REST=$((($(num j_total_cycles) - $(num j_check_cycles)) / 48))
if [ "$(num j_check_cycles)" -gt 0 ] && [ "$REST" -lt 1000 ]; then
	pass "in $(($(num j_total_cycles) / 48000)) ms: $(($(num j_check_cycles) / 48000)) ms of them the check of the image's $LEN bytes, $REST us all else"
else
	bad "$(num j_total_cycles) cycles in all and $(num j_check_cycles) in the image check: $REST us beside it, want under 1000"
fi

[ "$fail" = 0 ] && echo "PASS" || echo "FAIL"
exit $fail
