#!/usr/bin/env bash
# jlink.sh — flash, read and debug the FRDM-A-S32K358 through a SEGGER J-Link (plan D7).
#
#   jlink.sh [options] probe                           the chip's identity: CPUID and SIUL2 MIDR1
#   jlink.sh [options] flash <image.elf> [<more.elf>...]   check the images and the chip; LoadFile
#                                                      each, the IVT read back, then r, g. The first
#                                                      image holds the IVT; the others (up to three:
#                                                      the other core's, an application behind a
#                                                      boot manager) do not
#   jlink.sh [options] read <image.elf> <symbol> [bytes]   a symbol out of the RUNNING image
#   jlink.sh [options] mem <addr> [words]              32-bit words out of the running target
#   jlink.sh [options] write <addr> <word>             one 32-bit word into the RUNNING target's SRAM
#   jlink.sh [options] reset                           r, g (and the reset vector catch cleared)
#   jlink.sh [options] connect                         a full connect to --device's core, as a debugger
#                                                      makes one: the core halted, its CPUID and PC
#                                                      read, then g. An image whose watchdog is on
#                                                      resets within 5 s (docs/s32k358.md)
#   jlink.sh [options] gdbserver [--core m7_0|m7_2]    a GDB server on localhost for one core
#
# Options:
#   --device <name>        the J-Link device (default S32K358_M7_0; board.mk's JLINK_DEVICE)
#   --range <lo>-<hi>      the flash range an image may load into, inclusive (default
#                          0x00400000-0x005FFFFF; board.mk's JLINK_FLASH_RANGE)
#   --probe-device <name>  the device the identity check connects as (default S32K358_M7_0)
#   --core m7_0|m7_2       gdbserver only: which core (default m7_0)
#
# Output (stdout): probe prints `CPUID 0x<word>` and `MIDR1 0x<word> part <n>` and exits 0 whatever
# the part, so a bench script can skip another board; read prints the value as one 0x number for a
# 1, 2, 4 or 8-byte read (little endian, as the core stores it), else the bytes in address order;
# mem prints `0x<addr> 0x<word>` a line; connect prints `CPUID 0x<word>` and `PC 0x<word>`.
# Everything else goes to stderr.
#
# Exit: 0 ok. 1 failure: a session failed, the chip is not an S32K358, the IVT read back after the
# load differs from the image's (the chip is then NOT reset), the reset vector catch stayed armed,
# the tooling is missing, the probe is busy. 2 refused BEFORE the probe was touched: usage,
# BLOB_S32K358_SERIAL missing, an image or a range the allow-list refuses, an image without its
# boot header, a device flash or reset does not go through.
#
# Environment:
#   BLOB_S32K358_SERIAL    the J-Link's serial number (JLinkExe prints it as S/N), required: the
#                          probe moves between boards and every call names the one it means
#   BLOB_JLINK_LOG_DIR     where every session's command file and log are kept (~/.cache/blob-jlink)
#   BLOB_JLINK_LOCK_DIR    where the per-probe lock lives (/tmp: a fixed path, since each agent
#                          session has a TMPDIR of its own and the lock must be shared)
#   BLOB_JLINK_LOCK_WAIT   seconds to wait for a busy probe before failing (30)
#   BLOB_JLINK_TIMEOUT     seconds one JLinkExe session may take before it is killed (300)
#   READELF, NM            the ELF readers (arm-none-eabi-readelf, arm-none-eabi-nm)
#
# WHY ONE SCRIPT. Two mistakes here cannot be undone. UTEST (0x1B000000) is one-time programmable,
# and J-Link has programmed it since V8.28 ([RN]: "Added programming support for OTP (UTest)
# area"), so a LoadFile of an ELF with a segment there really writes OTP. And the SBAF/HSE firmware
# reserve sits somewhere above code-flash block 0, where three NXP files disagree (plan §2.2). So
# flash takes an ELF only and loads it only if every segment lies inside --range, which defaults to
# block 0 and can never include UTEST; there is no erase command, and the script never sends a bare
# Erase, which erases all flash [JLC]. Every refusal happens before the probe is touched.
#
# WHY THE LOG IS READ. JLinkExe has returned 0 after a failed load (forum.segger.com thread 3712),
# and as late as V9.32 a command file did not always stop on a flash programming error under
# -ExitOnError ([RN] V9.32). So a session counts only if JLinkExe exits 0 AND its log holds the
# success lines below AND none of the failure words; and every session ends by reading MIDR1 again,
# whose line proves the command file ran to its end on the chip it was meant for.
#
# WHY FLASH IS TWO SESSIONS. The boot ROM (SBAF) reads the image vector table (IVT) at 0x00400000
# at every reset, and a bad one sends it into recovery (docs/s32k358.md, "Recovery mode"). So flash
# refuses an image whose first 256 bytes at 0x00400000 are not a boot header (the 0x5AA55AA5 marker,
# boards/s32k358frdm/ivt.S), and reads the IVT back after LoadFile, in the load session, comparing it
# with the image's before any reset: a command file cannot branch, so the reset (r, g) is a second
# session, run only on a match.
# LoadFile resets and halts the core before it downloads ("'loadfile': Performing implicit reset &
# halt of MCU."), and by default J-Link restarts the core when the session closes [SKB-CS]: seen on
# the bench (2026-12-08), the new image then ran from the PREVIOUS image's reset entry and took a
# HardFault at once. So the load session sets SetRestartOnClose = 0 first, and the core stays
# halted until the reset session starts it (bench: DHCSR 0x00030003, S_HALT, read by an attach
# between the two). On a mismatch it stays halted, and the next flash or reset starts it.
#
# THE RESET VECTOR CATCH. J-Link's r may arm DEMCR.VC_CORERESET to halt the core at the reset
# vector, and a catch left armed halts the image at every later reset (a watchdog, SYSRESETREQ)
# with nobody attached. Every session that resets writes DEMCR back to TRCENA alone after g, and
# reads it again: a catch that stays armed is a failure. The bench (2026-12-08) saw the w4 line as
# "Writing 01000000 -> E000EDFC", and saw more: once a session ends, DEMCR reads 0 to the running
# image, every session, an attach included. J-Link clears it on the way out, TRCENA with it, so the
# DWT stops between sessions (docs/s32k358.md, "What a connect does to the chip"); the check stays,
# since a session that ends abnormally may not.
#
# WHAT A CONNECT DOES. SEGGER's S32K3 connect fills ECC RAM with 0xDEADBEEF (ITCM0's first 32 KB
# from 0x0, DTCM0 from 0x20000010 to the end of its first 32 KB, and SRAM_0's first 16 KB from
# 0x20400000; bench, step 0) and halts the core [SKB]. So probe,
# read, mem and write ATTACH: `exec ForceAttachTarget=1` and then `connect`, with -AutoConnect off, the
# shape the bench saw print "Attach mode active. Skipping halting core & work RAM init" [SKB]; such a
# session neither halts the core nor writes its RAM, or it fails. Each also sets SetRestartOnClose
# = 0: J-Link resumes a halted core when a session closes, an attach's included (bench: a core
# halted by a session that kept it so ran again after a default attach, and stayed halted through
# two that set it; a running core ran on). flash and reset connect in full, and so does connect,
# which exists to show what a debugger's connect does to a running image: on S32K358_M7_2 it is how
# the bench learns which RAM that core's connect writes (docs/s32k358.md).
#
# WRITE is for a fault made on purpose: a word of a running image changed with neither core halted, which GDB
# cannot do here (a core halted for longer than 100 ms is one the other core's watchdog finds silent,
# docs/watchdog.md). The three SRAM blocks and nothing else: no register, no flash. The word is not read back: what it
# starts may restart the chip before a read could answer.
#
# SEVERAL IMAGES. CM7_2's image has no IVT of its own (CM7_0's boots the chip and starts it), and
# neither has an application behind a boot manager (boot/boot.mk), so each is loaded in the same
# session as the image with the IVT, after it, and held to the same range; images whose load
# ranges overlap are refused, since the later would silently replace part of the earlier.
# The identity check before flash, reset and gdbserver is itself a session with the S32K3 device
# script, which on a FOREIGN board (an STM32H7 on the same probe) still runs InitTarget's SDA-AP
# steps before MIDR1 is read: --probe-device exists so the bench can find a probe that runs no
# S32K3 script (a generic Cortex-M7, say); until it has, the check is not side-effect-free on a
# wrong board (plan corrections C#14, H#21).
#
# Never flash the bench from two sessions at once (CLAUDE.md): every call holds a per-probe lock
# (flock) for as long as it talks to the probe, and gdbserver for as long as the server runs.
# gdbserver holds it SHARED, so the two cores' servers run side by side on the one probe (seen on
# the bench: each core halted, read and resumed through its own server, the second server's
# identity check run while the first was attached), and every other call waits for both to end.
#
# LEAVING A GDB SESSION: resume the core first (`monitor go`), then `detach`. J-Link's S32K3
# connect runs a RAM-initialisation routine on the core and ends on a breakpoint of its own in the
# DTCM; a `detach` or `kill` from the halted core lets it run on from that breakpoint with debug
# off, which is a HardFault (seen on both cores; jlink.sh reset recovers). An image with its memory
# map on takes that HardFault at the connect already (docs/s32k358.md, "What a connect does").
#
# A SESSION ON S32K358_M7_2 NOW AND THEN RESETS THE CHIP as it closes, an attach included (bench:
# 9 debugger resets in 1800 such sessions, none in 1200 through S32K358_M7_0; docs/s32k358.md).
# Read CM7_2's memory through the default device: SRAM is the same address from either port.
#
# Sources: [JLC] https://kb.segger.com/J-Link_Commander, [GDBS] https://kb.segger.com/J-Link_GDB_Server,
# [SKB] https://kb.segger.com/NXP_S32K3xx, [SKB-CS] https://kb.segger.com/J-Link_Command_Strings
# (SetRestartOnClose), [RN] J-Link V10.10a ReleaseNotes.html, [ST0] the bench (the
# step-0 session of 2026-12-08, J-Link V10.10a against the factory image, as the factory program left
# it: docs/s32k358.md, "The factory state (step 0)").
set -uo pipefail

