#!/usr/bin/env bash
# check_exclusives_test.sh — pins what scripts/check_exclusives.sh must refuse and must pass: two
# images GCC builds for the Cortex-M7 (a byte __atomic_exchange_n, which compiles to LDREXB/STREXB,
# and the same code with a plain store), and the forms GCC rarely emits (clrex with no operands, a
# doubleword, a conditional or .w one) through a fake objdump; and the two shared helpers that
# replace an exclusive (blob_cas.h, ioc.h), which must pass.
#
# Needs the ARM toolchain, so CI runs it in the cross job; without it this exits 2 (SKIP).
set -u
here=$(cd "$(dirname "$0")" && pwd)
for t in arm-none-eabi-gcc arm-none-eabi-objdump; do
	command -v "$t" >/dev/null 2>&1 || { echo "check_exclusives_test: SKIP: $t not found (the cross job runs this)"; exit 2; }
done
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { # check <want exit> <label> <image>...
	local want=$1 label=$2
	shift 2
	"$here/check_exclusives.sh" "$@" >/dev/null 2>"$tmp/err"
	rc=$?
	if [ "$rc" != "$want" ]; then
		echo "FAIL: $label (exit $rc, want $want)"
		sed 's/^/    /' "$tmp/err"
		fail=1
	fi
}
cat >"$tmp/swap.c" <<'EOF'
unsigned char cell;
unsigned char ioc_swap(unsigned char v) { return __atomic_exchange_n(&cell, v, __ATOMIC_ACQ_REL); }
void entry(void) { ioc_swap(1); }
EOF
cat >"$tmp/plain.c" <<'EOF'
unsigned char cell;
unsigned char ioc_swap(unsigned char v) { unsigned char old = cell; cell = v; return old; }
void entry(void) { ioc_swap(1); }
EOF
for s in swap plain; do
	arm-none-eabi-gcc -mcpu=cortex-m7 -mthumb -mfpu=fpv5-sp-d16 -mfloat-abi=hard -O2 -ffreestanding \
		-nostdlib -nostartfiles -Wl,-e,entry -Wl,-Ttext=0x00400000 -o "$tmp/$s.elf" "$tmp/$s.c" \
		|| { echo "check_exclusives_test: could not build $s.elf"; exit 1; }
done
check 1 'a byte __atomic_exchange_n (LDREXB/STREXB)' "$tmp/swap.elf"
grep -q 'ioc_swap: 0x[0-9a-f]*: ldrexb' "$tmp/err" \
	|| { echo "FAIL: a hit names its function, address and instruction"; sed 's/^/    /' "$tmp/err"; fail=1; }
check 0 'the same code with a plain store' "$tmp/plain.elf"
check 1 'one bad image among clean ones' "$tmp/plain.elf" "$tmp/swap.elf" "$tmp/plain.elf"
check 2 'no image'

# boards/common/blob_cas.h, the trace freeze word's compare-and-swap: masked on the Cortex-M7, so
# an image holding it passes; the compiler's own compare-exchange, which it replaces, does not
cat >"$tmp/cas.c" <<'EOF'
#include "blob_cas.h"
volatile uint32_t word;
bool raise_freeze(uint32_t gen) { return blob_cas_u32(&word, gen << 1, (gen << 1) | 1u); }
void entry(void) { raise_freeze(3u); }
EOF
cat >"$tmp/atomic_cas.c" <<'EOF'
#include <stdbool.h>
#include <stdint.h>
volatile uint32_t word;
bool raise_freeze(uint32_t gen) {
	uint32_t expected = gen << 1;
	return __atomic_compare_exchange_n(&word, &expected, expected | 1u, false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
}
void entry(void) { raise_freeze(3u); }
EOF
for s in cas atomic_cas; do
	arm-none-eabi-gcc -mcpu=cortex-m7 -mthumb -mfpu=fpv5-sp-d16 -mfloat-abi=hard -O2 -ffreestanding \
		-nostdlib -nostartfiles -Wl,-e,entry -Wl,-Ttext=0x00400000 -I"$here/../boards/common" \
		-o "$tmp/$s.elf" "$tmp/$s.c" || { echo "check_exclusives_test: could not build $s.elf"; exit 1; }
done
check 0 'blob_cas_u32 on the Cortex-M7 (masked)' "$tmp/cas.elf"
check 1 "the compiler's compare-exchange it replaces (LDREX/STREX)" "$tmp/atomic_cas.elf"
check 2 'an image that is not there' "$tmp/none.elf"

# boards/common/ioc.h, the cross-thread triple buffer: its exchange is ioc_swap, masked on the
# Cortex-M7, so an image that publishes and reads a channel passes
cat >"$tmp/ioc.c" <<'EOF'
#include "ioc.h"
static ioc_t ch;
static volatile uint8_t arena[IOC_ARENA_BYTES(sizeof(sig_t))] __attribute__((aligned(32)));
void entry(void) {
	int ever;
	ioc_init(&ch, arena, sizeof(sig_t));
	ioc_write(&ch, (sig_t){1u, 2u});
	(void)ioc_read(&ch);
	(void)ioc_read_ever(&ch, &ever);
}
EOF
arm-none-eabi-gcc -mcpu=cortex-m7 -mthumb -mfpu=fpv5-sp-d16 -mfloat-abi=hard -O2 -ffreestanding \
	-nostdlib -nostartfiles -Wl,-e,entry -Wl,-Ttext=0x00400000 -I"$here/../boards/common" \
	-o "$tmp/ioc.elf" "$tmp/ioc.c" || { echo "check_exclusives_test: could not build ioc.elf"; exit 1; }
check 0 'the IOC triple buffer on the Cortex-M7 (ioc_swap, masked)' "$tmp/ioc.elf"
arm-none-eabi-objdump -d "$tmp/ioc.elf" | grep -q 'cpsid' \
	|| { echo "FAIL: ioc.elf holds no cpsid: the exchange is not the masked one"; fail=1; }

# the forms GCC rarely emits, as objdump prints them
fake() { # fake <instruction lines, tab-separated as objdump's>
	printf '#!/bin/sh\ncat <<"OD_EOF"\n00400000 <f>:\n%s\nOD_EOF\n' "$1" >"$tmp/objdump"
	chmod +x "$tmp/objdump"
}
for insn in $'clrex' $'ldrexd\tr0, r1, [r2]' $'strexheq\tr0, r1, [r2]' $'ldrex.w\tr0, [r1]'; do
	fake "  400000:	f3bf 8f2f 	$insn"
	OBJDUMP="$tmp/objdump" check 1 "${insn%%$'\t'*}" "$tmp/plain.elf"
done
fake $'  400000:\t4770      \tbx\tlr\n  400002:\tbf00      \tnop'
OBJDUMP="$tmp/objdump" check 0 'no exclusive access' "$tmp/plain.elf"
fake $'  400000:\tf8d0 0000 \tldr.w\tr0, [r0]\n  400004:\t4770      \tbx\tlr\t@ strex in a comment'
OBJDUMP="$tmp/objdump" check 0 'a name in the operands or a comment is not an instruction' "$tmp/plain.elf"
printf '#!/bin/sh\nexit 1\n' >"$tmp/objdump"
OBJDUMP="$tmp/objdump" check 2 'an image objdump cannot read is not a clean one' "$tmp/plain.elf"
[ $fail = 0 ] && echo "check_exclusives_test: ok"
exit $fail
