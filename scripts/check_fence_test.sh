#!/usr/bin/env bash
# check_fence_test.sh — pins what scripts/check_fence.sh must refuse and must pass, on faked nm and
# objdump output in the form the binutils write it (the host job has no ARM toolchain).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
printf '#!/bin/sh\ncat "%s/nm.out"\n' "$tmp" > "$tmp/nm"
printf '#!/bin/sh\ncase "$1" in -s) cat "%s/map.out" ;; *) cat "%s/code.out" ;; esac\n' "$tmp" "$tmp" > "$tmp/objdump"
chmod +x "$tmp/nm" "$tmp/objdump"
nm_out() {
	cat <<'OUT'
08107f4c 00000028 t g_mpu_map
00000001 A mpu_fence
40020010 A xcore_layout_id
08101714 000000b0 T mpu_start
OUT
}
# the program's 1 MB without its last quarter, 256 KB of RAM, the shared 64 KB to read, the upper half of
# it to write, 256 bytes of the semaphores
cat > "$tmp/map.out" <<'OUT'

m4.elf:     file format elf32-littlearm

Contents of section .text:
 8107f4c 00001008 27c00206 00000010 23000211  ....'.......#...
 8107f5c 00000038 1f000b15 00800038 1d000b11  ...8.......8....
 8107f6c 00640258 0f000111                    .d.X....
OUT
cat > "$tmp/closed.txt" <<'OUT'
# what the fence closes
08000000 080fffff the main core's program
081c0000 081fffff the parameter journal
40020000 40020bff a DMA controller (DMA1, DMA2)
58024400 580247ff clocks (RCC)
58024c00 5802ffff a peripheral of the main core
OUT
code() { # code <what the image's own function does>
	cat <<'OUT'

m4.elf:     file format elf32-littlearm


Disassembly of section .text:

08101600 <cache_on>:
 8101600:	ldr	r3, [pc, #4]	@ (8101608 <cache_on+0x8>)
 8101602:	str	r2, [r3, #0]
 8101608:	.word	0x58024400

08101714 <mpu_start>:
 8101714:	bl	8101600 <cache_on>
 8101718:	bx	lr

OUT
	printf '08102000 <%s>:\n%s\n' "${FN:-glue_poll}" "$1"
}
run() { NM="$tmp/nm" OBJDUMP="$tmp/objdump" "$here/check_fence.sh" m4.elf "$tmp/closed.txt" 2>&1; }
check() { # check <want: refuse|pass> <label> <the function's code> [what it must say]
	nm_out > "$tmp/nm.out"
	code "$(printf '%b' "$3")" > "$tmp/code.out"
	said=$(run)
	rc=$?
	if { [ "$1" = refuse ] && [ $rc -ne 1 ]; } || { [ "$1" = pass ] && [ $rc -ne 0 ]; }; then
		echo "FAIL: $2 (want $1, exit $rc): $said"
		fail=1
	fi
	case "$said" in *"${4:-}"*) ;; *) echo "FAIL: $2: it does not say \"$4\": $said"; fail=1 ;; esac
}
at() { printf ' 8102000:\\tldr\\tr3, [pc, #8]\\t@ (810200c <glue_poll+0xc>)\\n%s\\n 810200c:\\t.word\\t%s' "$2" "$1"; }

check pass 'what runs before the map is on' ' 8102000:\tbx\tlr'
FN=crash_log check pass 'a crash, which switches the map off' "$(at 0x58024400 ' 8102002:\tldr\tr2, [r3, #0]')"
check pass 'the semaphores, which it has' "$(at 0x58026400 ' 8102002:\tstr\tr2, [r3, #0]')"
check refuse 'the same block past what it has' "$(at 0x58026400 ' 8102002:\tstr.w\tr2, [r3, #256]')" \
	'a peripheral of the main core, at 0x58026500: glue_poll'
check refuse 'a register of a DMA controller' "$(at 0x40020000 ' 8102002:\tstr\tr2, [r3, #4]')" \
	'a DMA controller (DMA1, DMA2), at 0x40020004: glue_poll'
