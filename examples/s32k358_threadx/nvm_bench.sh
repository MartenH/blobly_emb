#!/bin/bash
# examples/s32k358_threadx/nvm_bench.sh — the C40 flash driver and the NvM journal on the board
# (boards/s32k358frdm/flash_c40.c, docs/nvm.md), driven through GDB: the image's own functions are
# called on the chip, so every flash operation here is one the driver made and could refuse.
# bench_test.sh is the image's own bench; this one makes the cases a running image does not reach
# by itself on a bench with no tester (a cut record, an unreadable segment, an erase).
#
# WHAT IT WRITES: data-flash sectors 9..15 (0x10012000-0x1001FFFF), which the journal does not use
# and which it leaves erased, and the journal itself (two burned slots at its frontier, then one
# turnover: the live value copied to the other half and the spent half erased). Nothing else: the
# driver refuses code flash, UTEST and data-flash sector 0, and item 1 checks that it does.
#
#   1. refusals: sector 0, code flash, UTEST, an unaligned program — each refused, no operation
#      started, every sector lock left set
#   2. a 32-byte record and a 128-byte page programmed and read back, with their times; a second
#      program of a segment refused; a segment made unreadable on purpose reads as a bus error the
#      driver absorbs (c40_rd64 = 0, zeroes from bflash_read, not blank), the image still running;
#      an 8 KB sector erased, with its time
#   3. a record cut after its first segment and an unreadable segment at the journal's frontier:
#      after a reset the journal mounts past both and restores the last whole value
#   4. a turnover: compact() and the flush choreography (clean marker, erase of the spent half);
#      after a reset the journal is clean, in the other half, the spent half blank, the value kept
#   5. read-while-write: from a running thread with interrupts on, 48 KB programmed from the image
#      in code flash and six sectors erased, CM7_0's 1 ms tick keeping time through both
#   6. left running: the next record lands at the new frontier with the next sequence number
#
# --erase-journal instead erases both halves and resets: the journal starts empty. It stops at the
# image's entry, before the journal is mounted, so it works on a journal the image cannot mount.
#
# Usage: BLOB_S32K358_SERIAL=<S/N> ./nvm_bench.sh --flash [--erase-journal]
#   --flash is required: the image is built and flashed first (both cores), so the functions GDB
#   calls are the ones in build/app.elf. Needs gdb-multiarch and scripts/jlink.sh's tools.
set -u
cd "$(dirname "$0")" || exit 1
REPO=../..
JLINK="$REPO/scripts/jlink.sh"
ELF=build/app.elf
MODE=bench
FLASH=0
for a in "$@"; do
	case $a in
	--flash) FLASH=1 ;;
	--erase-journal) MODE=erase ;;
	*) echo "usage: $0 --flash [--erase-journal]"; exit 1 ;;
	esac
done
[ "$FLASH" = 1 ] || { echo "usage: $0 --flash [--erase-journal]   (builds and flashes the image first)"; exit 1; }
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
us() { echo $(($1 / 240)); } # cycles of the 240 MHz core clock -> microseconds

echo "building + flashing s32k358_threadx and s32k358_cm7_2_app ..."
make all >"$TMP/build.log" 2>&1 || { echo "FAIL: build error:"; tail -15 "$TMP/build.log"; exit 1; }
make flash >"$TMP/flash.log" 2>&1 || { echo "FAIL: flash error:"; tail -15 "$TMP/flash.log"; exit 1; }
# LoadCmd's record as the journal writes it: its block id (the generator's) and its length, 4
ID=$(sed -n 's/.*g_nvm\.put(\([0-9]*\), &g_nvm_pack\[0\], 4).*/\1/p' gen/loom_gen.v | head -1)
[ -n "$ID" ] || { echo "FAIL: LoadCmd's journal block id not found in gen/loom_gen.v"; exit 1; }
REC0=$(printf '0x%08x' $((ID | 4 << 16)))

# every session starts the same way: no flash breakpoints and no flash download (J-Link's own
# flash loader stays out of it) and a reset. The first one holds the image in flash against the
# ELF and ends there, so nothing is called in an image that is not the one just built.
# to_call: before the first call after a reset. A function GDB calls returns to its stack, in RAM,
# where the image's memory map lets nothing execute (boards/common/mpu.h): the MPU goes off.
cat >"$TMP/head.gdb" <<'EOF'
set confirm off
set pagination off
set breakpoint auto-hw on
target remote :2331
monitor flash breakpoints = 0
monitor flash download = 0
monitor reset
maintenance flush register-cache
define to_call
  set {unsigned}0xE000ED94 = 0
