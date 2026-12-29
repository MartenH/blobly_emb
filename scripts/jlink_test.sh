#!/usr/bin/env bash
# jlink_test.sh — pins what scripts/jlink.sh sends to the probe and what it refuses, with no probe:
# stand-ins for JLinkExe and JLinkGDBServerCLExe earlier on PATH record every call (its arguments
# and its command file) and print a session log, as the bench saw one (connect, exec, mem32) or as
# SEGGER documents it (LoadFile, r, w4). The stand-in keeps what LoadFile wrote, so a mem32 of flash
# reads the image back, and DEMCR, which its r arms with the reset vector catch and w4 writes. The
# images are built here from tiny sources.
#
# Needs the ARM toolchain (it builds the ELFs, and jlink.sh reads them with arm-none-eabi-readelf
# and -nm), so CI runs it in the cross job; without the toolchain it exits 2 (SKIP).
set -u
here=$(cd "$(dirname "$0")" && pwd)
for t in arm-none-eabi-gcc arm-none-eabi-readelf arm-none-eabi-nm arm-none-eabi-objcopy flock timeout; do
	command -v "$t" >/dev/null 2>&1 || { echo "jlink_test: SKIP: $t not found (the cross job runs this)"; exit 2; }
done
tmp=$(mktemp -d)
holder=
trap '[ -z "$holder" ] || kill "$holder" 2>/dev/null; rm -rf "$tmp"' EXIT
fail=0

# --- the images ---------------------------------------------------------------------------------------
# the IVT's 256 bytes as ivt.S lays them out: the marker, boot word 1, the CM7_0 vector table
cat >"$tmp/img.c" <<'EOF'
#ifndef IVT_MARKER
#define IVT_MARKER 0x5AA55AA5u
#endif
__attribute__((section(".ivt"), used)) const unsigned int ivt[64] = {IVT_MARKER, 1u, 0xFFFFFFFFu, 0x00400100u};
unsigned int g_blink;
unsigned long long g_uptime_us;
unsigned int g_canary = 0xB10B1E55u;
void entry(void) { g_blink++; g_uptime_us += g_canary; }
EOF
cat >"$tmp/blob.c" <<'EOF'
const unsigned char blob[64] = {1};
void entry(void) {}
EOF
# good: the IVT at 0x00400000, code and .data's initial values after it in block 0, .data and .bss
# run in RAM above 0x20404000; g_odd is a sizeless symbol two bytes into a word
cat >"$tmp/good.ld" <<'EOF'
ENTRY(entry)
MEMORY { FLASH (rx) : ORIGIN = 0x00400000, LENGTH = 2M
         RAM (rwx) : ORIGIN = 0x20404000, LENGTH = 64K }
SECTIONS {
  .text : { KEEP(*(.ivt)) *(.text*) *(.rodata*) } > FLASH
  .data : { *(.data*) } > RAM AT > FLASH
  .bss (NOLOAD) : { *(.bss*) *(COMMON) } > RAM
  g_odd = ADDR(.bss) + 0x22;
}
EOF
# block 0 from 0x00401000: nothing at 0x00400000 for the boot ROM to read
sed 's/ORIGIN = 0x00400000/ORIGIN = 0x00401000/' "$tmp/good.ld" >"$tmp/noivt.ld"
# a segment in UTEST, the OTP area
printf '%s\n' 'ENTRY(entry)' 'SECTIONS { .text 0x00400000 : { *(.text*) } .utest 0x1B000000 : { *(.rodata*) } }' >"$tmp/utest.ld"
# a segment that starts in block 0 and runs past its end, 0x005FFFFF
printf '%s\n' 'ENTRY(entry)' 'SECTIONS { .text 0x005FFFE0 : { *(.text*) *(.rodata*) } }' >"$tmp/past.ld"
# the other core's image: block 0's second half, no IVT
printf '%s\n' 'ENTRY(entry)' 'SECTIONS { .text 0x00480000 : { *(.text*) *(.rodata*) } }' >"$tmp/core2.ld"
# running in RAM but LOADED in UTEST, as a .data whose load address went wrong
printf '%s\n' 'ENTRY(entry)' 'SECTIONS { .text 0x00400000 : { *(.text*) } .lma 0x20404000 : AT(0x1B000000) { *(.rodata*) } }' >"$tmp/lma.ld"
# loaded in block 0 but RUNNING in UTEST: refused in case J-Link loads by run address
printf '%s\n' 'ENTRY(entry)' 'SECTIONS { .text 0x00400000 : { *(.text*) } .odd 0x1B000000 : AT(0x00401000) { *(.rodata*) } }' >"$tmp/vma.ld"
cc_arm() { # cc_arm <out.elf> <source> <linker script> [gcc options]
	arm-none-eabi-gcc -mcpu=cortex-m7 -mthumb -O1 -ffreestanding -nostdlib -nostartfiles "${@:4}" \
		-T "$tmp/$3" -o "$tmp/$1" "$tmp/$2" >>"$tmp/build.log" 2>&1 \
		|| { echo "jlink_test: could not build $1:"; cat "$tmp/build.log"; exit 1; }
}
cc_arm good.elf img.c good.ld
cc_arm noivt.elf img.c noivt.ld
cc_arm marker.elf img.c good.ld -DIVT_MARKER=0x5AA55AA4u
cc_arm utest.elf blob.c utest.ld
cc_arm past.elf blob.c past.ld
cc_arm vma.elf blob.c vma.ld
cc_arm lma.elf blob.c lma.ld
cc_arm core2.elf blob.c core2.ld
printf '%s\n' 'ENTRY(entry)' 'SECTIONS { .text 0x00420000 : { *(.text*) *(.rodata*) } }' >"$tmp/slot.ld"
cc_arm slot.elf blob.c slot.ld
arm-none-eabi-objcopy -O binary "$tmp/good.elf" "$tmp/good.bin"
cp -L /bin/sh "$tmp/notarm.elf" # an ELF, not an ARM one

