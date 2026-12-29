#!/usr/bin/env bash
# check_exclusives.sh [--board <board>] <image.elf>... — the no-exclusives gate (plan D18), for an
# image whose MCU does not support them.
#
# With --board, the board's board.mk says whether it applies: MCU_EXCLUSIVES 1 (the STM32H7s) passes
# the images unread, 0 (the S32K358) checks them, and a board that states neither is an error, never
# a pass. Without it the images are checked. The code the images share (boards/common/ioc.h's
# ioc_swap, blob_cas.h) chooses by the same variable (boards/common/mcu_features.h).
#
# "S32K3 does not support the ARM load- and store-exclusive instructions" (S32K3xx RM Rev 12
# §17.1.1), and the cores share no coherent cache, so an LDREX/STREX pair there promises no
# atomicity between cores (and, until the bench says otherwise, none on one core either). They
# reach an image without anyone writing them: GCC compiles __atomic_exchange_n and the C11
# compare-and-swap to them for Cortex-M7, and so does anything the V runtime or libgcc brings in.
# So this reads the disassembly of the linked image, the one place all of them show, and refuses
# every exclusive access in it: ldrex, strex and clrex with any width (b, h, d), condition or
# encoding (.w) suffix.
#
# Exit: 0 = no exclusive access, or a board that has them; 1 = found (each printed with its function
# and address); 2 = usage, an unknown board, or an image objdump cannot read.
#
#   OBJDUMP=<objdump>   the disassembler (default arm-none-eabi-objdump)
set -uo pipefail
usage() { echo "usage: check_exclusives.sh [--board <board>] <image.elf>..." >&2; exit 2; }
has='' board=''
if [ "${1:-}" = --board ]; then
	[ $# -ge 2 ] || usage
	board=$2
	shift 2
	repo=$(cd "$(dirname "$0")/.." && pwd)
	mk=$repo/boards/$board/board.mk
	[ -n "$board" ] && [ -f "$mk" ] || { echo "check_exclusives: no board '$board' ($mk)" >&2; exit 2; }
	# asked of make, not read as text: the value the build itself compiles with. This runs inside
	# no make, so a caller's flags are dropped
	has=$(MAKEFLAGS='' make -s --no-print-directory -f "$mk" --eval='mcu-exclusives: ; @echo $(MCU_EXCLUSIVES)' \
		REPO="$repo" mcu-exclusives) || { echo "check_exclusives: make could not read $mk" >&2; exit 2; }
	case $has in
		0 | 1) ;;
		*) echo "check_exclusives: $mk states no MCU_EXCLUSIVES of 1 or 0 (it reads '$has')" >&2; exit 2 ;;
	esac
fi
[ $# -ge 1 ] || usage
objdump=${OBJDUMP:-arm-none-eabi-objdump}
found=0
for elf in "$@"; do
	[ -f "$elf" ] || { echo "check_exclusives: $elf: no such file" >&2; exit 2; }
	[ "$has" != 1 ] || continue
	dis=$("$objdump" -d "$elf" 2>&1) || { echo "check_exclusives: $objdump could not read $elf" >&2; exit 2; }
	# objdump -d prints a header `<addr> <function>:`, then one instruction a line, tab-separated:
	# `  <addr>:`, the encoding, the mnemonic, the operands (clrex has none)
	hits=$(printf '%s\n' "$dis" | awk -F'\t' '
		/^[0-9a-fA-F]+ <.*>:$/ { fn = $0; sub(/^[0-9a-fA-F]+ </, "", fn); sub(/>:$/, "", fn); next }
		NF >= 3 && $3 ~ /^(ldrex|strex|clrex)/ {
			at = $1; gsub(/[ :]/, "", at)
			printf "  %s: 0x%s: %s %s\n", (fn == "" ? "?" : fn), at, $3, (NF >= 4 ? $4 : "")
		}')
	if [ -n "$hits" ]; then
		echo "check_exclusives: $elf uses load/store-exclusive instructions, which its MCU does not support${board:+ (boards/$board/board.mk MCU_EXCLUSIVES 0)} (S32K3 RM §17.1.1, plan D18):" >&2
		printf '%s\n' "$hits" >&2
		found=1
	fi
done
exit $found