end
EOF
cat "$TMP/head.gdb" - >"$TMP/check.gdb" <<'EOF'
compare-sections .text
detach
quit
EOF

if [ "$MODE" = erase ]; then
	cat "$TMP/head.gdb" - >"$TMP/run.gdb" <<'EOF'
hbreak blob_entry
continue
delete
set $primask = 1
to_call
printf "erase_a=%d\n", bflash_erase(nvm_map_a(), nvm_map_size())
printf "erase_b=%d\n", bflash_erase(nvm_map_b(), nvm_map_size())
printf "blank_a=%d\n", bflash_blank(nvm_map_a(), nvm_map_size())
printf "blank_b=%d\n", bflash_blank(nvm_map_b(), nvm_map_size())
printf "locks=0x%x\n", {unsigned}0x40268350
monitor reset
monitor go
detach
quit
EOF
else
	cat "$TMP/head.gdb" - <<'EOF' | sed "s/@REC0@/$REC0/" >"$TMP/run.gdb"
hbreak _tx_initialize_kernel_enter
continue
set $primask = 1
to_call
set {unsigned}0xE000EDFC = {unsigned}0xE000EDFC | 0x01000000
set {unsigned}0xE0001FB0 = 0xC5ACCE55
set {unsigned}0xE0001000 = {unsigned}0xE0001000 | 1
set $buf = (unsigned char *)&gen__g_app_stack
set $i = 0
while $i < 128
  set {unsigned}($buf + $i) = 0x11223344 + $i * 0x01010101
  set $i = $i + 4
end
set $S = 0x1001E000

# 1. refusals
printf "r_sector0_erase=%d\n", bflash_erase(0x10000000, 0x2000)
printf "r_sector0_prog=%d\n", bflash_program(0x10000000, $buf, 32)
printf "r_into_sector0=%d\n", bflash_erase(0x10001FF8, 0x10)
printf "r_code_prog=%d\n", bflash_program(0x00400000, $buf, 32)
printf "r_code_erase=%d\n", bflash_erase(0x00400000, 0x2000)
printf "r_utest_prog=%d\n", bflash_program(0x1B000000, $buf, 32)
printf "r_past_end=%d\n", bflash_program(0x1001FFF8, $buf, 16)
printf "r_unaligned=%d\n", bflash_program($S + 4, $buf, 8)
printf "r_half_segment=%d\n", bflash_program($S, $buf, 4)
printf "r_mcr=0x%x\n", {unsigned}0x402EC000 & 0xFFFF
printf "r_sector0_word=0x%x\n", {unsigned}0x10000000
printf "r_locks=0x%x 0x%x 0x%x 0x%x 0x%x 0x%x\n", {unsigned}0x40268340, {unsigned}0x40268344, {unsigned}0x40268348, {unsigned}0x4026834C, {unsigned}0x40268350, {unsigned}0x40268358

# 2. the driver in sector 15
printf "d_blank0=%d\n", bflash_blank($S, 0x2000)
set $c0 = {unsigned}0xE0001004
printf "d_prog32=%d\n", bflash_program($S, $buf, 32)
printf "d_prog32_cycles=%u\n", {unsigned}0xE0001004 - $c0
set $d = 0
set $i = 0
while $i < 32
  if {unsigned}($S + $i) != {unsigned}($buf + $i)
    set $d = $d + 1
  end
  set $i = $i + 4
end
printf "d_prog32_diff=%d\n", $d
printf "d_blank_record=%d\n", bflash_blank($S, 32)
printf "d_blank_next=%d\n", bflash_blank($S + 32, 32)
set $c0 = {unsigned}0xE0001004
printf "d_prog128=%d\n", bflash_program($S + 128, $buf, 128)
printf "d_prog128_cycles=%u\n", {unsigned}0xE0001004 - $c0
printf "d_prog_again=%d\n", bflash_program($S, $buf + 64, 8)
# a segment programmed with two values whose mix the ECC cannot correct
set {unsigned}($buf + 256) = 0xFFFFFFFE
set {unsigned}($buf + 260) = 0xFFFFFFFF
set {unsigned}($buf + 264) = 0xFFFFFFFD
set {unsigned}($buf + 268) = 0xFFFFFFFF
printf "d_bad_first=%d\n", bflash_program($S + 0x100, $buf + 256, 8)
printf "d_bad_second=%d\n", bflash_program($S + 0x100, $buf + 264, 8)
printf "d_bad_rd64=%d\n", c40_rd64($S + 0x100, (unsigned *)($buf + 272), (unsigned *)($buf + 276))
set {unsigned}($buf + 280) = 0xEEEEEEEE
set {unsigned}($buf + 284) = 0xEEEEEEEE
printf "d_bad_read=%d\n", bflash_read($S + 0x100, $buf + 280, 8)
printf "d_bad_bytes=0x%x 0x%x\n", {unsigned}($buf + 280), {unsigned}($buf + 284)
printf "d_bad_blank=%d\n", bflash_blank($S + 0x100, 8)
printf "d_cfsr=0x%x\n", {unsigned}0xE000ED28
printf "d_fccu=0x%x\n", {unsigned}0x40384080
printf "d_resets=0x%x 0x%x\n", {unsigned}0x4028C000, {unsigned}0x4028C008
set $c0 = {unsigned}0xE0001004
printf "d_erase=%d\n", bflash_erase($S, 0x2000)
printf "d_erase_cycles=%u\n", {unsigned}0xE0001004 - $c0
printf "d_blank1=%d\n", bflash_blank($S, 0x2000)