# --- The chip -------------------------------------------------------------------------------------
default_device=S32K358_M7_0
default_range=0x00400000-0x005FFFFF # code-flash block 0, below every candidate SBAF/HSE reserve (plan D3)
cpuid_addr=0xE000ED00               # SCB CPUID (ARMv7-M ARM B3.2.3); 0x411FC272 on the bench
midr1_addr=0x40290004               # SIUL2 0x40290000 + MIDR1 0x4 (hal_nxp S32K358_SIUL2.h:630, :80)
expect_part=358                     # MIDR1 PART_NO, bits 25:16 (S32K358_SIUL2.h:660-662): 0x166; bench 0x2D660001
utest_lo=0x1B000000                 # UTEST, OTP, up to 8 KB [SKB]; J-Link V10.10a's flash map for
utest_hi=0x1B001FFF                 # S32K358_M7_0 programs 0x1B000000+0x380 and 0x1B000700+0x1900
ivt_addr=0x00400000                 # where SBAF reads the IVT: boards/s32k358frdm/bare.ld, ivt.S ([ST0]: the factory IVT there)
ivt_words=64                        # the IVT's 256 bytes (bare.ld asserts the size)
ivt_marker=0x5aa55aa5               # its first word ([ST0]; RTD 3.0.0 startup_cm7.s:72 SBAF_BOOT_MARKER)
demcr_addr=0xE000EDFC               # DEMCR: VC_CORERESET bit 0, TRCENA bit 24 (ARMv7-M ARM C1.6.5)
demcr_run=0x01000000                # TRCENA alone, no vector catch: what step 0 read ([ST0])
sram_lo=0x20000000                  # the ARMv7-M SRAM region (ARMv7-M ARM B3.1): no flash, no OTP,
sram_hi=0x3FFFFFFF                  # where an image's .data has its run address
ram_lo=0x20400000                   # SRAM_0..2, 3 x 256 KB (boards/s32k358frdm/bare.ld): the only addresses
ram_hi=0x204BFFFF                   # `write` takes
speed_khz=4000                      # what the bench connected at