# --- the stand-ins --------------------------------------------------------------------------------------
mkdir -p "$tmp/bin"
cat >"$tmp/bin/JLinkExe" <<'STUB'
#!/usr/bin/env bash
# records the call, then plays its command file. STUB_MIDR1 (the chip), STUB_LOAD
# ok|error|silent|both, STUB_CONNECT ok|fail, STUB_ATTACH 1|0 (whether ForceAttachTarget takes),
# STUB_IVT bad (flash reads back another boot word), STUB_W4 ignore (a write that does not take),
# STUB_STOP_AT <command> (end the session there, quietly), STUB_HANG, STUB_EXIT
d=$STUB_DIR
n=$(($(cat "$d/count" 2>/dev/null || echo 0) + 1))
echo "$n" >"$d/count"
printf '%s\n' "$@" >"$d/$n.args"
cf= auto=0
while [ $# -gt 0 ]; do
	case $1 in
	-CommandFile) cf=$2; shift 2 ;;
	-AutoConnect) auto=$2; shift 2 ;;
	*) shift ;;
	esac
done
cp "$cf" "$d/$n.jlink"
loads=0
[ "${STUB_HANG:-0}" = 1 ] && exec sleep 30
echo "SEGGER J-Link Commander V10.10a (stub)"
# what the real one prints for -ExitOnError 1 (bench, 2026-12-08): a line that is no failure
echo "J-Link Commander will now exit on Error"
attach=0
connect() {
	if [ "${STUB_CONNECT:-ok}" != ok ]; then
		echo "Cannot connect to target."
		exit 1
	fi
	echo "Connecting to target via SWD"
	echo "InitTarget() start"
	echo "SDA_AP detected"
	echo "InitTarget() end - Took 9.47ms"
	echo "Found SW-DP with ID 0x6BA02477"
	echo "Found Cortex-M7 r1p2, Little endian."
	echo "SetupTarget() start"
	if [ "$attach" = 1 ] && [ "${STUB_ATTACH:-1}" = 1 ]; then
		echo "-- Attach mode active. Skipping halting core & work RAM init (https://kb.segger.com/NXP_S32K3xx#ECC_RAM)."
	fi
	echo "SetupTarget() end - Took 8us"
	echo "Cortex-M7 identified."
}
# the word at an address: CPUID, MIDR1, DEMCR, what LoadFile wrote, else the address itself
word() {
	local base=$((0x00400000))
	if [ "$1" = $((0xE000ED00)) ]; then echo 411FC272
	elif [ "$1" = $((0x40290004)) ]; then echo "${STUB_MIDR1:-2D660001}"
	elif [ "$1" = $((0xE000EDFC)) ]; then cat "$d/demcr" 2>/dev/null || echo 01000000
	elif [ "$1" = $((base + 4)) ] && [ "${STUB_IVT:-}" = bad ] && [ -f "$d/flash.bin" ]; then echo 00000005
	elif [ -f "$d/flash.bin" ] && [ "$1" -ge "$base" ] && [ $(($1 - base + 4)) -le "$(stat -c %s "$d/flash.bin")" ]; then
		od -An -v -tx4 --endian=little -j $(($1 - base)) -N 4 "$d/flash.bin" | tr -d ' ' | tr a-f A-F
	else printf '%08X' "$1"; fi
}
[ "$auto" = 1 ] && connect
while IFS= read -r line; do
	read -r c a1 a2 <<<"$line"
	[ "$c" = "${STUB_STOP_AT:-}" ] && break
	echo "J-Link>$line"
	case $c in
	exec)
		[ "$a1" = ForceAttachTarget=1 ] && attach=1
		echo "OK (returned: 0)"
		;;
	connect) connect ;;
	mem32) # four words a line, the count in hex
		a=$((a1)) left=$((16#$a2))
		while [ "$left" -gt 0 ]; do
			out=$(printf '%08X =' "$a")
			for _ in 1 2 3 4; do
				[ "$left" -gt 0 ] || break
				out+=" $(word "$a")"
				a=$((a + 4)) left=$((left - 1))
			done
			echo "$out "
		done
		;;
	LoadFile) # flash as the first image's load addresses fill it, from 0x00400000
		loads=$((loads + 1))
		if [ "$loads" = 1 ]; then
			cp "$a1" "$d/$n.loaded"
			arm-none-eabi-objcopy -O binary "$a1" "$d/flash.bin"
		else
			cp "$a1" "$d/$n.loaded$loads"
		fi
		echo "Downloading file [$a1]..."
		case ${STUB_LOAD:-ok} in
		ok)
			echo "J-Link: Flash download: Bank 0 @ 0x00400000: 1 range affected (8192 bytes)"
			echo "O.K."
			;;
		error) echo "Error while programming flash: Programming failed." ;;
		both)
			echo "ERROR: Verify failed."
			echo "O.K."
			;;
		silent) echo "J-Link: Flash download: Bank 0 @ 0x00400000: 1 range affected (8192 bytes)" ;;
		esac
		;;
	r) # J-Link's reset may leave the reset vector catch armed
		echo 01000001 >"$d/demcr"
		echo "Reset delay: 0 ms"
		;;
	w4)
		echo "Writing ${a2#0x} -> ${a1#0x}"
		[ "${STUB_W4:-}" = ignore ] || [ "$a1" != 0xE000EDFC ] || printf '%08X\n' $((a2)) >"$d/demcr"
		;;
	h) echo "PC = 00480124, CycleCnt = 00000000" ;;
	g | exit) ;;
	*)
		echo "Unknown command"
		exit 1
		;;
	esac
	[ "$c" = exit ] && break
