#!/usr/bin/env bash
# check_app_reach_test.sh — pins what scripts/check_app_reach.sh must refuse and must pass, on faked
# nm and objdump output in the form the binutils write it (the host job has no ARM toolchain).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
for t in nm objdump; do
	printf '#!/bin/sh\ncat "%s/%s.out"\n' "$tmp" "$t" > "$tmp/$t"
	chmod +x "$tmp/$t"
done

# an image with one thread of handlers, `front`, whose memory is 0x20000800..0x20000d00, and one FB
# whose handler calls app__Fb__on_10ms
nm_out() {
	cat <<'OUT'
20000d00 B __app_front_end__
20000800 B __app_front_start__
20000800 B gen__g_appmem_front
20000d00 B gen__g_sched_front
20001000 B app__name
20001000 B __data_start__
24000000 B g_far
OUT
	[ "$1" = trusted ] || echo '20009be8 B gen__g_apparea_front'
}
image() { # image <the FB's code>
	cat <<'OUT'

zone.elf:     file format elf32-littlearm

Sections:
Idx Name          Size      VMA       LMA       File off  Algn
  0 .text         00011108  08020000  08020000  000006d0  2**4
                  CONTENTS, ALLOC, LOAD, READONLY, CODE
  1 .app_front    00000500  20000800  08031fe0  00012014  2**3
                  ALLOC
  2 .bss          00008000  20000d00  08031fe0  00012014  2**3
                  ALLOC
  3 .far          00000100  24000000  08031fe0  00012014  2**3
                  ALLOC
  4 .comment      20000000  00000000  00000000  00012014  2**0
                  CONTENTS, READONLY

Disassembly of section .text:

OUT
	printf '%s\n' '08020100 <gen__app_front_fb_on_10ms>:' \
		' 8020100:	ldr	r2, [pc, #12]	@ (8020110 <gen__app_front_fb_on_10ms+0x10>)' \
		' 8020106:	beq.n	8020104 <gen__app_front_fb_on_10ms+0x4>' \
		' 802010a:	b.w	8020200 <app__Fb__on_10ms>' \
		' 8020110:	.word	0x20000c23' '' \
		'08020200 <app__Fb__on_10ms>:' "$1" '' \
		'08020300 <power__decide>:' ' 8020300:	ldr	r0, [pc, #4]	@ (8020308 <power__decide+0x8>)' \
		' 8020308:	.word	0x20001004' '' \
		'08020400 <math__plus>:' ' 8020400:	adds	r0, r0, r1' ' 8020402:	bx	lr' '' \
		'08020480 <v_panic>:' ' 8020480:	.word	0x20001000' '' \
		'080204c0 <app_sys>:' ' 80204c0:	.word	0x20001000' '' \
		'08020500 <gen__front_thread_entry>:' ' 8020500:	bl	8020100 <gen__app_front_fb_on_10ms>' \
		' 8020504:	.word	0x20000d10'
}
check() { # check <want: refuse|pass> <label> <the FB's code> [trusted] ; what it says is in $said
	nm_out "${4:-}" > "$tmp/nm.out"
	image "$3" > "$tmp/objdump.out"
	said=$(NM="$tmp/nm" OBJDUMP="$tmp/objdump" "$here/check_app_reach.sh" zone.elf 2>&1)
	rc=$?
	if { [ "$1" = refuse ] && [ $rc -ne 1 ]; } || { [ "$1" = pass ] && [ $rc -ne 0 ]; }; then
		echo "FAIL: $2 (want $1, exit $rc): $said"
		fail=1
	fi
}
own=' 8020200:	.word	0x20000820'
check pass "a handler that stays in its thread's memory" "$own"
check pass 'the last byte of it' ' 8020200:	.word	0x20000cff'
check pass 'a constant in flash' ' 8020200:	.word	0x08031000'
check pass 'a number that is no address of RAM' ' 8020200:	.word	0x40000000'
check pass 'a function of another module that touches nothing' ' 8020200:	bl	8020400 <math__plus>'
check pass 'a panic, a crash whatever it touches' ' 8020200:	bl	8020480 <v_panic>'
check pass 'the system call of a service, behind which is the platform' ' 8020200:	bl	80204c0 <app_sys>'
check refuse "a constant of the application's module in RAM" ' 8020200:	.word	0x20001000'
case "$said" in
*'app__name: gen__app_front_fb_on_10ms -> app__Fb__on_10ms'*) ;;
*) echo "FAIL: it names neither the constant nor the calls: $said"; fail=1 ;;
esac
check refuse 'the global that lies right after it' ' 8020200:	.word	0x20000d00'
check refuse 'another RAM of the chip' ' 8020200:	.word	0x24000010'
check refuse 'an address loaded in two halves' "$(printf ' 8020200:\tmovw\tr3, #4096\t@ 0x1000\n 8020204:\tmovt\tr3, #8192\t@ 0x2000')"
check refuse 'a constant of a module the application calls' ' 8020200:	bl	8020300 <power__decide>'
check refuse 'and jumps to at its end' ' 8020200:	b.w	8020300 <power__decide>'
check refuse 'and reaches by its address' ' 8020200:	.word	0x08020301'
check pass 'a thread whose handlers keep their privileges' ' 8020200:	.word	0x20001000' trusted

# an image in which it finds nothing to look at was not looked at
nm_out '' > "$tmp/nm.out"
image "$own" | sed 's/gen__app_front_fb/gen__fb/' > "$tmp/objdump.out"
NM="$tmp/nm" OBJDUMP="$tmp/objdump" "$here/check_app_reach.sh" zone.elf > /dev/null 2>&1
[ $? = 2 ] || { echo "FAIL: a thread with no handler found (want exit 2)"; fail=1; }
image "$own" | sed '/ALLOC$/d' > "$tmp/objdump.out"
NM="$tmp/nm" OBJDUMP="$tmp/objdump" "$here/check_app_reach.sh" zone.elf > /dev/null 2>&1
[ $? = 2 ] || { echo "FAIL: an image with no RAM found (want exit 2)"; fail=1; }
NM=false OBJDUMP="$tmp/objdump" "$here/check_app_reach.sh" zone.elf > /dev/null 2>&1
[ $? = 2 ] || { echo "FAIL: a symbol lister that fails (want exit 2)"; fail=1; }
[ $fail = 0 ] && echo "check_app_reach_test: ok"
exit $fail