check refuse 'one only read' "$(at 0x58024400 ' 8102002:\tldr.w\tr2, [r3, #224]')" 'clocks (RCC), at 0x580244e0: glue_poll'
check refuse 'an address loaded in two halves' \
	' 8102000:\tmovw\tr3, #17408\t@ 0x4400\n 8102004:\tmovt\tr3, #22530\t@ 0x5802\n 8102008:\tstr\tr2, [r3, #0]' 'clocks (RCC)'
check refuse 'one built from a constant of the instruction' \
	' 8102000:\tmov.w\tr3, #1073741824\t@ 0x40000000\n 8102004:\tadd.w\tr3, r3, #131072\t@ 0x20000\n 8102008:\tstr\tr2, [r3, #0]' 'a DMA controller'
check refuse 'one added to and used' "$(at 0x4001fc00 ' 8102002:\tadd.w\tr3, r3, #1024\t@ 0x400\n 8102006:\tstr\tr2, [r3, #0]')" 'a DMA controller'
check refuse 'one handed to a function' "$(at 0x40020000 ' 8102002:\tmov\tr0, r3\n 8102004:\tbl\t8102100 <start>')" 'a DMA controller'
check refuse 'the journal, in the bank the program is in' "$(at 0x081c0000 ' 8102002:\tldr\tr2, [r3, #0]')" 'the parameter journal'
check refuse "the main core's program" "$(at 0x08020000 ' 8102002:\tldr\tr2, [r3, #0]')" "the main core's program"
check pass 'its own program' "$(at 0x08107000 ' 8102002:\tldr\tr2, [r3, #0]')"
check pass 'a number no name is given to' "$(at 0x40ff0000 ' 8102002:\tmsr\tBASEPRI, r3')"
check pass 'a register that holds something else by then' \
	"$(at 0x58026400 ' 8102002:\tldr\tr3, [r3, #0]\n 8102004:\tstr.w\tr2, [r3, #256]')"
# 0x40020000 is DMA1 and the f32 2.03125: V code hands on values alone, and a floating point register takes
# nothing else
check refuse 'a number C code stores' "$(at 0x40020000 ' 8102002:\tstr\tr3, [r0, #4]')" 'a DMA controller'
FN=app__Speed_step check pass 'a number V code stores' "$(at 0x40020000 ' 8102002:\tstr\tr3, [r0, #4]')"
FN=app__Speed_step check refuse 'an address V code writes by' "$(at 0x40020000 ' 8102002:\tstr\tr0, [r3, #4]')" 'a DMA controller'
check pass 'a number a floating point register takes' "$(at 0x40020000 ' 8102002:\tvmov\ts15, r3')"
# the layout id is a hash with the bits of a DMA register here: a value, until something is read or written by it
check pass 'the layout id' "$(at 0x40020010 ' 8102002:\tldreq\tr3, [r0, #0]\n 8102004:\teorne\tr3, r4')"
check refuse 'a register at the address the layout id has' "$(at 0x40020010 ' 8102002:\tstr\tr2, [r3, #0]')" 'a DMA controller'

# 0x08000000 is the main core's program, and here a flag: stored, it is not the address used below a jump
flag=' 8102000:\tmov.w\tr2, #134217728\t@ 0x8000000'
used=' 8102008:\tldr\tr0, [r2, #0]'
for jump in 'b.n\t8102000 <glue_poll>' 'b.n\t8102004 <glue_poll+0x4>' 'b.w\t8102100 <start>' 'bx\tlr' 'pop\t{r4, pc}' 'ldr.w\tpc, [sp], #4'; do
	check pass "a flag stored above ${jump%%\\*}" "$flag\n 8102004:\tstr\tr2, [r1, #0]\n 8102006:\t$jump\n$used"
	check refuse "an address above ${jump%%\\*}" "$flag\n 8102006:\t$jump\n$used" "the main core's program"
done
check refuse 'a number stored, and used as an address' "$flag\n 8102004:\tstr\tr2, [r1, #0]\n$used" "the main core's program"
for jump in 'bne.n\t8102000 <glue_poll>' 'bxne\tlr' 'popne\t{r4, pc}' 'b.n\t8102008 <glue_poll+0x8>'; do
	check refuse "one stored above ${jump%%\\*}" "$flag\n 8102004:\tstr\tr2, [r1, #0]\n 8102006:\t$jump\n$used" "the main core's program"