# 3. a cut record and an unreadable segment at the journal's frontier. The stack of the
# application thread, not yet started, is the scratch buffer.
printf "j_mounted=%d\n", g_nvm.mounted
printf "j_restored_n=%d\n", g_nvmres_load_cmd_n
printf "j_restored=%u\n", {unsigned}&g_nvmres_load_cmd
printf "j_active=%d\n", g_nvm.active
printf "j_cursor=%u\n", g_nvm.cursor
printf "j_seq=%u\n", g_nvm.max_seq
if g_nvm.cursor + 64 > nvm_map_size()
  printf "j_room=0\n"
  monitor go
  detach
  quit
end
set $F = (g_nvm.active == 0 ? nvm_map_a() : nvm_map_b()) + g_nvm.cursor
set {unsigned}($buf + 256) = @REC0@
set {unsigned}($buf + 260) = g_nvm.max_seq + 1
printf "t_cut=%d\n", bflash_program($F, $buf + 256, 8)
set {unsigned}($buf + 256) = 0xFFFFFFFE
set {unsigned}($buf + 260) = 0xFFFFFFFF
printf "t_bad_first=%d\n", bflash_program($F + 32, $buf + 256, 8)
printf "t_bad_second=%d\n", bflash_program($F + 32, $buf + 264, 8)
printf "t_bad_rd64=%d\n", c40_rd64($F + 32, (unsigned *)($buf + 272), (unsigned *)($buf + 276))
monitor reset
maintenance flush register-cache
continue
set $primask = 1
to_call
printf "m_mounted=%d\n", g_nvm.mounted
printf "m_restored_n=%d\n", g_nvmres_load_cmd_n
printf "m_restored=%u\n", {unsigned}&g_nvmres_load_cmd
printf "m_active=%d\n", g_nvm.active
printf "m_cursor=%u\n", g_nvm.cursor
printf "m_seq=%u\n", g_nvm.max_seq
printf "m_fccu=0x%x\n", {unsigned}0x40384080
printf "m_resets=0x%x 0x%x\n", {unsigned}0x4028C000, {unsigned}0x4028C008

# 4. a turnover: the live set into the other half, then the flush choreography with its erase
printf "c_compact=%d\n", nvm__Journal__compact(&g_nvm)
printf "c_pending=%d\n", g_nvm.pending_erase
set $c0 = {unsigned}0xE0001004
printf "c_flush=%u\n", gen__nvm_flush(0, 1)
printf "c_flush_cycles=%u\n", {unsigned}0xE0001004 - $c0
printf "c_pending_after=%d\n", g_nvm.pending_erase
monitor reset
maintenance flush register-cache
continue
set $primask = 1
to_call
printf "n_mounted=%d\n", g_nvm.mounted
printf "n_clean=%d\n", g_nvm.clean
printf "n_restored_n=%d\n", g_nvmres_load_cmd_n
printf "n_restored=%u\n", {unsigned}&g_nvmres_load_cmd
printf "n_active=%d\n", g_nvm.active
printf "n_cursor=%u\n", g_nvm.cursor
printf "n_seq=%u\n", g_nvm.max_seq
printf "n_pending=%d\n", g_nvm.pending_erase
printf "n_spent_blank=%d\n", bflash_blank(g_nvm.active == 0 ? nvm_map_b() : nvm_map_a(), nvm_map_size())
printf "n_fccu=0x%x\n", {unsigned}0x40384080
printf "n_frontier=0x%x\n", (g_nvm.active == 0 ? nvm_map_a() : nvm_map_b()) + g_nvm.cursor
set $primask = 0
delete

