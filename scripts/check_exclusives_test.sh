#!/usr/bin/env bash
# check_exclusives_test.sh — pins what scripts/check_exclusives.sh must refuse and must pass: two
# images GCC builds for the Cortex-M7 (a byte __atomic_exchange_n, which compiles to LDREXB/STREXB,
# and the same code with a plain store), and the forms GCC rarely emits (clrex with no operands, a
# doubleword, a conditional or .w one) through a fake objdump. And that the two shared helpers
# (blob_cas.h, ioc.h) follow the MCU's feature (mcu_features.h): masked where MCU_EXCLUSIVES is 0,
# exclusive and masking nothing where it is 1, refused by the compiler where it is not stated; and
# that every board states it.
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

# boards/common/blob_cas.h, the trace freeze word's compare-and-swap, and boards/common/ioc.h, the
# cross-thread triple buffer's exchange (ioc_swap), each built for an MCU with exclusives and for one
# without. The compiler's own compare-exchange is what blob_cas.h stands in for where there are none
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
build() { # build <cpu> <source> <out> <flag>...
	local cpu=$1 src=$2 out=$3
	shift 3
	arm-none-eabi-gcc -mcpu="$cpu" -mthumb -mfloat-abi=soft -O2 -ffreestanding "$@" \
		-nostdlib -nostartfiles -Wl,-e,entry -Wl,-Ttext=0x00400000 -I"$here/../boards/common" \
		-o "$tmp/$out.elf" "$tmp/$src.c"
}
must_build() { build "$@" || { echo "check_exclusives_test: could not build $3.elf"; exit 1; }; }
masks() { arm-none-eabi-objdump -d "$tmp/$1.elf" | grep 'cpsid' >/dev/null; }
must_build cortex-m7 atomic_cas atomic_cas
check 1 "the compiler's compare-exchange (LDREX/STREX)" "$tmp/atomic_cas.elf"
check 2 'an image that is not there' "$tmp/none.elf"
for cpu in cortex-m7 cortex-m4; do
	for s in cas ioc; do
		must_build "$cpu" "$s" "${s}_mask" -DMCU_EXCLUSIVES=0
		check 0 "$s.c on a $cpu without exclusives" "$tmp/${s}_mask.elf"
		masks "${s}_mask" || { echo "FAIL: $s.c on a $cpu without exclusives masks nothing"; fail=1; }
		must_build "$cpu" "$s" "${s}_excl" -DMCU_EXCLUSIVES=1
		check 1 "$s.c on a $cpu with exclusives" "$tmp/${s}_excl.elf"
		! masks "${s}_excl" || { echo "FAIL: $s.c on a $cpu with exclusives masks interrupts"; fail=1; }
	done
done
for s in cas ioc; do
	if build cortex-m7 "$s" unstated 2>"$tmp/err"; then
		echo "FAIL: $s.c builds for a target that does not state MCU_EXCLUSIVES"; fail=1
	elif ! grep -q 'MCU_EXCLUSIVES is not stated' "$tmp/err"; then
		echo "FAIL: $s.c without MCU_EXCLUSIVES is refused for another reason"; sed 's/^/    /' "$tmp/err"; fail=1
	fi
done

# --board: whether the gate applies is the board's own word, which every board states and hands to
# each core's compile
check 0 'a board with exclusives' --board h755zi "$tmp/ioc_excl.elf"
check 1 'a board without exclusives' --board s32k358frdm "$tmp/ioc_excl.elf"
check 0 'a clean image of a board without exclusives' --board s32k358frdm "$tmp/ioc_mask.elf"
check 2 'an image that is not there, of a board with exclusives' --board h755zi "$tmp/none.elf"
check 2 'an unknown board' --board nosuch "$tmp/ioc_mask.elf"
check 2 'no board name' --board '' "$tmp/ioc_mask.elf"
check 2 'a board and no image' --board h755zi
for mk in "$here"/../boards/*/board.mk; do
	b=$(basename "$(dirname "$mk")")
	check 0 "board $b states MCU_EXCLUSIVES" --board "$b" "$tmp/ioc_mask.elf"
	for v in BOARD_DEFS BOARD_DEFS_SAT; do
		defs=$(MAKEFLAGS='' make -s --no-print-directory -f "$mk" --eval="defs: ; @echo '\$($v)'" REPO="$here/.." defs)
		[ -n "$defs" ] || [ $v = BOARD_DEFS ] || continue # a board with one core
		case " $defs " in
			*' -DMCU_EXCLUSIVES='[01]' '*) ;;
			*) echo "FAIL: boards/$b/board.mk $v does not carry MCU_EXCLUSIVES"; fail=1 ;;
		esac
	done
done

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