done
check refuse 'one stored and read by above a jump' \
	"$flag\n 8102002:\tstr\tr2, [r1, #0]\n 8102004:\tldr\tr0, [r2, #0]\n 8102006:\tb.n\t8102000 <glue_poll>" "the main core's program"
check refuse 'a number C code stores above a jump' \
	"$(at 0x40020000 ' 8102002:\tstr\tr3, [r0, #4]\n 8102004:\tb.n\t8102000 <glue_poll>')" 'a DMA controller'
check refuse 'an open address stored above a jump, and past what is open below it' "$(at 0x58026400 \
	' 8102002:\tstr\tr3, [r0, #4]\n 8102004:\tb.n\t8102000 <glue_poll>\n 8102006:\tstr.w\tr2, [r3, #256]')" 'a peripheral of the main core, at 0x58026500'
FN=app__Speed_step check refuse 'an address V code stores above a jump, and writes by below it' "$(at 0x40020000 \
	' 8102002:\tstr\tr3, [r0, #4]\n 8102004:\tb.n\t8102000 <glue_poll>\n 8102006:\tstr\tr0, [r3, #4]')" 'a DMA controller'
FN=app__Speed_step check refuse 'an address in the register the flag was in' \
	" 8101ffa:\tmov.w\tr3, #134217728\t@ 0x8000000\n 8101ffe:\tstr\tr3, [r1, #0]\n$(at 0x40020000 \
	' 8102004:\tb.n\t8102000 <glue_poll>\n 8102006:\tstr\tr0, [r3, #4]')" 'a DMA controller'
FN=app__Speed_step check refuse 'one of two halves, stored above a jump' \
	" 8101ffa:\tmovs\tr2, #0\n 8101ffe:\tmovt\tr2, #2048\t@ 0x800\n 8102004:\tstr\tr2, [r1, #0]\n 8102006:\tbx\tlr\n$used" "the main core's program"
check refuse 'one stored that a jump on a condition takes past a return' \
	"$flag\n 8102002:\tstr\tr2, [r1, #0]\n 8102004:\tcbnz\tr0, 8102008 <glue_poll+0x8>\n 8102006:\tbx\tlr\n$used" "the main core's program"
check pass 'a flag that is the second of two stored at once' "$flag\n 8102004:\tstrd\tr3, r2, [r1]\n 8102006:\tbx\tlr\n$used"
for jump in 'tbb\t[pc, r3]' 'ldr.w\tpc, [r3, r4, lsl #2]'; do
	check refuse "one stored that a table takes past a return, ${jump%%\\*}" \
		"$flag\n 8102002:\tstr\tr2, [r1, #0]\n 8102004:\t$jump\n 8102006:\tbx\tlr\n$used" "the main core's program"
done
check refuse 'a jump through a table of the main core' "$(at 0x58026400 ' 8102002:\tldr.w\tpc, [r3, #256]')" 'a peripheral of the main core, at 0x58026500'
check refuse 'one read by where it is open, stored, and past that below a return' \
	' 8102000:\tmov.w\tr2, #135266304\t@ 0x8100000\n 8102002:\tldr\tr0, [r2, #0]\n 8102004:\tstr\tr2, [r1, #0]\n 8102006:\tbx\tlr\n 8102008:\tldr\tr0, [r2, #786432]' \
	'the parameter journal'
check refuse 'another number in the register that was stored' \
	"$flag\n 8102002:\tstr\tr2, [r1, #0]\n 8102004:\tmov.w\tr2, #134217728\t@ 0x8000000\n 8102006:\tb.n\t8102000 <glue_poll>\n$used" \
	"the main core's program"

# an image in which it finds nothing to look at was not looked at
code '' > "$tmp/code.out"
for gone in mpu_fence g_mpu_map; do
	nm_out | grep -v " $gone\$" > "$tmp/nm.out"
	run > /dev/null
	[ $? = 2 ] || { echo "FAIL: an image without $gone (want exit 2)"; fail=1; }
done
nm_out > "$tmp/nm.out"
: > "$tmp/map.out"
run > /dev/null
[ $? = 2 ] || { echo "FAIL: a memory map that could not be read (want exit 2)"; fail=1; }
[ $fail = 0 ] && echo "check_fence_test: ok"