done <"$cf"
echo "Script processing completed."
exit "${STUB_EXIT:-0}"
STUB
cat >"$tmp/bin/JLinkGDBServerCLExe" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$STUB_DIR/gdb.args"
STUB
chmod +x "$tmp/bin/JLinkExe" "$tmp/bin/JLinkGDBServerCLExe"

export PATH="$tmp/bin:$PATH" STUB_DIR="$tmp/stub" BLOB_S32K358_SERIAL=123456789 \
	BLOB_JLINK_LOG_DIR="$tmp/logs" BLOB_JLINK_LOCK_DIR="$tmp/lock" BLOB_JLINK_LOCK_WAIT=5
mkdir -p "$tmp/lock"

# run <want exit> <label> <jlink.sh args...>: one call, with a fresh stub record
run() {
	local want=$1 label=$2
	shift 2
	rm -rf "$STUB_DIR"
	mkdir -p "$STUB_DIR"
	"$here/jlink.sh" "$@" >"$tmp/out" 2>"$tmp/err"
	rc=$?
	if [ "$rc" != "$want" ]; then
		echo "FAIL: $label (exit $rc, want $want)"
		sed 's/^/    /' "$tmp/err"
		fail=1
		return 1
	fi
}
ok() { # ok <label> <command...>: a check after a run
	local label=$1
	shift
	"$@" || { echo "FAIL: $label"; fail=1; }
}
# shellcheck disable=SC2317 # called through ok
not() { ! "$@"; }
calls() { cat "$STUB_DIR/count" 2>/dev/null || echo 0; }
# shellcheck disable=SC2317 # called through ok
no_probe() { [ "$(calls)" = 0 ] && [ ! -f "$STUB_DIR/gdb.args" ]; }
# shellcheck disable=SC2317 # called through ok
same() { [ "$(cat "$1")" = "$2" ]; }
args_of() { head -n -1 "$STUB_DIR/$1.args" | tr '\n' ' '; } # the arguments but the command file
attach_args='-NoGui 1 -ExitOnError 1 -If SWD -Speed 4000 -Device S32K358_M7_0 -USB 123456789 -CommandFile '
connect_args='-NoGui 1 -ExitOnError 1 -AutoConnect 1 -If SWD -Speed 4000 -Device S32K358_M7_0 -USB 123456789 -CommandFile '
start_file='r
g
w4 0xE000EDFC 0x01000000
mem32 0xE000EDFC 1
mem32 0x40290004 1
exit'
identity_file='exec SetRestartOnClose = 0
exec ForceAttachTarget=1
connect
mem32 0xE000ED00 1
mem32 0x40290004 1
exit'
sym() { arm-none-eabi-nm "$tmp/good.elf" | awk -v s="$1" '$3 == s { print "0x" $1 }'; }