# --- What a session must print to count as a success: the ONE place these live ---------------------
# Seen on the bench (step 0): log_connected, log_attached, the mem32 line shape (`<ADDR> = <W> <W>
# <W> <W>`, four words a line, the count given in hex [JLC]) and that JLinkExe echoes each command
# as `J-Link><the line>`; a failed read printed "Could not read memory.".
# Seen at the first flash (2026-12-08): LoadFile prints "Downloading file [<path>]...", its
# "Comparing/Erasing/Programming flash" and "J-Link: Flash download:" lines, then "O.K." on a line
# of its own; a full connect (flash, reset) prints log_connected too; and the one line of a good
# session that matched log_failed was the -ExitOnError banner, now in log_benign.
log_connected='Cortex-M7 identified.'
log_attached='Attach mode active. Skipping halting core & work RAM init'
log_load_start='Downloading file ['
log_loaded='O.K.' # a line of its own after the download (or ending it, "...O.K.")
log_halted='PC = '  # h prints the registers, the PC first: "PC = 004014F6, CycleCnt = ..."
log_failed='error|fail|could not|cannot|not all bytes|timed? ?out'
# Whole lines of a good session that match log_failed all the same, left out before it is applied
# (one a line, compared whole). Seen on the bench (2026-12-08): JLinkExe's banner for -ExitOnError 1.
log_benign='J-Link Commander will now exit on Error'
# log_failed is matched against what JLinkExe SAYS: not the echo of a command (a line starting
# J-Link>), and not the image's temporary path, which a "Downloading file [...]" line repeats and a
# TMPDIR may spell with any of those words
log_tag='## jlink.sh' # this script's own lines in a session log, never matched against the above

me=jlink.sh
refuse() { echo "$me: $*" >&2; exit 2; }
fail() { echo "$me: $*" >&2; exit 1; }
usage() {
	sed -n '2,/^# Output/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2
	exit "${1:-2}"
}

# --- Arguments --------------------------------------------------------------------------------------
device=$default_device
range=$default_range
probe_device=$default_device
core=
pos=()
while [ $# -gt 0 ]; do
	case $1 in
	--device | --range | --probe-device | --core)
		[ $# -ge 2 ] || refuse "$1 needs a value"
		case $1 in
		--device) device=$2 ;;
		--range) range=$2 ;;
		--probe-device) probe_device=$2 ;;
		--core) core=$2 ;;
		esac
		shift 2
		;;
	-h | --help) usage 0 ;;
	-*) refuse "unknown option $1 (--help lists them)" ;;
	*)
		pos+=("$1")
		shift
		;;
	esac
