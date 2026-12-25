#!/bin/bash
# lint_vinit.sh <generated.c> — the _vinit gate for freestanding images.
#
# V compiles a __global's struct-field DEFAULTS into _vinit(), which a
# -freestanding image NEVER CALLS: every such default silently reads 0 on
# target while host builds see the real value. Four bench casualties so far
# (a $d const, Prog.seed, Link.n_bs_us, Journal.pending_erase). This gate
# fails the build if _vinit gives a global anything but zero: a number, `true`,
# a string, an enum's value that is not 0. The fix is always the same: drop the
# field default and set the value in an explicit init path both worlds run.
#
# Passed over: what V's own builtin sets up for itself, the arrays behind a
# module's `const` (tables the generator reads, not the image), and an FB's
# field defaults, which its thread's entry sets (tools/loom2v gen_app.v,
# app_init_line). A scalar global (`g_n = 42`) V initialises in the object
# itself, so it never comes here. Known limit: an array of structs, whose
# defaults V drops on every target.
#
# A file without a _vinit, or with one of another form than below, is refused
# and not passed: when V3 began to write the function another way, this gate went
# on passing every image without reading any. scripts/lint_vinit_test.sh pins each
# shape, on samples and on what the V at hand writes.
set -u
f="$1"
[ -r "$f" ] || { echo "lint_vinit: cannot read $f" >&2; exit 2; }
bad=$(awk '
# the enumerators, which _vinit names: `x = 3,` in the enum, or a #define where it has a type
!on && /^\t[A-Za-z_0-9]+ = -?[0-9]+,?$/ { v = $3; sub(/,/, "", v); value[$1] = v; next }
/^#define [A-Za-z_0-9]+ \(\([A-Za-z_0-9]+\)\(-?[0-9]+\)\)$/ { v = $3; gsub(/.*\)\(|\)/, "", v); value[$2] = v; next }
/^void _vinit\(\) \{$/ { on = 1; seen = 1; next }
!on { next }
/^\}/ { on = 0; next }
/^\t(builtin__|closure__|g_autostr_|as_cast_type_indexes|map_empty_data|g_panic_state|gen__g_appmem_)/ { next }
/^\tmemmove\(g_autostr_|^\t(builtin_init|closure__closure_init)\(\);$|= new_array_from_c_array\(/ { next }
{
	line = $0
	what = $1
	if (sub(/^\tmemmove\(/, "", line)) {
		what = line; sub(/, .*/, "", what)
		sub(/^[^,]*, /, "", line); sub(/, sizeof\(.*/, "", line)
	} else sub(/^\t[^=]* = /, "", line)
	said = line
	# leave the values: no casts, no field names, no temporary of a compound literal
	gsub(/\([A-Za-z_][A-Za-z_0-9]*\**(\[[0-9]+\])?\)/, " ", line)
	gsub(/\.[A-Za-z_][A-Za-z_0-9]* = /, " ", line)
	gsub(/[A-Za-z_0-9]+ _t[0-9]+ =|_t[0-9]+;/, " ", line)
	gsub(/[^A-Za-z_0-9.]+/, " ", line)
	n = split(line, w, " ")
	for (i = 1; i <= n; i++) {
		x = (w[i] in value) ? value[w[i]] : w[i]
		if (x ~ /^(V_NULL|false|0x0+|-?0*\.?0*)$/) continue
		print "  " what " = " substr(said, 1, 100)
		break
	}
}
END { if (!seen) print "none" }' "$f")
if [ "$bad" = none ]; then
	echo "lint_vinit: no _vinit in $f: is it the C that V generates, in the form this gate reads?" >&2
	exit 2
fi
if [ -n "$bad" ]; then
	echo "lint_vinit: $f: __global initializers live in _vinit, which freestanding NEVER runs —" >&2
	echo "these non-zero field defaults read 0 on target (drop the default; set it in an init fn):" >&2
	printf '%s\n' "$bad" >&2
	exit 1
fi
exit 0