# --- flash ------------------------------------------------------------------------------------------
if run 0 'a good image flashes' flash "$tmp/good.elf"; then
	ok 'flash runs three sessions: the identity, the load, the start' [ "$(calls)" = 3 ]
	ok 'the identity session attaches (no -AutoConnect)' [ "$(args_of 1)" = "$attach_args" ]
	ok 'the identity session reads CPUID and MIDR1 after the attach preamble (no restart on close, ForceAttachTarget)' same "$STUB_DIR/1.jlink" "$identity_file"
	ok 'the load session connects in full' [ "$(args_of 2)" = "$connect_args" ]
	ok 'the load session keeps the core halted at its close, then LoadFile, the IVT read back, MIDR1 again; no reset' \
		[ "$(sed 's|^LoadFile .*/image\.elf$|LoadFile IMG|' "$STUB_DIR/2.jlink")" = "$(printf 'exec SetRestartOnClose = 0\nLoadFile IMG\nmem32 0x00400000 40\nmem32 0x40290004 1\nexit')" ]
	ok 'what is loaded is the image given, byte for byte' cmp -s "$STUB_DIR/2.loaded" "$tmp/good.elf"
	ok 'the start session connects in full' [ "$(args_of 3)" = "$connect_args" ]
	ok 'the start session is r, g, DEMCR cleared and read back, MIDR1' same "$STUB_DIR/3.jlink" "$start_file"
	ok 'no command file erases' not grep -qi '^erase' "$STUB_DIR/1.jlink" "$STUB_DIR/2.jlink" "$STUB_DIR/3.jlink"
	ok 'the sessions are kept: command file and log' \
		[ "$(find "$tmp/logs" \( -name '*-flash-flash.log' -o -name '*-flash-start.log' \) | wc -l)" = 2 ]
fi
if run 0 'two images flash in one session' flash "$tmp/good.elf" "$tmp/core2.elf"; then
	ok 'two images: still three sessions' [ "$(calls)" = 3 ]
	ok 'two images: one load session, the image with the IVT first' \
		[ "$(sed 's|^LoadFile .*/image\.elf$|LoadFile IMG|; s|^LoadFile .*/image2\.elf$|LoadFile IMG2|' "$STUB_DIR/2.jlink")" = "$(printf 'exec SetRestartOnClose = 0\nLoadFile IMG\nLoadFile IMG2\nmem32 0x00400000 40\nmem32 0x40290004 1\nexit')" ]
	ok 'two images: each loaded byte for byte' cmp -s "$STUB_DIR/2.loaded" "$tmp/good.elf"
	ok 'two images: the second too' cmp -s "$STUB_DIR/2.loaded2" "$tmp/core2.elf"
fi
if run 0 'three images flash in one session' flash "$tmp/good.elf" "$tmp/core2.elf" "$tmp/slot.elf"; then
	ok 'three images: one load session, in the order given' \
		[ "$(sed -n 's|^LoadFile .*/\(image[0-9]*\)\.elf$|\1|p' "$STUB_DIR/2.jlink" | tr '\n' ' ')" = 'image image2 image3 ' ]
	ok 'three images: the third loaded byte for byte' cmp -s "$STUB_DIR/2.loaded3" "$tmp/slot.elf"