done
[ ${#pos[@]} -ge 1 ] || usage
cmd=${pos[0]}
args=("${pos[@]:1}")
name_ok='^[A-Za-z0-9_.-]+$'
[[ $device =~ $name_ok ]] || refuse "--device '$device' is not a J-Link device name"
[[ $probe_device =~ $name_ok ]] || refuse "--probe-device '$probe_device' is not a J-Link device name"
[ -z "$core" ] || [ "$cmd" = gdbserver ] || refuse "--core is for gdbserver"

# --range: two hex addresses, inclusive, never reaching UTEST whatever the board.mk says
[[ $range =~ ^(0x[0-9a-fA-F]{1,8})-(0x[0-9a-fA-F]{1,8})$ ]] || refuse "--range '$range' is not <0xlo>-<0xhi>"
range_lo=$((BASH_REMATCH[1]))
range_hi=$((BASH_REMATCH[2]))
[ "$range_lo" -le "$range_hi" ] || refuse "--range '$range' ends before it starts"
if [ "$range_lo" -le $((utest_hi)) ] && [ "$range_hi" -ge $((utest_lo)) ]; then
	refuse "--range '$range' reaches UTEST ($utest_lo-$utest_hi), which is one-time programmable: no image is ever loaded there"
fi

is_s32k3() { [[ $1 == S32K3* ]]; }
is_main_core() { [[ $1 == *_M7_0 ]]; }

# inside <lo> <len> <range lo> <range hi>: [lo, lo+len) lies inside [range lo, range hi]
inside() { [ "$2" -gt 0 ] && [ "$1" -ge "$3" ] && [ $(($1 + $2 - 1)) -le "$4" ]; }

need() {
	local t
	for t in "$@"; do
		command -v "$t" >/dev/null 2>&1 || fail "$t not found (bench tooling missing)"
	done
}
readelf=${READELF:-arm-none-eabi-readelf}
nm=${NM:-arm-none-eabi-nm}

tmp=$(mktemp -d) || fail "mktemp failed"
trap 'rm -rf "$tmp"' EXIT

# check_image <elf>: refuses (exit 2) unless it is an ARM ELF32 executable whose every loaded
# segment lies inside --range. J-Link loads a segment at its physical address (LMA), as GDB's load
# does, which is what puts .data's initial values in flash; that it never uses the virtual address
# is not yet seen on the bench, so a segment whose run address differs must have it in the ARMv7-M
# SRAM region, where a load by run address could only write RAM.
check_image() {
	local elf=$1 hdr segs vaddr paddr fsz loaded=0
	[ "$(head -c 4 "$elf" | od -An -tx1 | tr -d ' \n')" = 7f454c46 ] \
		|| refuse "$2 is not an ELF file: flash takes an ELF only (a .bin carries no addresses to check)"
	hdr=$("$readelf" -hW "$elf" 2>/dev/null) || refuse "$readelf cannot read $2"
	{ grep -qE '^ *Class: +ELF32$' <<<"$hdr" && grep -qE '^ *Machine: +ARM$' <<<"$hdr" \
		&& grep -qE '^ *Type: +EXEC ' <<<"$hdr"; } \
		|| refuse "$2 is not an ARM ELF32 executable ($(grep -E '^ *(Class|Machine|Type):' <<<"$hdr" | tr -s ' ' | tr '\n' ';'))"
	segs=$("$readelf" -lW "$elf" 2>/dev/null) || refuse "$readelf cannot read the program headers of $2"
	while read -r vaddr paddr fsz; do
		fsz=$((fsz))
		[ "$fsz" -gt 0 ] || continue # nothing loaded (.bss)
		loaded=$((loaded + 1))
		inside $((paddr)) "$fsz" "$range_lo" "$range_hi" \
			|| refuse "$2: a segment loads $fsz bytes at $paddr, outside $range (UTEST and the SBAF/HSE reserve are never written)"
		if ! inside $((vaddr)) "$fsz" "$range_lo" "$range_hi"; then
			{ [ $((vaddr)) != $((paddr)) ] && inside $((vaddr)) "$fsz" $((sram_lo)) $((sram_hi)); } \
				|| refuse "$2: a segment runs at $vaddr, outside $range and outside RAM; refused in case J-Link loads by run address"
		fi
	done < <(awk '$1 == "LOAD" { print $3, $4, $5 }' <<<"$segs")
	[ "$loaded" -gt 0 ] || refuse "$2 has no segment to load"
}

# load_ranges <elf>: its loaded segments, `<load address> <bytes>` a line
load_ranges() {
	local p f
	while read -r p f; do
		[ $((f)) -gt 0 ] && echo "$((p)) $((f))"
	done < <("$readelf" -lW "$1" 2>/dev/null | awk '$1 == "LOAD" { print $4, $5 }')
}

# image_ivt <elf> <name>: sets img_ivt to the image's IVT, the 64 words it loads at ivt_addr, one
# 0x-word a line; refuses (exit 2) unless one segment loads all 256 bytes and the first is the
# marker. Read from the file by the segment's offset, as LoadFile writes it.
image_ivt() {
	local elf=$1 o p f off='' paddr=0
	while read -r o p f; do
		if [ $((p)) -le $((ivt_addr)) ] && [ $((ivt_addr + ivt_words * 4)) -le $((p + f)) ]; then
			off=$((o)) paddr=$((p))
			break
		fi
	done < <("$readelf" -lW "$elf" 2>/dev/null | awk '$1 == "LOAD" { print $2, $4, $5 }')
	[ -n "$off" ] || refuse "$2 does not load the 256-byte IVT at $(printf '0x%08X' $((ivt_addr))) (boards/s32k358frdm/ivt.S): SBAF would boot nothing"
	img_ivt=$(od -An -v -tx4 --endian=little -j $((off + ivt_addr - paddr)) -N $((ivt_words * 4)) "$elf" \
		| tr -s ' ' '\n' | awk 'NF { print "0x" $1 }')
	[ "$(wc -l <<<"$img_ivt")" = "$ivt_words" ] || refuse "$2: the IVT could not be read from the file"
	[ "$(head -1 <<<"$img_ivt")" = "$ivt_marker" ] \
		|| refuse "$2 has $(head -1 <<<"$img_ivt") at $(printf '0x%08X' $((ivt_addr))), not the IVT marker $ivt_marker: SBAF would boot nothing"
}

# resolve <elf> <symbol>: sets sym_addr and sym_size (empty when nm gives none)
resolve() {
	local syms hits
	syms=$("$nm" -S "$1" 2>/dev/null) || refuse "$nm cannot read the symbols of $1"
	hits=$(awk -v s="$2" 'NF >= 3 && $NF == s { print $1, (NF >= 4 ? $2 : "") }' <<<"$syms" | sort -u)
	[ -n "$hits" ] || refuse "$1 has no symbol $2"
	[ "$(wc -l <<<"$hits")" = 1 ] || refuse "$1 has several symbols called $2: $(tr '\n' ';' <<<"$hits")"
	read -r sym_addr sym_size <<<"$hits"
	sym_addr=$((16#$sym_addr))
	[ -z "$sym_size" ] || sym_size=$((16#$sym_size))
}

# --- Validate the command before anything talks to the probe -----------------------------------------
case $cmd in
probe)
	[ ${#args[@]} = 0 ] || usage
	;;
flash)
	{ [ ${#args[@]} -ge 1 ] && [ ${#args[@]} -le 4 ]; } || usage
	is_main_core "$device" || refuse "flash goes through the main core (S32K358_M7_0), not $device: a session on a secondary core enables it and releases it from reset [SKB]"
	src=${args[0]}
	[ -f "$src" ] || refuse "$src: no such file"
	need "$readelf" sha256sum
	# what is checked is what is loaded: a copy, named .elf since LoadFile picks the format by the
	# file's extension [JLC]
	img=$tmp/image.elf
	[[ $img =~ ^[A-Za-z0-9_./-]+$ ]] || fail "temporary path $img cannot go into a command file"
	cp "$src" "$img" || fail "cannot copy $src"
	check_image "$img" "$src"
	image_ivt "$img" "$src"
	sha=$(sha256sum "$img" | cut -d' ' -f1)
	imgs=("$img")
	srcs=("$src")
	flashed="$src (sha256 $sha)"
	# each further image: checked as the first is, and loading over none before it
	for ((k = 1; k < ${#args[@]}; k++)); do
		srck=${args[k]}
		[ -f "$srck" ] || refuse "$srck: no such file"
		imgk=$tmp/image$((k + 1)).elf
		cp "$srck" "$imgk" || fail "cannot copy $srck"
		check_image "$imgk" "$srck"
		for ((j = 0; j < k; j++)); do
			while read -r lo2 len2; do
				while read -r lo1 len1; do
					{ [ $((lo2 + len2)) -le "$lo1" ] || [ $((lo1 + len1)) -le "$lo2" ]; } \
						|| refuse "$srck loads $len2 bytes at $(printf '0x%08X' "$lo2"), over what ${srcs[j]} loads at $(printf '0x%08X' "$lo1"): it would replace part of the image before it"
				done < <(load_ranges "${imgs[j]}")
			done < <(load_ranges "$imgk")
		done
		imgs+=("$imgk")
		srcs+=("$srck")
		flashed+=" and $srck (sha256 $(sha256sum "$imgk" | cut -d' ' -f1))"
	done
	;;
read)
	{ [ ${#args[@]} -ge 2 ] && [ ${#args[@]} -le 3 ]; } || usage
	[ -f "${args[0]}" ] || refuse "${args[0]}: no such file"
	need "$nm"
	resolve "${args[0]}" "${args[1]}"
	size=${args[2]:-$sym_size}
	[ -n "$size" ] || refuse "${args[1]} has no size in ${args[0]}: give the byte count"
	# decimal, leading zeros and all: bash arithmetic would read 010 as octal
	{ [[ $size =~ ^[0-9]{1,8}$ ]] && size=$((10#$size)) && [ "$size" -ge 1 ] && [ "$size" -le $((0x400000)) ]; } \
		|| refuse "byte count '$size' is not 1..4194304"
	[ $((sym_addr + size - 1)) -le $((0xFFFFFFFF)) ] || refuse "${args[1]} + $size bytes runs past 4 GB"
	# read as words from the aligned start: an unaligned symbol takes one word more
	[ $(((sym_addr % 4 + size + 3) / 4)) -le $((0x100000)) ] \
		|| refuse "${args[1]} + $size bytes spans more than 1048576 words, mem32's maximum"
	;;
mem)
	{ [ ${#args[@]} -ge 1 ] && [ ${#args[@]} -le 2 ]; } || usage
	[[ ${args[0]} =~ ^0x[0-9a-fA-F]{1,8}$ ]] || refuse "address '${args[0]}' is not 0x<hex>"
	maddr=$((args[0]))
	[ $((maddr % 4)) = 0 ] || refuse "address ${args[0]} is not word-aligned (mem reads 32-bit words)"
	nwords=${args[1]:-1}
	# 0x100000 items is mem32's maximum [JLC]
	{ [[ $nwords =~ ^[0-9]{1,8}$ ]] && nwords=$((10#$nwords)) && [ "$nwords" -ge 1 ] && [ "$nwords" -le $((0x100000)) ]; } \
		|| refuse "word count '$nwords' is not 1..1048576"
	[ $((maddr + 4 * nwords - 1)) -le $((0xFFFFFFFF)) ] || refuse "the read runs past 4 GB"
	;;
write)
	[ ${#args[@]} = 2 ] || usage
	[[ ${args[0]} =~ ^0x[0-9a-fA-F]{1,8}$ ]] || refuse "address '${args[0]}' is not 0x<hex>"
	waddr=$((args[0]))
	[ $((waddr % 4)) = 0 ] || refuse "address ${args[0]} is not word-aligned (write takes a 32-bit word)"
	inside "$waddr" 4 $((ram_lo)) $((ram_hi)) || refuse "address ${args[0]} is outside $ram_lo-$ram_hi: write changes the chip's SRAM and nothing else"
	[[ ${args[1]} =~ ^0x[0-9a-fA-F]{1,8}$ ]] || refuse "word '${args[1]}' is not 0x<hex>"
	wword=$((args[1]))
	;;
reset)
	[ ${#args[@]} = 0 ] || usage
	# "The reset is executed for the main core, only" [SKB]: on another core r does nothing
	is_main_core "$device" || refuse "reset goes through the main core (S32K358_M7_0), not $device"
	;;
connect)
	[ ${#args[@]} = 0 ] || usage
	;;
gdbserver)
	[ ${#args[@]} = 0 ] || usage
	core=${core:-m7_0}
	# one server per core, each on ports of its own: m7_0 has SEGGER's defaults [GDBS]
	case $core in
	m7_0) gdb_port=2331 rtt_port=19021 ;;
	m7_2) gdb_port=2341 rtt_port=19031 ;;
	*) refuse "--core '$core' is not m7_0 or m7_2" ;;
	esac
	gdb_device=${device%_M7_*}_${core^^}
	;;
*) usage ;;
esac

serial=${BLOB_S32K358_SERIAL:-}
[ -n "$serial" ] || refuse "BLOB_S32K358_SERIAL is not set: the J-Link's serial number (JLinkExe prints it as S/N)"
# a J-Link serial is a decimal number of at most 12 digits (its USB serial string is the S/N
# zero-padded to 12), which an ST-LINK serial (24 hex digits) is not. Leading zeros are dropped, so
# one probe is one lock and one -USB argument however it is spelled.
[[ $serial =~ ^[0-9]{1,12}$ ]] || refuse "BLOB_S32K358_SERIAL '$serial' is not a J-Link serial number (decimal digits, at most 12)"
serial=$((10#$serial))

# --- The probe ------------------------------------------------------------------------------------------
need JLinkExe flock timeout
[ "$cmd" != gdbserver ] || need JLinkGDBServerCLExe
log_dir=${BLOB_JLINK_LOG_DIR:-$HOME/.cache/blob-jlink}
mkdir -p "$log_dir" || fail "cannot create $log_dir"
# keep the newest 400 files (200 sessions)
find "$log_dir" -maxdepth 1 -type f \( -name '*.log' -o -name '*.jlink' \) -printf '%T@ %p\n' \
	| sort -rn | tail -n +401 | cut -d' ' -f2- | xargs -r -d '\n' rm -f --
lock_dir=${BLOB_JLINK_LOCK_DIR:-/tmp}
lock=$lock_dir/blob-jlink-$serial.lock
mkdir -p "$lock_dir" || fail "cannot create $lock_dir"
exec 9>>"$lock" || fail "cannot open the probe lock $lock"
# two GDB servers, one per core, hold it together (shared); everything else holds it alone
lock_mode=-x
[ "$cmd" != gdbserver ] || lock_mode=-s
if ! flock $lock_mode -w "${BLOB_JLINK_LOCK_WAIT:-30}" 9; then
	fail "J-Link $serial is busy (held by: $(paste -sd';' "$lock" 2>/dev/null)); waited ${BLOB_JLINK_LOCK_WAIT:-30} s"
fi
# who holds it: a holder alone writes the file, a GDB server adds its line to the servers' already
# there, so a server that has ended stays listed until the probe is next held alone
if [ "$lock_mode" = -s ]; then
	printf '%s %s %s\n' "$$" "$cmd" "$(date -u +%FT%TZ)" >>"$lock"
else
	printf '%s %s %s\n' "$$" "$cmd" "$(date -u +%FT%TZ)" >"$lock"
fi

stamp=$(date -u +%Y%m%dT%H%M%SZ)
nsess=0
session_s=${BLOB_JLINK_TIMEOUT:-300}
# session <attach|connect> <device> <label> <command file text>: runs one JLinkExe session, keeps
# its command file and log, and returns 1 (saying why) unless it counts as a success
session() {
	local kind=$1 dev=$2 label=$3 rc why='' body bad
	nsess=$((nsess + 1))
	sess=$log_dir/$stamp-$$-$nsess-$cmd-$label
	printf '%s' "$4" >"$sess.jlink" || fail "cannot write $sess.jlink"
	local run=(JLinkExe -NoGui 1 -ExitOnError 1)
	# an attach session leaves -AutoConnect off and connects after attach_lines' exec lines
	[ "$kind" = connect ] && run+=(-AutoConnect 1)
	run+=(-If SWD -Speed "$speed_khz" -Device "$dev" -USB "$serial" -CommandFile "$sess.jlink")
	printf '%s %s\n' "$log_tag" "$(date -u +%FT%TZ) ${run[*]}" >"$sess.log"
	timeout -k 5 "$session_s" "${run[@]}" </dev/null >>"$sess.log" 2>&1
	rc=$?
	body=$(grep -v "^$log_tag" "$sess.log")
	bad=$(grep -v '^J-Link>' <<<"${body//"$tmp"/<tmp>}" | grep -vxF "$log_benign" | grep -iE "$log_failed" \
		| head -3 | tr '\n' ' ')
	if [ "$rc" = 124 ] || [ "$rc" = 137 ]; then
		why="JLinkExe did not finish in $session_s s and was killed"
	elif [ "$rc" != 0 ]; then
		why="JLinkExe exited $rc"
	elif ! grep -qxF "$log_connected" <<<"$body"; then
		why="no '$log_connected' line: the connection to the target did not complete"
	elif [ "$kind" = attach ] && is_s32k3 "$dev" && ! grep -qF "$log_attached" <<<"$body"; then
		why="no '$log_attached' line: the session may have halted the core and written its RAM"
	elif [ -n "$bad" ]; then
		why="the log reports a failure: $bad"
	fi
	[ -z "$why" ] && return 0
	echo "$me: the $label session failed: $why (log: $sess.log)" >&2
	tail -n 15 <<<"$body" | sed 's/^/    /' >&2
	return 1
}

# mem_words <addr> <words>: the words `mem32 <addr> <words>` printed in the last session's log (its
# last such command, should two be alike), one 0x-word a line, in address order; returns 1 unless
# every word asked for is there
mem_words() {
	local addr=$1 nw=$2 want line w hex got=0 next=$1 out=''
	want=$(printf 'mem32 0x%08X %X' "$addr" "$nw")
	while IFS= read -r line; do
		line=${line%$'\r'}
		[[ $line =~ ^([0-9A-Fa-f]{8})\ =((\ [0-9A-Fa-f]{8})+)\ *$ ]] || return 1
		[ $((16#${BASH_REMATCH[1]})) = "$next" ] || return 1
		for w in ${BASH_REMATCH[2]}; do
			[ "$got" -lt "$nw" ] || return 1
			printf -v hex '0x%08x' $((16#$w))
			out+=$hex$'\n'
			got=$((got + 1))
			next=$((next + 4))
		done
	done < <(awk -v want="J-Link>$want" '
		/^J-Link>/ { inb = ($0 == want); if (inb) got = ""; next }
		inb && / = / { got = got $0 "\n" }
		END { printf "%s", got }' "$sess.log")
	[ "$got" = "$nw" ] || return 1
	printf '%s' "$out"
}

# attach_lines <device>: the attach preamble on an S32K3: no halt and no RAM init [SKB], and no
# restart when the session closes [SKB-CS], so the core is left as found, running, or halted where
# flash's load session left it; another device connects as it is
attach_lines() {
	if is_s32k3 "$1"; then printf 'exec SetRestartOnClose = 0\nexec ForceAttachTarget=1\n'; fi
	echo connect
}

# part_of <midr1>: SIUL2 MIDR1.PART_NO
part_of() { echo $((($1 >> 16) & 0x3FF)); }

# midr1_in_log: the MIDR1 read of the last session, checked to be an S32K358's; exits 1 otherwise
midr1_in_log() {
	midr1=$(mem_words $((midr1_addr)) 1) || fail "the $1 session did not read MIDR1 (log: $sess.log)"
	part=$(part_of "$midr1")
	[ "$part" = "$expect_part" ] \
		|| fail "the chip on J-Link $serial is part $part (MIDR1 $midr1), not an S32K$expect_part"
}

# identity <device>: one attach session reading CPUID and MIDR1; sets cpuid, midr1, part
identity() {
	session attach "$1" identity "$(attach_lines "$1")
$(printf 'mem32 0x%08X 1\nmem32 0x%08X 1\nexit' $((cpuid_addr)) $((midr1_addr)))
" || exit 1
	cpuid=$(mem_words $((cpuid_addr)) 1) || fail "the identity session did not read CPUID (log: $sess.log)"
	midr1=$(mem_words $((midr1_addr)) 1) || fail "the identity session did not read MIDR1 (log: $sess.log)"
	part=$(part_of "$midr1")
}

# require_s32k358: the identity check that runs before a session that changes the target
require_s32k358() {
	identity "$probe_device"
	[ "$part" = "$expect_part" ] \
		|| fail "the chip on J-Link $serial is part $part (MIDR1 $midr1), not an S32K$expect_part: nothing done"
	echo "$me: S32K$expect_part on J-Link $serial (MIDR1 $midr1)" >&2
}

secondary_note() {
	is_main_core "$1" || echo "$me: note: a session on $1 enables that core and releases it from reset if it is not running [SKB]" >&2
}

# reset_run <label>: one full session that resets the chip and lets it run, then clears the reset
# vector catch and reads DEMCR back; exits 1 unless the catch is clear
reset_run() {
	session connect "$device" "$1" "$(printf 'r\ng\nw4 0x%08X 0x%08X\nmem32 0x%08X 1\nmem32 0x%08X 1\nexit' \
		$((demcr_addr)) $((demcr_run)) $((demcr_addr)) $((midr1_addr)))
" || exit 1
	midr1_in_log "$1"
	demcr=$(mem_words $((demcr_addr)) 1) || fail "the $1 session did not read DEMCR back (log: $sess.log)"
	[ $((demcr & 1)) = 0 ] \
		|| fail "the chip runs, but DEMCR reads $demcr after the write: VC_CORERESET is still armed, so the next reset halts the core at its reset vector (log: $sess.log)"
}

case $cmd in
probe)
	identity "$probe_device"
	printf 'CPUID %s\nMIDR1 %s part %d\n' "$cpuid" "$midr1" "$part"
	;;
flash)
	require_s32k358
	session connect "$device" flash "$(printf 'exec SetRestartOnClose = 0\n'
		printf 'LoadFile %s\n' "${imgs[@]}"
		printf 'mem32 0x%08X %X\nmem32 0x%08X 1\nexit' $((ivt_addr)) "$ivt_words" $((midr1_addr)))
" || exit 1
	for one in "${imgs[@]}"; do
		awk -v want="J-Link>LoadFile $one" -v start="$log_load_start" -v ok="$log_loaded" '
			/^J-Link>/ { if (inb) exit; inb = ($0 == want); next }
			inb && index($0, start) == 1 { begun = 1 }
			inb && begun && ($0 == ok || substr($0, length($0) - length(ok) - 2) == "..." ok) { done = 1 }
			END { exit !done }' "$sess.log" \
			|| fail "LoadFile ${one##*/} did not report '$log_loaded' after '$log_load_start' (log: $sess.log)"
	done
	midr1_in_log flash
	chip_ivt=$(mem_words $((ivt_addr)) "$ivt_words") || fail "the flash session did not read the IVT back (log: $sess.log)"
	if [ "$chip_ivt" != "$img_ivt" ]; then
		echo "$me: the IVT read back after LoadFile differs from $src's; the core is left halted and NOT reset (SBAF would read it at the next reset). Flash again. (log: $sess.log)" >&2
		paste -d' ' <(cat <<<"$img_ivt") <(cat <<<"$chip_ivt") \
			| awk '$1 != $2 { printf "    +0x%02X: image %s, chip %s\n", (NR - 1) * 4, $1, $2 }' | head -8 >&2
		exit 1
	fi
	reset_run start
	echo "$me: flashed $flashed through $device; IVT read back; reset and running" >&2
	;;
read)
	start=$((sym_addr & ~3))
	nw=$(((sym_addr + size - start + 3) / 4))
	secondary_note "$device"
	session attach "$device" read "$(attach_lines "$device")
$(printf 'mem32 0x%08X 1\nmem32 0x%08X %X\nexit' $((midr1_addr)) "$start" "$nw")
" || exit 1
	midr1_in_log read
	words=$(mem_words "$start" "$nw") || fail "the read of ${args[1]} came back incomplete (log: $sess.log)"
	bytes=()
	for w in $words; do
		for k in 0 1 2 3; do bytes+=($(((w >> (8 * k)) & 0xFF))); done
	done
	sel=("${bytes[@]:$((sym_addr - start)):$size}")
	case $size in
	1 | 2 | 4 | 8)
		v=0
		for ((k = size - 1; k >= 0; k--)); do v=$(((v << 8) | sel[k])); done
		printf '0x%0*x\n' $((size * 2)) "$v"
		;;
	*) printf '%02x ' "${sel[@]}" | sed 's/ $/\n/' ;;
	esac
	;;
mem)
	secondary_note "$device"
	session attach "$device" mem "$(attach_lines "$device")
$(printf 'mem32 0x%08X 1\nmem32 0x%08X %X\nexit' $((midr1_addr)) "$maddr" "$nwords")
" || exit 1
	midr1_in_log mem
	words=$(mem_words "$maddr" "$nwords") || fail "the read at ${args[0]} came back incomplete (log: $sess.log)"
	a=$maddr
	for w in $words; do
		printf '0x%08x %s\n' "$a" "$w"
		a=$((a + 4))
	done
	;;
write)
	require_s32k358
	secondary_note "$device"
	session attach "$device" write "$(attach_lines "$device")
$(printf 'w4 0x%08X 0x%08X\nmem32 0x%08X 1\nexit' "$waddr" "$wword" $((midr1_addr)))
" || exit 1
	midr1_in_log write
	echo "$me: $(printf '0x%08X written at 0x%08X' "$wword" "$waddr") through $device" >&2
	;;
reset)
	require_s32k358
	reset_run reset
	echo "$me: reset through $device, running" >&2
	;;
connect)
	require_s32k358
	secondary_note "$device"
	session connect "$device" connect "$(printf 'h\nmem32 0x%08X 1\ng\nw4 0x%08X 0x%08X\nmem32 0x%08X 1\nmem32 0x%08X 1\nexit' \
		$((cpuid_addr)) $((demcr_addr)) $((demcr_run)) $((demcr_addr)) $((midr1_addr)))
" || exit 1
	midr1_in_log connect
	cpuid=$(mem_words $((cpuid_addr)) 1) || fail "the connect session did not read CPUID (log: $sess.log)"
	pc=$(awk -v tag="$log_halted" '
		/^J-Link>/ { inb = ($0 == "J-Link>h"); next }
		inb && index($0, tag) == 1 { print tolower(substr($0, length(tag) + 1, 8)); exit }' "$sess.log")
	[[ $pc =~ ^[0-9a-f]{8}$ ]] || fail "the connect session did not print the halted core's PC (log: $sess.log)"
	demcr=$(mem_words $((demcr_addr)) 1) || fail "the connect session did not read DEMCR back (log: $sess.log)"
	[ $((demcr & 1)) = 0 ] \
		|| fail "the core runs, but DEMCR reads $demcr after the write: VC_CORERESET is still armed (log: $sess.log)"
	printf 'CPUID %s\nPC 0x%s\n' "$cpuid" "$pc"
	;;
gdbserver)
	require_s32k358
	echo "$me: GDB server for $gdb_device on localhost:$gdb_port; gdb-multiarch <image.elf> -ex 'target remote :$gdb_port'" >&2
	rm -rf "$tmp"
	trap - EXIT
	# exec keeps the probe lock (fd 9) held for as long as the server runs. -LocalhostOnly defaults
	# to 0 on Linux [GDBS], and this WSL shares the host's network; -if defaults to JTAG [GDBS]
	exec JLinkGDBServerCLExe -nogui -strict -LocalhostOnly 1 -if SWD -speed "$speed_khz" -endian little \
		-device "$gdb_device" -select "USB=$serial" \
		-port "$gdb_port" -swoport $((gdb_port + 1)) -telnetport $((gdb_port + 2)) -RTTTelnetPort "$rtt_port"
	;;
esac