# 5. read-while-write, from the application thread two seconds into the run, stopped at the call of its next
# handler: the handler itself runs without privileges (boards/common/app_call.c), and the flash controller
# answers only an access with them
hbreak app__Governor__on_100ms
ignore 2 20
continue
delete
hbreak *app_gate
continue
delete
# the program keeps this thread from its next pass for longer than its watchdog limit, 100 ms: hold
# the count, as the driver itself does for an erase
call watch_hold(1000)
set $t0 = _tx_timer_system_clock
set $c0 = {unsigned}0xE0001004
printf "w_prog=%d\n", bflash_program(0x10012000, (unsigned char *)0x00400000, 0xC000)
printf "w_prog_ticks=%u\n", _tx_timer_system_clock - $t0
printf "w_prog_cycles=%u\n", {unsigned}0xE0001004 - $c0
set $d = 0
set $i = 0
while $i < 0x400
  if {unsigned}(0x10012000 + $i) != {unsigned}(0x00400000 + $i)
    set $d = $d + 1
  end
  set $i = $i + 4
end
printf "w_prog_diff=%d\n", $d
set $t0 = _tx_timer_system_clock
set $c0 = {unsigned}0xE0001004
printf "w_erase=%d\n", bflash_erase(0x10012000, 0xC000)
printf "w_erase_ticks=%u\n", _tx_timer_system_clock - $t0
printf "w_erase_cycles=%u\n", {unsigned}0xE0001004 - $c0
printf "w_blank=%d\n", bflash_blank(0x10012000, 0xE000)
printf "w_cfsr=0x%x\n", {unsigned}0xE000ED28
printf "w_locks=0x%x\n", {unsigned}0x40268350
printf "done=1\n"
monitor go
detach
quit
EOF
fi

# one GDB server through jlink.sh (which checks the chip's identity and holds the probe lock),
# two batch sessions against it
"$JLINK" --device S32K358_M7_0 gdbserver >"$TMP/server.log" 2>&1 &
SRV=$!
up=0
for _ in $(seq 1 100); do
	if (exec 3<>/dev/tcp/127.0.0.1/2331) 2>/dev/null; then up=1; break; fi
	kill -0 "$SRV" 2>/dev/null || break
	sleep 0.2
done
[ "$up" = 1 ] || { echo "FAIL: the GDB server did not come up:"; tail -8 "$TMP/server.log"; exit 1; }
# stop_server: the server ended, the probe free again
stop_server() {
	sleep 0.5
	kill "$SRV" 2>/dev/null
	wait "$SRV" 2>/dev/null
	SRV=
}
timeout 60 gdb-multiarch -q -batch -x "$TMP/check.gdb" "$ELF" >"$TMP/check.log" 2>&1
if ! grep -q '^Section .text, range .*: matched' "$TMP/check.log"; then
	stop_server
	"$JLINK" --device S32K358_M7_0 reset >/dev/null 2>&1
	echo "FAIL: the image in flash is not build/app.elf; nothing in it was called:"
	grep -i 'section\|warning\|error' "$TMP/check.log" | head -5
	exit 1
fi
timeout 600 gdb-multiarch -q -batch -x "$TMP/run.gdb" "$ELF" >"$TMP/gdb.log" 2>&1
gdb_rc=$?
stop_server
if [ "$gdb_rc" != 0 ]; then
	echo "FAIL: the GDB session ended with $gdb_rc:"
	tail -20 "$TMP/gdb.log"
	"$JLINK" --device S32K358_M7_0 reset >/dev/null 2>&1
	exit 1
fi

if [ "$MODE" = erase ]; then
	echo "the journal erased:"
	is erase_a 1 "half A erased"
	is erase_b 1 "half B erased"
	is blank_a 1 "half A blank"
	is blank_b 1 "half B blank"
	is locks 0xffffffff "every data-flash sector locked again"
	[ "$fail" = 0 ] && echo "PASS: the journal is empty" || echo "FAIL"
	exit $fail
fi
[ "$(val j_room)" != 0 ] || { echo "FAIL: the journal's active half has fewer than two free slots, which item 3 needs: run with --erase-journal first"; exit 1; }
[ "$(val done)" = 1 ] || { echo "FAIL: the session stopped early:"; tail -20 "$TMP/gdb.log"; exit 1; }

echo "1. refusals:"
for k in r_sector0_erase r_sector0_prog r_into_sector0 r_code_prog r_code_erase r_utest_prog r_past_end r_unaligned r_half_segment; do
	is $k 0 "${k#r_} refused"
done
is r_mcr 0x0 "no operation left open (MCR)"
is r_sector0_word 0xffffffff "data-flash sector 0 untouched"
is r_locks "0xffffffff 0xffffffff 0xffffffff 0xffffffff 0xffffffff 0x1" "every sector lock set (blocks 0..4 and UTEST)"