fi
run 2 'a second image over the first is refused' flash "$tmp/good.elf" "$tmp/marker.elf" \
	&& ok 'overlap: the probe is not touched' no_probe && ok 'overlap: the error says so' grep -q 'replace part of the image before it' "$tmp/err"
run 2 'a third image over the second is refused' flash "$tmp/good.elf" "$tmp/core2.elf" "$tmp/core2.elf" \
	&& ok 'third over second: the probe is not touched' no_probe
run 2 'a second image in UTEST is refused' flash "$tmp/good.elf" "$tmp/utest.elf" && ok 'second in UTEST: the probe is not touched' no_probe
run 2 'the image without the IVT first is refused' flash "$tmp/core2.elf" "$tmp/good.elf" && ok 'IVT second: the probe is not touched' no_probe
run 2 'five images are refused' flash "$tmp/good.elf" "$tmp/core2.elf" "$tmp/slot.elf" "$tmp/core2.elf" "$tmp/core2.elf"
run 2 'an image with nothing at 0x00400000 is refused' flash "$tmp/noivt.elf" \
	&& ok 'no IVT: the probe is not touched' no_probe && ok 'no IVT: the error says so' grep -q 'IVT' "$tmp/err"
run 2 'an image whose first word is not the IVT marker is refused' flash "$tmp/marker.elf" \
	&& ok 'no marker: the probe is not touched' no_probe && ok 'no marker: the error names the word' grep -q '0x5aa55aa4' "$tmp/err"
if STUB_IVT=bad run 1 'an IVT read back unlike the image is a failure' flash "$tmp/good.elf"; then
	ok 'IVT mismatch: no reset session' [ "$(calls)" = 2 ]
	ok 'IVT mismatch: the error names the word' grep -q '+0x04: image 0x00000001, chip 0x00000005' "$tmp/err"
fi
STUB_W4=ignore run 1 'a reset vector catch that stays armed after a flash is a failure' flash "$tmp/good.elf" \
	&& ok 'catch armed: the error says so' grep -q 'VC_CORERESET' "$tmp/err"
run 2 'a segment in UTEST (0x1B000000) is refused' flash "$tmp/utest.elf" && ok 'UTEST: the probe is not touched' no_probe
run 2 'a segment running past 0x005FFFFF is refused' flash "$tmp/past.elf" && ok 'past the range: the probe is not touched' no_probe
run 2 'a segment running in RAM but loaded in UTEST is refused' flash "$tmp/lma.elf" && ok 'load address: the probe is not touched' no_probe
run 2 'a segment loaded in block 0 but running in UTEST is refused' flash "$tmp/vma.elf" && ok 'run address: the probe is not touched' no_probe
run 2 'a .bin is refused' flash "$tmp/good.bin" && ok '.bin: the probe is not touched' no_probe
run 2 'an ELF that is not ARM is refused' flash "$tmp/notarm.elf" && ok 'not ARM: the probe is not touched' no_probe
run 2 'flash through S32K358_M7_2 is refused' --device S32K358_M7_2 flash "$tmp/good.elf" && ok 'M7_2: the probe is not touched' no_probe
run 2 'a --range reaching UTEST is refused' --range 0x00400000-0x1B000000 flash "$tmp/good.elf" && ok 'range: the probe is not touched' no_probe
run 2 'a --range that is not two addresses is refused' --range 0x00400000 flash "$tmp/good.elf"
run 2 'a range the image does not fit is refused' --range 0x00500000-0x005FFFFF flash "$tmp/good.elf"
if STUB_MIDR1=2D640001 run 1 'a chip that is not an S32K358 (MIDR1 part 356) is not flashed' flash "$tmp/good.elf"; then
	ok 'wrong chip: only the identity session ran' [ "$(calls)" = 1 ]
	ok 'wrong chip: the error names the part' grep -q 'part 356' "$tmp/err"
fi
STUB_LOAD=error run 1 'JLinkExe exiting 0 after a failed load is a failure' flash "$tmp/good.elf"
mkdir -p "$tmp/failure-artifacts"
TMPDIR=$tmp/failure-artifacts run 0 'a temporary path spelling a failure word is not a failure' flash "$tmp/good.elf" \
	&& ok 'failure-word path: the start session ran' [ "$(calls)" = 3 ]
