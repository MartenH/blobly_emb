#!/usr/bin/env bash
# check_app_reach.sh <image.elf> — what the handlers of a board's image can touch in RAM
# (docs/memory-protection.md "Application memory").
#
# A handler that runs without privileges may read and write its own thread's memory and read flash.
# Anything else is a memory fault that resets the ECU, at the first run that gets there. The way there
# seldom looks like one: V keeps a `const` that is a string, an enum's value or anything it computes at
# the start in RAM, in the application's module and in any other that the application calls. So this
# follows the calls from every such handler through the linked image and refuses an address of RAM outside
# the thread's area, naming the global and the calls that lead to it.
#
# A thread whose handlers keep their privileges (`trusted = true`) has no `g_apparea_<thread>`
# and is not looked at. Known limit: calls and addresses are read from the code. One taken from a table
# in flash, or worked out at run time, is left to the fault.
#
#   NM=<nm> OBJDUMP=<objdump>   the binutils (default arm-none-eabi-*); scripts/check_app_reach_test.sh
#                               fakes them
set -euo pipefail
elf=${1:?usage: check_app_reach.sh <image.elf>}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${NM:-arm-none-eabi-nm}" "$elf" > "$tmp/nm" \
	|| { echo "check_app_reach: could not read the symbols of $elf" >&2; exit 2; }
threads=$(awk 'sub(/^gen__g_apparea_/, "", $3) {print $3}' "$tmp/nm")
[ -n "$threads" ] || exit 0
"${OBJDUMP:-arm-none-eabi-objdump}" -h -d --no-show-raw-insn "$elf" > "$tmp/code" \
	|| { echo "check_app_reach: could not read the code of $elf" >&2; exit 2; }

# mawk has no strtonum, hence hex()
awk -v elf="$elf" -v threads="$threads" '
function hex(s,    i, n) {
	n = 0
	for (i = 1; i <= length(s); i++) n = n * 16 + index("0123456789abcdef", substr(s, i, 1)) - 1
	return n
}
# what lies at an address: the last symbol up to it, the linker script marks (__data_start__) aside
function named(a,    s, best) {
	for (s in at) if (s !~ /^__/ && at[s] <= a && (best == "" || at[s] > at[best])) best = s
	return best
}
FILENAME != ARGV[1] { code = 1 }
!code { if (NF == 3 && $3 !~ /^\$/) at[$3] = hex($1); next }

# the sections: name, size and address on one line, the flags on the next
/^ +[0-9]+ [^ ]+ +[0-9a-f]+ +[0-9a-f]+ / { size = hex($3); from = hex($4); next }
/ALLOC/ && !/READONLY/ && size > 0 { ram++; lo[ram] = from; hi[ram] = from + size; size = 0; next }

/^[0-9a-f]+ <[^>]+>:$/ { fn = substr($2, 2, length($2) - 3); start[hex($1)] = fn; have[fn] = 1; next }
!/^ / || fn == "" { next }
# an address in the code: a word beside it, or the two halves an instruction pair loads
$2 == ".word" { refs[fn] = refs[fn] " " hex(substr($3, 3)); next }
$2 == "movw" { sub(/^#/, "", $4); low[$3] = $4; next }
$2 == "movt" { sub(/^#/, "", $4); refs[fn] = refs[fn] " " ($4 * 65536 + low[$3]); next }
# a call, or a jump into another function: its target is named without an offset
$2 ~ /^b/ && $NF ~ /^<[^+]+>$/ { calls[fn] = calls[fn] " " substr($NF, 2, length($NF) - 2) }

END {
	n = split(threads, own, "\n")
	for (f in have) if (f ~ /^gen__app_/) {
		t = ""
		for (i = 1; i <= n; i++)
			if (index(f, "gen__app_" own[i] "_") == 1 && length(own[i]) > length(t)) t = own[i]
		if (t != "") { of[f] = t; handlers[t]++ }
	}
	for (i = 1; i <= n; i++) {
		a = "__app_" own[i] "_start__"; b = "__app_" own[i] "_end__"
		if (!handlers[own[i]] || !(a in at) || !(b in at) || !ram) {
			print "check_app_reach: " elf ": no handler or no memory found for thread " own[i] > "/dev/stderr"
			exit 2
		}
	}
	for (f in of) {
		first = at["__app_" of[f] "_start__"]; last = at["__app_" of[f] "_end__"]
		split("", way); way[f] = f
		split("", todo); todo[1] = f; n = 1
		for (i = 1; i <= n; i++) {
			g = todo[i]
			k = split(refs[g], w, " ")
			next_calls = calls[g]
			for (j = 1; j <= k; j++) {
				a = w[j] + 0
				# a function, whose address has bit 0 set
				if ((a - 1) in start) next_calls = next_calls " " start[a - 1]
				# not its end either: the next global lies there
				if (a >= first && a < last) continue
				for (r = 1; r <= ram; r++) if (a >= lo[r] && a < hi[r]) {
					found = found "\n  " named(a) ": " way[g]
				}
			}
			k = split(next_calls, c, " ")
			# not into a panic, which writes the runtime state: it ends in the crash record either way. Nor
			# behind the system call, where the platform goes on with its privileges
			for (j = 1; j <= k; j++) if ((c[j] in have) && !(c[j] in way) && c[j] != "v_panic" && c[j] != "app_sys") {
				way[c[j]] = way[g] " -> " c[j]
				todo[++n] = c[j]
			}
		}
	}
	if (found != "") {
		print "check_app_reach: " elf ": these run without privileges and reach RAM outside the memory" > "/dev/stderr"
		print "of their thread (what, and the calls that lead to it). V keeps a const in RAM when it is a" > "/dev/stderr"
		print "string, an enum value or computed: use numbers, or a match in a function." found > "/dev/stderr"
		exit 1
	}
}' "$tmp/nm" "$tmp/code"
