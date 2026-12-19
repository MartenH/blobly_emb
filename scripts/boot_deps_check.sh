#!/usr/bin/env bash
# boot_deps_check.sh — a [boot] node's bootloader is remade when ANY source it was built from
# changes, including the ones only the C compiler knows: headers, and the backend can_backend.c
# includes textually (the one its board's CAN_DEFS selects: driver/can/can_fdcan.c, can_flexcan.c).
# boot/boot.mk takes those from the compiler's own dependency output; this asks make. Run after the
# cross builds (the CI cross job does).
set -uo pipefail
cd "$(dirname "$0")/.."
fail=0
# Every question holds the generated makefile old (-o): make remakes an included makefile even under
# -q, and a newer tools/tools.mk would rebuild the generators and regenerate the node to answer it.
HOLD="-o gen/.stamp"
ref=$(mktemp)
trap 'rm -f "$ref"' EXIT
# The questions ask how boot/boot.mk's rules behave, which every bootloader shares: one bus-only and
# one DoIP bootloader per CAN backend are asked (BOOT_DEPS_ALL=1: every one)
declare -A asked
# compiled <dir> <file>: V compiled <file> into the bootloader (V3 lists it by absolute path, older V
# relative to where it ran)
compiled() { grep -qxE "(\./|$PWD/)$2" "$1/build/boot/boot.c.files" 2>/dev/null; }
sigs_keep() { find "$1/build" -name '*.sig' -exec cp -p {} {}.keep \; ; }
sigs_back() {
	find "$1/build" -name '*.sig' | while read -r f; do [ -f "$f.keep" ] || rm -f "$f"; done
	find "$1/build" -name '*.sig.keep' | while read -r k; do mv -f "$k" "${k%.keep}"; done
}
for ecu in examples/*/nodes/*/ecu.toml examples/*/ecu.toml; do
	grep -qx '\[boot\]' "$ecu" || continue
	d=$(dirname "$ecu")
	make -C "$d" boot >/dev/null 2>&1 || { echo "boot_deps_check: $d: boot does not build"; fail=1; continue; }
	make -C "$d" -q $HOLD boot >/dev/null 2>&1 || { echo "boot_deps_check: $d: boot still out of date after a build"; fail=1; continue; }
	# the CAN backend its board compiles in (board.mk CAN_DEFS, which driver/can/can_backend.c reads)
	board=$(awk '$1 == "BOARD" { print $3; exit }' "$d/Makefile")
	backend=$(grep -oE 'BLOB_CAN_[A-Z]+' "boards/$board/board.mk" 2>/dev/null | head -1 | sed 's/BLOB_CAN_//' | tr 'A-Z' 'a-z')
	[ -f "driver/can/can_$backend.c" ] || { echo "boot_deps_check: $d: no CAN backend read from boards/$board/board.mk"; fail=1; continue; }
	kind=can/$backend
	compiled "$d" driver/doipnet/doipnet.v && kind=doip/$backend
	if [ "${BOOT_DEPS_ALL:-}" != 1 ] && [ -n "${asked[$kind]:-}" ]; then
		echo "boot_deps_check: $d ok (a $kind bootloader, asked of ${asked[$kind]})"
		continue
	fi
	asked[$kind]=$d
	for src in "driver/can/can_$backend.c" driver/can/can_port.h boards/common/bootcell.h comm/diag/step.v comm/isotp/isotp.v driver/doipnet/doipnet.v scripts/vdeps.sh tools/tools.mk; do
		# a V module only the DoIP boot compiles in (driver/doipnet) is no dependency of a bus-only one
		case $src in
			*.v) compiled "$d" "$src" || continue ;;
		esac
		# made newer, then its time put back: make is where it was
		touch -r "$src" "$ref"
		touch "$src"
		if make -C "$d" -q $HOLD boot >/dev/null 2>&1; then
			echo "boot_deps_check: $d: touching $src leaves the bootloader up to date — a dependency is missing"
			fail=1
		fi
		touch -r "$ref" "$src"
	done
	# how V runs is an input: another define leaves the bootloader out of date (asking rewrites the
	# signature, which is put back after)
	sigs_keep "$d"
	if make -C "$d" -q $HOLD boot BOOT_VDEFS="-d boot_deps_check" >/dev/null 2>&1; then
		echo "boot_deps_check: $d: the bootloader ignores a change of V flags"
		fail=1
	fi
	sigs_back "$d"
	# without its record (boot/boot.mk v_deps) the generated C is not current, whatever its age
	cp -p "$d/build/boot/boot.c.d" "$ref"
	rm -f "$d/build/boot/boot.c.d"
	if make -C "$d" -q $HOLD boot >/dev/null 2>&1; then
		echo "boot_deps_check: $d: the bootloader's C without its record reads as up to date"
		fail=1
	fi
	cp -p "$ref" "$d/build/boot/boot.c.d"
	make -C "$d" -q $HOLD boot >/dev/null 2>&1 || { echo "boot_deps_check: $d: the bootloader is out of date with its record put back"; fail=1; }
	# The app-slot layout (boot/boot.mk boot_layout) is asked of the whole $(CC) as it runs: a
	# compiler written behind an assignment still gets it, and a host-only `make gen` with no
	# compiler at all still generates. Both parses sign another command, so the signatures are
	# kept, with their times, and put back.
	sigs_keep "$d"
	ld=$(make -s -C "$d" --no-print-directory --eval 'boot-deps-layout: ; @echo "$(call boot_layout,app-ld)"' boot-deps-layout CC='BOOT_DEPS_CHECK=1 arm-none-eabi-gcc' 2>/dev/null | tail -1)
	case $ld in
		*__flash_base__=*) ;;
		*) echo "boot_deps_check: $d: a CC behind an assignment gets no app-slot layout ('$ld')"; fail=1 ;;
	esac
	make -C "$d" gen CC=boot-deps-check-no-such-gcc >/dev/null 2>&1 || { echo "boot_deps_check: $d: make gen fails with no cross compiler"; fail=1; }
	sigs_back "$d"
	make -C "$d" -q $HOLD boot >/dev/null 2>&1 || { echo "boot_deps_check: $d: the bootloader is out of date with its signatures restored"; fail=1; }
	echo "boot_deps_check: $d ok"
done
exit $fail