STUB_LOAD=silent run 1 'a load that never says O.K. is a failure' flash "$tmp/good.elf"
STUB_LOAD=both run 1 'a failure line fails the session even with O.K. after it' flash "$tmp/good.elf"
STUB_STOP_AT=g run 1 'a session that stops before its last command is a failure' flash "$tmp/good.elf"
STUB_EXIT=1 run 1 'JLinkExe exiting 1 is a failure' flash "$tmp/good.elf"
STUB_CONNECT=fail run 1 'a connect that fails is a failure' flash "$tmp/good.elf"
BLOB_S32K358_SERIAL='' run 2 'no BLOB_S32K358_SERIAL is refused' flash "$tmp/good.elf" && ok 'no serial: the probe is not touched' no_probe
BLOB_S32K358_SERIAL=001C002C3438511035353531 run 2 'an ST-LINK serial is refused' flash "$tmp/good.elf"
BLOB_S32K358_SERIAL=000123456789 run 0 'a zero-padded serial is the probe' probe \
	&& ok 'zero-padded serial: -USB without the zeros' [ "$(args_of 1)" = "$attach_args" ]
run 2 'a missing image is refused' flash "$tmp/missing.elf"

# --- probe, read, mem -----------------------------------------------------------------------------
if run 0 'probe' probe; then
	ok 'probe prints the identity' same "$tmp/out" "$(printf 'CPUID 0x411fc272\nMIDR1 0x2d660001 part 358')"
	ok 'probe is one attach session' same "$STUB_DIR/1.jlink" "$identity_file"
fi
STUB_MIDR1=2D640001 run 0 'probe answers for another chip too' probe && ok 'probe names the part' grep -q 'part 356' "$tmp/out"
if run 0 'probe through a generic device' --probe-device Cortex-M7 probe; then
	ok 'a generic probe device sends no ForceAttachTarget' same "$STUB_DIR/1.jlink" "$(printf 'connect\nmem32 0xE000ED00 1\nmem32 0x40290004 1\nexit')"
	ok 'a generic probe device is the one named' grep -qx Cortex-M7 "$STUB_DIR/1.args"
fi
blink=$(sym g_blink)
if run 0 'read a u32' read "$tmp/good.elf" g_blink; then
	ok 'read prints the u32 (the stand-in answers each word with its address)' same "$tmp/out" "$(printf '0x%08x' "$blink")"
	ok 'read attaches' [ "$(args_of 1)" = "$attach_args" ]
	ok 'read checks MIDR1 and reads the word, in one session' \
		same "$STUB_DIR/1.jlink" "$(printf 'exec SetRestartOnClose = 0\nexec ForceAttachTarget=1\nconnect\nmem32 0x40290004 1\nmem32 0x%08X 1\nexit' "$blink")"
fi
up=$(sym g_uptime_us)
run 0 'read a u64' read "$tmp/good.elf" g_uptime_us \
	&& ok 'read prints the u64, low word first in memory' same "$tmp/out" "$(printf '0x%016x' $((((up + 4) << 32) | up)))"
odd=$(sym g_odd)
run 0 'read two bytes inside a word' read "$tmp/good.elf" g_odd 2 \
	&& ok 'read takes the bytes at their offset' same "$tmp/out" "$(printf '0x%04x' $((((odd & ~3) >> (8 * (odd & 3))) & 0xFFFF)))"
run 0 'read a zero-padded byte count' read "$tmp/good.elf" g_blink 010 \
	&& ok 'a zero-padded byte count is decimal: ten bytes' [ "$(wc -w <"$tmp/out")" = 10 ]
run 0 'read three bytes' read "$tmp/good.elf" g_blink 3 \
	&& ok 'read prints other sizes as bytes' same "$tmp/out" "$(printf '%02x %02x %02x' $((blink & 255)) $(((blink >> 8) & 255)) $(((blink >> 16) & 255)))"
run 2 'read of a symbol the image does not have is refused' read "$tmp/good.elf" g_nothing && ok 'unknown symbol: the probe is not touched' no_probe
run 2 'read of a sizeless symbol with no byte count is refused' read "$tmp/good.elf" g_odd
run 2 'a read past mem32 maximum once aligned is refused' read "$tmp/good.elf" g_odd 4194304 \
	&& ok 'over-long read: the probe is not touched' no_probe