echo "2. the driver in sector 15:"
is d_blank0 1 "the sector blank to begin with"
is d_prog32 1 "a 32-byte record programmed in $(us "$(val d_prog32_cycles)") us"
is d_prog32_diff 0 "the record reads back"
is d_blank_record 0 "the record is not blank"
is d_blank_next 1 "the slot after it is blank"
is d_prog128 1 "a 128-byte page programmed in $(us "$(val d_prog128_cycles)") us"
is d_prog_again 0 "a second program of a segment refused by the array"
is d_bad_first 1 "the segment to spoil programmed once"
is d_bad_second 0 "its second program reported failed"
is d_bad_rd64 0 "its read ends in a bus error the driver absorbs"
is d_bad_read 1 "bflash_read goes on over it"
is d_bad_bytes "0x0 0x0" "and gives zeroes for it"
is d_bad_blank 0 "it is not blank"
is d_cfsr 0x0 "no fault status left behind"
is d_resets "0x0 0x0" "no reset recorded (DES, FES)"
echo "        FCCU NCF_S0 after the unreadable read: $(val d_fccu)"
is d_erase 1 "the sector erased in $(us "$(val d_erase_cycles)") us"
is d_blank1 1 "the sector blank again"

echo "3. a cut record and an unreadable segment at the journal's frontier:"
is j_mounted 1 "the journal mounted"
is t_cut 1 "the first segment of a record programmed at the frontier"
is t_bad_first 1 "a segment of the next slot programmed"
is t_bad_second 0 "and spoiled"
is t_bad_rd64 0 "it reads as a bus error"
is m_mounted 1 "after a reset the journal mounts"
is m_active "$(val j_active)" "in the same half"
is m_cursor $(($(val j_cursor) + 64)) "its frontier past both slots"
is m_seq "$(val j_seq)" "the newest whole record still the newest"
is m_restored_n "$(val j_restored_n)" "the value restored as before"
is m_restored "$(val j_restored)" "and the same value ($(val j_restored))"
is m_resets "0x0 0x0" "no reset recorded"
echo "        FCCU NCF_S0 after that mount: $(val m_fccu)"

echo "4. a turnover:"
is c_compact 1 "compact() moved the live set"
is c_pending "$(val j_active)" "the spent half waits for its erase"
is c_flush 0 "the flush choreography ended clean ($(us "$(val c_flush_cycles)") us, the erase of four sectors in it)"
is c_pending_after -1 "nothing waits for an erase"
is n_mounted 1 "after a reset the journal mounts"
is n_clean 1 "clean: its newest record is the marker"
is n_active $((1 - $(val j_active))) "in the other half"
is n_pending -1 "with nothing to erase"
is n_spent_blank 1 "the spent half blank"
is n_restored_n "$(val j_restored_n)" "the value restored"
is n_restored "$(val j_restored)" "the same value"
is n_fccu 0x0 "FCCU NCF_S0 clear: nothing unreadable left in the journal"

echo "5. read-while-write:"
is w_prog 1 "48 KB programmed from the image in code flash, interrupts on"
is w_prog_diff 0 "the copy matches the image"
is w_erase 1 "six sectors erased, interrupts on"
is w_blank 1 "sectors 9..15 left blank"
is w_cfsr 0x0 "no fault status"
is w_locks 0xffffffff "every data-flash sector locked again"
for op in prog erase; do
	cyc=$(val w_${op}_cycles)
	ticks=$(val w_${op}_ticks)
	ms=$((cyc / 240000))
	d=$((ticks - ms))
	if [ "${d#-}" -le 2 ]; then
		pass "the 1 ms tick kept time through the $op: $ticks ticks in $((cyc / 240)) us"
	else
		bad "the tick lost time through the $op: $ticks ticks in $((cyc / 240)) us"
	fi
done

echo "6. the image left running (waiting 50 s for its next record) ..."
sleep 50
front=$(val n_frontier)
want_seq=$(($(val n_seq) + 1))
rec=$("$JLINK" --device S32K358_M7_0 mem "$front" 8 2>/dev/null | awk '{printf "%s ", $2}')
set -- $rec
if [ "${1:-}" = "$REC0" ] && [ $((${2:-0})) = "$want_seq" ]; then
	pass "a record at $front with sequence $want_seq, value $((${3:-0}))"
else
	bad "no record with sequence $want_seq at $front (read: ${rec:-nothing})"
fi

[ "$fail" = 0 ] && echo "PASS" || echo "FAIL"
exit $fail
