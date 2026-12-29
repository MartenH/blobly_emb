#!/usr/bin/env bash
# check_fence.sh <image.elf> <closed.txt> — a second core's code stays inside its fence
# (docs/memory-protection.md "The helper core" and "The second core of the S32K358").
#
# A second core whose memory map is a fence (MPU_FENCE) reaches what that map lists and nothing else:
# whatever it leaves out is a memory fault that resets the ECU, at the first run that gets there. The
# configuration can put none of it there; C code written by hand can. So this reads the fence out of the
# linked image, and refuses code that loads or stores outside it at an address of the board's list, which
# names what lies there: a CAN controller, DMA, the flash, clocks. Left out is what runs without the map:
# before it is on (mpu_start and what it calls), and in a crash, which switches it off (crash_log, crash.h).
#
# An address counts where it is read or written, and in C also where it is handed on. In V code
# (module__function) a number that is only handed on is a value: the f32 2.5 has the bits of a register's
# address, and V code has no registers. Nor is the layout id the two cores compare an address (the image's
# symbol xcore_layout_id): it is a hash, and may have the bits of any.
#
# A function is read from top to bottom, over its jumps. The code below a return, and below a jump back or out of
# the function, is reached from elsewhere. So a flag is not followed there: a number the instruction itself holds
# (mov) that was stored, not read or written by, with no other jump since, which may have taken it there.
#
# Known limits: addresses are read from the code of one function at a time. One taken from a table or worked
# out at run time is left to the fault. So is one that C code hands on where it equals the layout id bit for
# bit, and one that is taken for such a flag, and read or written by below the jump.
#
#   NM=<nm> OBJDUMP=<objdump>   the binutils (default arm-none-eabi-*); scripts/check_fence_test.sh fakes them
set -euo pipefail
usage="usage: check_fence.sh <image.elf> <closed.txt>"
elf=${1:?$usage}
closed=${2:?$usage}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
nm=${NM:-arm-none-eabi-nm}
objdump=${OBJDUMP:-arm-none-eabi-objdump}
"$nm" -S "$elf" > "$tmp/nm" || { echo "check_fence: could not read the symbols of $elf" >&2; exit 2; }
grep -q ' mpu_fence$' "$tmp/nm" || { echo "check_fence: $elf has no fence (MPU_FENCE, boards/common/mpu.h)" >&2; exit 2; }
read -r from size < <(awk '$4 == "g_mpu_map" {print $1, $2}' "$tmp/nm") || true
[ -n "${size:-}" ] || { echo "check_fence: $elf has no memory map (g_mpu_map)" >&2; exit 2; }
"$objdump" -s --start-address="0x$from" --stop-address="$((0x$from + 0x$size))" "$elf" > "$tmp/map" \
	&& "$objdump" -d --no-show-raw-insn "$elf" > "$tmp/code" \
	|| { echo "check_fence: could not read the code of $elf" >&2; exit 2; }

layout=$(awk '$3 == "xcore_layout_id" {print $1}' "$tmp/nm")

# mawk has no strtonum, hence hex()
awk -v elf="$elf" -v layout="$layout" '
function hex(s,    i, n) {
	n = 0
	for (i = 1; i <= length(s); i++) n = n * 16 + index("0123456789abcdef", substr(s, i, 1)) - 1
	return n
}
function bits(v, low, n) { return int(v / 2 ^ low) % 2 ^ n }
# a word of the memory dump, which shows its bytes in the order they lie
function word(s) { return hex(substr(s, 7, 2) substr(s, 5, 2) substr(s, 3, 2) substr(s, 1, 2)) }
# may this core read there at all? The last region that covers it decides
function open(a,    i, part) {
	for (i = regions; i >= 1; i--) {
		if (a < base[i] || a >= base[i] + len[i]) continue
		part = int((a - base[i]) / (len[i] / 8))
		if (bits(rasr[i], 8 + part, 1) == 0) return bits(rasr[i], 24, 3) != 0
	}
	return 0
}
function use(a,    i) {
	if (a >= 4294967296) a -= 4294967296
	for (i = 1; i <= names; i++) if (a >= lo[i] && a <= hi[i]) {
		if (!open(a) && !((fn, a) in said)) uses[fn] = uses[fn] sprintf("\n  %s, at 0x%08x: %s", name[i], a, fn)
		said[fn, a] = 1
		return
	}
}
# a register gets another value: a literal nothing was read or written by may still be an address
function forget(r) {
	if ((r in val) && literal[r] && val[r] != id && fn !~ /[a-z0-9]__[A-Za-z]/) use(val[r])
	delete val[r]; delete literal[r]; delete flag[r]
}
function set(r, v, lit) { forget(r); val[r] = v; literal[r] = lit }
function forget_all(    r) { for (r in val) forget(r) }