STUB_MIDR1=2D640001 run 1 'read on another chip is a failure' read "$tmp/good.elf" g_blink
STUB_ATTACH=0 run 1 'a read whose session did not attach is a failure' read "$tmp/good.elf" g_blink
if run 0 'mem one word' mem 0x40290004; then
	ok 'mem prints address and word' same "$tmp/out" '0x40290004 0x2d660001'
fi
if run 0 'mem twenty words' mem 0x20404000 20; then
	ok 'mem asks mem32 for the count in hex' grep -qx 'mem32 0x20404000 14' "$STUB_DIR/1.jlink"
	ok 'mem prints every word' [ "$(wc -l <"$tmp/out")" = 20 ]
	ok 'mem prints the last word' grep -qx '0x2040404c 0x2040404c' "$tmp/out"
fi
run 2 'mem at an unaligned address is refused' mem 0x40290002
run 2 'mem of no words is refused' mem 0x40290004 0
run 0 'mem of a zero-padded count' mem 0x20404000 010 \
	&& ok 'a zero-padded count is decimal: ten words' grep -qx 'mem32 0x20404000 A' "$STUB_DIR/1.jlink"
run 0 'mem of 08 words' mem 0x20404000 08 && ok 'mem 08 reads eight words' [ "$(wc -l <"$tmp/out")" = 8 ]

# --- write -----------------------------------------------------------------------------------------
if run 0 'write a word of SRAM' write 0x20440a10 0x20440B24; then
	ok 'write checks the chip in a session of its own first' [ "$(calls)" = 2 ] && ok 'write: that session' same "$STUB_DIR/1.jlink" "$identity_file"
	ok 'write attaches' [ "$(args_of 2)" = "$attach_args" ]
	ok 'write halts nothing, writes the one word, and MIDR1 says the session ran to its end' \
		same "$STUB_DIR/2.jlink" "$(printf 'exec SetRestartOnClose = 0\nexec ForceAttachTarget=1\nconnect\nw4 0x20440A10 0x20440B24\nmem32 0x40290004 1\nexit')"
	ok 'write prints nothing to stdout' same "$tmp/out" ''
fi
run 0 'write to the first word of SRAM_0' write 0x20400000 0x0
run 0 'write to the last word of SRAM_2' write 0x204BFFFC 0xFFFFFFFF
for a in 0x203FFFFC 0x204C0000 0x00400000 0x1B000000 0x20000000 0x4028C008 0xE000EDFC; do
	run 2 "write outside SRAM_0..2 is refused ($a)" write "$a" 0x0 && ok "write to $a: the probe is not touched" no_probe
done
run 2 'write to an unaligned address is refused' write 0x20440A12 0x0
run 2 'write of a word that is not hex is refused' write 0x20440A10 100
run 2 'write of more than a word is refused' write 0x20440A10 0x100000000
run 2 'write of two words is refused' write 0x20440A10 0x0 0x0
STUB_MIDR1=2D640001 run 1 'no write on another chip' write 0x20440A10 0x0 && ok 'wrong chip: only the identity session ran' [ "$(calls)" = 1 ]
STUB_ATTACH=0 run 1 'a write whose session did not attach is a failure' write 0x20440A10 0x0
STUB_STOP_AT=w4 run 1 'a session that stops before the write is a failure' write 0x20440A10 0x0

# --- connect ---------------------------------------------------------------------------------------
connect2_args=${connect_args/S32K358_M7_0/S32K358_M7_2}
if run 0 'connect to CM7_2' --device S32K358_M7_2 connect; then
	ok 'connect checks the chip through the main core, then connects in full to the core named' \
		[ "$(calls)" = 2 ] && ok 'connect: the core named' [ "$(args_of 2)" = "$connect2_args" ]
	ok 'connect halts, reads CPUID, runs, and clears the reset vector catch' \
		same "$STUB_DIR/2.jlink" "$(printf 'h\nmem32 0xE000ED00 1\ng\nw4 0xE000EDFC 0x01000000\nmem32 0xE000EDFC 1\nmem32 0x40290004 1\nexit')"
	ok 'connect prints CPUID and the PC' same "$tmp/out" "$(printf 'CPUID 0x411fc272\nPC 0x00480124')"
fi
STUB_MIDR1=2D640001 run 1 'no connect on another chip' connect && ok 'wrong chip: only the identity session ran' [ "$(calls)" = 1 ]
STUB_STOP_AT=h run 1 'a connect that prints no PC is a failure' connect

