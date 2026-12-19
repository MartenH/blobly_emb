#!/usr/bin/env bash
# check_exclusives.sh <image.elf>... — the no-exclusives gate, for every cross image (plan D18):
# the S32K3 cannot run them, and the code the images share (boards/common/ioc.h's ioc_swap,
# blob_cas.h) is one copy, so no Cortex-M image carries one.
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
# Exit: 0 = no exclusive access, 1 = found (each printed with its function and address), 2 = usage,
# or an image objdump cannot read.
#
#   OBJDUMP=<objdump>   the disassembler (default arm-none-eabi-objdump)
set -uo pipefail
[ $# -ge 1 ] || { echo "usage: check_exclusives.sh <image.elf>..." >&2; exit 2; }
objdump=${OBJDUMP:-arm-none-eabi-objdump}
found=0
for elf in "$@"; do
	[ -f "$elf" ] || { echo "check_exclusives: $elf: no such file" >&2; exit 2; }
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
		echo "check_exclusives: $elf uses load/store-exclusive instructions, which the S32K3 does not support (RM §17.1.1) and no cross image carries (plan D18):" >&2
		printf '%s\n' "$hits" >&2
		found=1
	fi
done
exit $found