BEGIN { id = layout == "" ? -1 : hex(layout) }
FNR == 1 { file++ }
file == 1 { # the board list
	if ($0 !~ /^#/ && NF > 2) {
		lo[++names] = hex($1); hi[names] = hex($2)
		name[names] = $0; sub(/^[^ ]+ +[^ ]+ +/, "", name[names])
	}
	next
}
file == 2 { # the map: address, up to four words, their text
	if ($0 ~ /^ [0-9a-f]+ [0-9a-f]/) {
		line = substr($0, length($1) + 3, 35)
		k = split(line, w, " ")
		for (i = 1; i <= k; i++) {
			if (words++ % 2 == 0) base[++regions] = word(w[i])
			else { rasr[regions] = word(w[i]); len[regions] = 2 ^ (bits(rasr[regions], 1, 5) + 1) }
		}
	}
	next
}
file == 3 { # the words between the code, and who calls whom
	if ($0 ~ /^[0-9a-f]+ <[^>]+>:$/) { fn = substr($2, 2, length($2) - 3); have[fn] = 1; next }
	if ($2 == ".word") literals[$1] = hex(substr($3, 3))
	if ($2 ~ /^b/ && $NF ~ /^<[^+]+>$/) calls[fn] = calls[fn] " " substr($NF, 2, length($NF) - 2)
	next
}
/^[0-9a-f]+ <[^>]+>:$/ { forget_all(); fn = substr($2, 2, length($2) - 3); next }
!/^ / || $2 == ".word" || $2 == ".short" { next }
{
	op = $2; reg = $3; sub(/,$/, "", reg)
	text = $0; sub(/[@;].*/, "", text)
}
# an address: a word beside the code, or two halves
op ~ /^ldr/ && match($0, /@ \([0-9a-f]+/) {
	at = substr($0, RSTART + 3, RLENGTH - 3) ":"
	if (at in literals) set(reg, literals[at], 1)
	else forget(reg)
	next
}
op == "movw" { v = $4; sub(/^#/, "", v); set(reg, v + 0, 0); next }
op == "movt" { v = $4; sub(/^#/, "", v); val[reg] = v * 65536 + val[reg]; literal[reg] = 1; delete flag[reg]; next }
op ~ /^mov(s|\.w)?$/ && $4 ~ /^#/ { v = $4; sub(/^#/, "", v); set(reg, v + 0, 0); flag[reg] = 0; next }
op ~ /^add(s|w|\.w|s\.w)?$/ {
	k = split(text, w, /[ \t,]+/)
	v = w[k] == "" ? w[k - 1] : w[k]
	from = (w[k] == "" ? k - 1 : k) > 5 ? w[5] : reg
	if (v ~ /^#/ && (from in val)) { sub(/^#/, "", v); v = val[from] + v; literal[from] = 0; set(reg, v, 1) }
	else forget(reg)
	next
}
# a jump that may take what the registers hold below: on a condition, by a table, ahead in the function
op ~ /^(b(eq|ne|cs|cc|hs|lo|mi|pl|vs|vc|hi|ls|ge|lt|gt|le)(\.[nw])?|cbn?z|tb[bh])$/ ||
(op ~ /^ldr/ && reg == "pc" && text !~ /\[sp\]/) ||
(op ~ /^b(\.[nw])?$/ && index($NF, "<" fn "+") == 1 && hex($(NF - 1)) > hex(substr($1, 1, length($1) - 1))) {
	split("", flag)
	if (reg != "pc") next # a table read into pc is a load as well
}
# a return, or a jump back or out of the function
op ~ /^b(\.[nw])?$/ || (op == "bx" && reg == "lr") || (op ~ /^(pop|ldmia|ldr)(\.w)?$/ && text ~ /(\tpc, \[sp\]|pc\})/) {
	for (r in flag) if (flag[r]) forget(r)
	next
}
# a load or a store: [register] or [register, #offset]
match(text, /\[[a-z0-9]+/) {
	r = substr(text, RSTART + 1, RLENGTH - 1)
	if (r in val) {
		off = 0
		if (match(text, /, #-?[0-9]+\]/)) off = substr(text, RSTART + 3, RLENGTH - 4) + 0
		use(val[r] + off)
		literal[r] = 0
		delete flag[r]
	}
	if (op !~ /^v?st/) forget(reg)
	else {
		if (reg in flag) flag[reg] = 1
		reg = $4; sub(/,$/, "", reg)
		if (op ~ /^strd/ && (reg in flag)) flag[reg] = 1
	}
	next
}
# a call takes r0..r3 and gives them back changed
op ~ /^blx?$/ { for (i = 0; i < 4; i++) forget("r" i); forget("ip"); forget("lr"); next }
# a floating point register takes a value
op ~ /^vmov/ { k = split(text, w, /[ \t,]+/); for (i = 5; i <= k; i++) literal[w[i]] = 0; next }
op !~ /^(b|cb|cmp|cmn|tst|teq|push|pop|it|nop|dsb|dmb|isb|cps|svc|udf|bkpt|msr|v|stm)/ { forget(reg) }

END {
	forget_all()
	if (regions == 0 || names == 0) { print "check_fence: " elf ": no memory map read" > "/dev/stderr"; exit 2 }
	early["mpu_start"] = early["crash_log"] = 1
	todo[1] = "mpu_start"; todo[2] = "crash_log"; n = 2
	for (i = 1; i <= n; i++) {
		k = split(calls[todo[i]], c, " ")
		for (j = 1; j <= k; j++) if ((c[j] in have) && !(c[j] in early)) { early[c[j]] = 1; todo[++n] = c[j] }
	}
	for (f in uses) if (!(f in early)) found = found uses[f]
	if (found != "") {
		print "check_fence: " elf ": this runs on the second core, whose memory map closes what it uses" > "/dev/stderr"
		print "(what, where, in which function). The main core has it: ask there, over the shared memory" > "/dev/stderr"
		print "(docs/memory-protection.md, \"The helper core\" and \"The second core of the S32K358\")." found > "/dev/stderr"
		exit 1
	}
}' "$closed" "$tmp/map" "$tmp/code" "$tmp/code"