# --- reset, gdbserver ---------------------------------------------------------------------------
if run 0 'reset' reset; then
	ok 'reset checks the chip, then r, g' [ "$(calls)" = 2 ]
	ok 'the reset session connects in full' [ "$(args_of 2)" = "$connect_args" ]
	ok 'the reset session is the start session' same "$STUB_DIR/2.jlink" "$start_file"
fi
STUB_W4=ignore run 1 'a reset vector catch that stays armed after a reset is a failure' reset
run 2 'reset through S32K358_M7_2 is refused' --device S32K358_M7_2 reset
gdb0='-nogui -strict -LocalhostOnly 1 -if SWD -speed 4000 -endian little -device S32K358_M7_0 -select USB=123456789 -port 2331 -swoport 2332 -telnetport 2333 -RTTTelnetPort 19021'
gdb2='-nogui -strict -LocalhostOnly 1 -if SWD -speed 4000 -endian little -device S32K358_M7_2 -select USB=123456789 -port 2341 -swoport 2342 -telnetport 2343 -RTTTelnetPort 19031'
run 0 'gdbserver' gdbserver && ok 'gdbserver: M7_0 on localhost, SWD, the probe by serial' [ "$(tr '\n' ' ' <"$STUB_DIR/gdb.args")" = "$gdb0 " ]
run 0 'gdbserver --core m7_2' gdbserver --core m7_2 \
	&& ok 'gdbserver: M7_2 on ports of its own' [ "$(tr '\n' ' ' <"$STUB_DIR/gdb.args")" = "$gdb2 " ]
STUB_MIDR1=2D640001 run 1 'no GDB server on another chip' gdbserver \
	&& ok 'wrong chip: no server started' [ ! -f "$STUB_DIR/gdb.args" ]
run 2 'gdbserver --core m7_1 is refused' gdbserver --core m7_1
run 2 '--core is for gdbserver only' --core m7_2 probe

# --- the probe, shared --------------------------------------------------------------------------
lockf=$tmp/lock/blob-jlink-123456789.lock
(
	exec 9>>"$lockf"
	flock 9
	echo '4242 flash (another session)' >"$lockf"
	exec sleep 20
) &
holder=$!
for _ in $(seq 100); do grep -q 'another session' "$lockf" 2>/dev/null && break; sleep 0.1; done
if BLOB_JLINK_LOCK_WAIT=1 run 1 'a busy probe is a failure' probe; then
	ok 'busy: the probe is not touched' no_probe
	ok 'busy: the error names who holds it' grep -q 'another session' "$tmp/err"
fi
BLOB_S32K358_SERIAL=0123456789 BLOB_JLINK_LOCK_WAIT=1 run 1 'the probe spelled with a leading zero takes the same lock' probe \
	&& ok 'zero-padded and busy: the probe is not touched' no_probe
kill "$holder" 2>/dev/null
wait "$holder" 2>/dev/null
holder=
run 0 'the probe is free again once its holder ends' probe
# a running GDB server holds the lock shared: the other core's server joins it, nothing else does
(
	exec 9>>"$lockf"
	flock -s 9
	echo '4243 gdbserver (a running server)' >"$lockf"
	exec sleep 20
) &
holder=$!
for _ in $(seq 100); do grep -q 'a running server' "$lockf" 2>/dev/null && break; sleep 0.1; done
BLOB_JLINK_LOCK_WAIT=1 run 0 'a second GDB server starts beside a running one' gdbserver --core m7_2 \
	&& ok 'beside a running server: M7_2 started' [ "$(tr '\n' ' ' <"$STUB_DIR/gdb.args")" = "$gdb2 " ]
if BLOB_JLINK_LOCK_WAIT=1 run 1 'a flash waits for a running GDB server' flash "$tmp/good.elf"; then
	ok 'a running server: the probe is not touched' no_probe
	ok 'a running server: the error names it, a second server having started since' grep -q 'a running server' "$tmp/err"
fi
kill "$holder" 2>/dev/null
wait "$holder" 2>/dev/null
holder=
t0=$SECONDS
STUB_HANG=1 BLOB_JLINK_TIMEOUT=1 run 1 'a JLinkExe that hangs is killed and is a failure' probe \
	&& ok 'the hung session is killed at its timeout, not when it ends' [ $((SECONDS - t0)) -lt 15 ]

[ $fail = 0 ] && echo "jlink_test: ok"
exit $fail
