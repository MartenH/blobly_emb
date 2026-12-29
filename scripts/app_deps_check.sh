#!/usr/bin/env bash
# app_deps_check.sh — an image is remade when anything it was built from changes, whichever
# compiler read it:
#   - V: the C a target image transpiles (its app.c, a bootloader's boot.c) depends on every V
#     source compiled into it — V's own -dump-files (tools/tools.mk v_deps, scripts/vdeps.sh), never
#     a hand list of module directories, one that went stale the day a generated image started
#     importing driver/doipnet;
#   - C: what an image compiles C into (its ELF, an app.o, a bootloader's boot.elf, the objects of
#     its ThreadX/NetX/LVGL archives) depends on every header and textually included file its
#     sources read — the compiler's own -MM -MP (tools/tools.mk c_build, c_object), never a hand
#     list of headers, one that missed bootmap.h's flash addresses (#375) — and on how the compiler
#     is run, every flag and source (tools/tools.mk c_sign, #382).
# The checks:
#   - every transpile rule is the shape tools/tools.mk documents: its entry point and generation
#     stamp, its record's v_unrecorded, nothing hand-listed — and the Makefile includes tools.mk
#     before it (a macro used before its definition expands to nothing, silently);
#   - every rule whose recipe runs $(CC) runs it through c_build (an image's ELF, an app.o, a
#     boot.elf) or c_object (an archive's objects, $(BUILD)/tx/, $(BUILD)/nx/, $(BUILD)/lvgl/),
#     and every one that runs $(AR) through c_archive, signing $(AR_CMD),
#     with its c_unrecorded, its c_sign of the very variable the recipe runs, its records included
#     and no header named by hand;
#   - per image built, the target has its record; without the record it is out of date; touching
#     a repo module it compiles in (driver/doipnet where it imports it), a header it includes
#     (the board's bootmap.h where it reads one, and the forced board.h), or the rule that records
#     it, leaves it out of date; so does another flag (MCU, and DEBUG=1 where the Makefile has
#     one), and so does a change of whitespace inside a quoted argument (a signature is compared as
#     written, never stripped), while the unchanged command leaves it up to date — each asked of
#     make, apps and bootloaders alike, and of one object of each archive, which another record
#     filter (tools/tools.mk c_unpinned) leaves stale too; and each archive is stale on another ar
#     command or another c_archive, its objects held old (and the objects current on another
#     c_archive); each generated C is stale on a V define that differs only in its whitespace.
# Run after the cross builds (the CI cross job does); exits 1 on a stale dependency.
set -uo pipefail
cd "$(dirname "$0")/.."
fail=0
# c_archive as tools/tools.mk defines it, with one more (harmless) step: another archive rule.
# A recipe macro's what-if is an --eval override, never a command-line assignment: make exports
# a command-line variable, and GNU make 4.4 expands an exported one for every $(shell ...), outside
# any rule, where c_signed's $(error) stops make before it can answer (#439). An --eval variable is
# not exported by any make, so the question asked does not hang on tools.mk's unexport list.
other_archive='--eval=override c_archive=$(call c_signed,$(1))$(1) $@ $(filter-out %.sig,$^) && :'
tmpf=$(mktemp) || exit 1
tref=$(mktemp) || exit 1
# A question holds the generated makefile old (-o): make remakes an included makefile even under -q,
# so a question that made tools/tools.mk newer rebuilt the generators and regenerated the image to
# answer it (~15 s), and only the target's own record and signature are asked about here.
HOLD="-o gen/.stamp"
# The questions ask how tools/tools.mk's rules behave, and every image is made by the same rules:
# each kind of target is asked of the first image that has one (DEPS_ALL=1: of every image). Every
# image's records are still checked to exist, and every Makefile's rules for their shape, above.
declare -A asked
first() {
	[ "${DEPS_ALL:-}" = 1 ] && return 0
	[ -z "${asked[$1]:-}" ] || return 1
	asked[$1]=1
}
# A what-if with another flag rewrites the signatures make reads (tools/tools.mk c_sign writes one
# whenever it differs), and writing the old text back would make it NEWER than what it signs: keep
# them, with their times, and put them back after asking — on any exit too, so an interrupted run
# leaves no signature of a command nobody built.
kept=
sigs_keep() {
	kept=$1
	find "$1/build" -name '*.sig' -exec cp -p {} {}.keep \;
}
sigs_back() {
	[ -n "$kept" ] || return 0
	# a signature the what-if created has nothing to go back to
	find "$kept/build" -name '*.sig' | while read -r f; do [ -f "$f.keep" ] || rm -f "$f"; done
	find "$kept/build" -name '*.sig.keep' | while read -r k; do mv -f "$k" "${k%.keep}"; done
	kept=
}
trap 'sigs_back; rm -f "$tmpf" "$tref"' EXIT
# settle <dir> <target>: the target current again once what a probe changed is put back — rebuilt
# only if it is not, since under V3 each rebuild is a transpile of a whole image
settle() {
	make -C "$1" -q $HOLD "$2" >/dev/null 2>&1 || make -C "$1" "$2" >/dev/null 2>&1 \
		|| { echo "app_deps_check: $1/$2 rebuild failed"; fail=1; }
}
# touch_asks <dir> <target> <file>: <file> made newer leaves <target> out of date; the file's time
# is then put back, which leaves make where it was
touch_asks() {
	local d=$1 t=$2 f=$3
	touch -r "$f" "$tref"
	touch "$f"
	if make -C "$d" -q $HOLD "$t" >/dev/null 2>&1; then
		echo "app_deps_check: touching $f leaves $d/$t up to date — a dependency is missing"
		fail=1
	fi
	touch -r "$tref" "$f"
	settle "$d" "$t"
}
# make's answer for <dir> <target> with the extra make arguments: stale, current, or (reported) none
ask() {
	local d=$1 t=$2; shift 2
	make -C "$d" -q $HOLD "$@" "$t" >/dev/null 2>&1
	case $? in
		1) echo stale ;;
		0) echo current ;;
		*) echo none; echo "app_deps_check: make could not answer for $d/$t ($*)" >&2 ;;
	esac
}
# out of date / up to date, each false when make could not answer (ask reports that, and fails)
stale() { local a; a=$(ask "$@"); [ "$a" = none ] && fail=1; [ "$a" = stale ]; }
current() { local a; a=$(ask "$@"); [ "$a" = none ] && fail=1; [ "$a" = current ]; }
# A signature is compared as written (tools/tools.mk tool_signed): <one> on the command, signed and
# dated back as if <dir> <target> had been built with it, leaves the target current, and <two> — the
# same but for the whitespace inside a string literal — leaves it out of date (a stripped signature
# read the two as one). <vars> carry the value onto the command; <sig> is the target's signature.
# Asked inside a sigs_keep window.
quoted_ws() {
	local d=$1 t=$2 sig=$3 one=$4 two=$5 vars=$6; shift 6
	local a1=() a2=() v
	for v in $vars; do a1+=("$v=$one"); a2+=("$v=$two"); done
	ask "$d" "$t" "$@" "${a1[@]}" >/dev/null
	[ -f "$sig.keep" ] || { echo "app_deps_check: $d/$t has no signature $sig to date back"; fail=1; return; }
	touch -r "$sig.keep" "$sig"
	current "$d" "$t" "$@" "${a1[@]}" || { echo "app_deps_check: $d/$t is not up to date with its signature dated back to it"; fail=1; }
	stale "$d" "$t" "$@" "${a2[@]}" || { echo "app_deps_check: $d/$t ignores a change of whitespace inside a quoted argument"; fail=1; }
}
# another flag leaves <dir> <target> out of date: MCU (MCU_SAT on a satellite image; on every compile
# line), DEBUG=1 where the Makefile reads one, and a string-literal define that differs only in its
# whitespace (quoted_ws, <sig> the target's signature); the signatures are restored after, and the
# target is current again. Asked of a target just built, before any -W what-if: one of tools.mk
# remakes the generators, and with them the generated headers the target reads.
flags_check() {
	local d=$1 t=$2 sig=$3; shift 3
	sigs_keep "$d"
	stale "$d" "$t" "$@" MCU=-DAPP_DEPS_CHECK MCU_SAT=-DAPP_DEPS_CHECK || { echo "app_deps_check: $d/$t ignores a change of compile flags (MCU), or make could not say"; fail=1; }
	if grep -qF 'ifeq ($(DEBUG),1)' "$d/Makefile"; then
		stale "$d" "$t" "$@" DEBUG=1 || { echo "app_deps_check: $d/$t ignores DEBUG=1, or make could not say"; fail=1; }
	fi
	quoted_ws "$d" "$t" "$sig" '-DAPP_DEPS_CHECK="\"a b\""' '-DAPP_DEPS_CHECK="\"a  b\""' "MCU MCU_SAT" "$@"
	sigs_back
	current "$d" "$t" "$@" || { echo "app_deps_check: $d/$t is not up to date with its signatures restored"; fail=1; }
}
# a transpile rule — the C file V writes — not in the documented shape
if grep -nE '^\$\((BUILD|BOOT_DIR)\)/[a-z0-9_]+\.c:' examples/*/Makefile examples/*/nodes/*/Makefile boot/boot.mk \
	| grep -vE ':\$\(BUILD\)/([a-z0-9_]+)\.c: (\$\(SYSDIR\)/|[a-z0-9_]+/)?main\.v( gen/(\.stamp|loom_gen\.v))? \$\(call v_unrecorded,\$\(BUILD\)/\1\.c\) \$\(call v_sign,\$\(BUILD\)/\1\.c,\$\(TRANSPILE_FLAGS\)\) \| \$\(BUILD\)$' \
	| grep -vE '^boot/boot\.mk:[0-9]+:\$\(BOOT_DIR\)/boot\.c: \$\(call v_unrecorded,\$\(BOOT_DIR\)/boot\.c\) \$\(call v_sign,\$\(BOOT_DIR\)/boot\.c,\$\(BOOT_TRANSPILE_FLAGS\)\) \| \$\(BOOT_DIR\)$'; then
	echo "app_deps_check: a transpile rule (above) is not the tools/tools.mk shape — v_unrecorded, v_sign, no hand-listed sources"
	fail=1
fi
for mk in examples/*/Makefile examples/*/nodes/*/Makefile; do
	rs=$(grep -nE '^\$\(BUILD\)/[a-z0-9_]+\.c:.*v_unrecorded' "$mk" | cut -d: -f1)
	[ -n "$rs" ] || continue
	r=${rs%%$'\n'*}
	i=$(grep -nF 'include $(REPO)/tools/tools.mk' "$mk" | head -1 | cut -d: -f1)
	if [ -z "$i" ] || [ "$i" -gt "$r" ]; then
		echo "app_deps_check: $mk uses tools/tools.mk's macros without including it first"
		fail=1
	fi
	# V runs with the flags the signature records, nothing beside them: each transpile rule of the file
	for r in $rs; do
		if ! sed -n "$((r + 1))p" "$mk" | grep -qE '^	cd \$\(REPO\) && \$\(V\) \$\(TRANSPILE_FLAGS\) \$\(call v_dump,\$@\) -o '; then
			echo "app_deps_check: $mk:$r: the transpile does not run V with exactly \$(TRANSPILE_FLAGS)"
			fail=1
		fi
	done
done
for mk in examples/*/Makefile examples/*/nodes/*/Makefile; do
	grep -q 'v_deps' "$mk" || continue
	d=$(dirname "$mk")
	for c in "$d"/build/app.c "$d"/build/canfd.c "$d"/build/boot/boot.c; do
		[ -f "$c" ] || continue
		rel=${c#"$d"/}
		if ! first "$rel"; then
			[ -f "$c.d" ] || { echo "app_deps_check: $c built without its record ($c.d)"; fail=1; }
			continue
		fi
		make -C "$d" "$rel" >/dev/null 2>&1 || { echo "app_deps_check: $c does not build"; fail=1; continue; }
		[ -f "$c.d" ] || { echo "app_deps_check: $c built without its record ($c.d)"; fail=1; continue; }
		make -C "$d" -q $HOLD "$rel" >/dev/null 2>&1 || { echo "app_deps_check: $c out of date after a build"; fail=1; continue; }
		# without its record the C is not current, whatever its age
		rm -f "$c.d"
		if make -C "$d" -q $HOLD "$rel" >/dev/null 2>&1; then
			echo "app_deps_check: $c without its record reads as up to date"
			fail=1
		fi
		make -C "$d" "$rel" >/dev/null 2>&1 && [ -f "$c.d" ] || { echo "app_deps_check: $c did not rebuild its record"; fail=1; continue; }
		# how V runs is an input: another define leaves the C out of date (asking rewrites the
		# signature, which is put back after)
		sigs_keep "$d"
		if make -C "$d" -q $HOLD "$rel" LOOM_VDEFS="-d app_deps_check" VDBG="-d app_deps_check" BOOT_VDEFS="-d app_deps_check" >/dev/null 2>&1; then
			echo "app_deps_check: $c ignores a change of V flags"
			fail=1
		fi
		sigs_back
		settle "$d" "$rel"
		# and its signature is compared as written: a define's whitespace leaves the C out of date
		sigs_keep "$d"
		quoted_ws "$d" "$rel" "$c.sig" '-d app_deps_check="a b"' '-d app_deps_check="a  b"' "LOOM_VDEFS VDBG BOOT_VDEFS"
		sigs_back
		# a repo module it compiles in: the shared DoIP loop where it imports it, else the first one
		# (V3 lists a file by absolute path, older V relative to where it ran)
		src=$(grep -m1 'driver/doipnet/doipnet.v' "$c.files" || grep -m1 -E "^(\./|$PWD/)(comm|loom|driver|boot|bcrypto|nvm)/" "$c.files")
		[ -n "$src" ] || { echo "app_deps_check: $c compiles in no repo module?"; fail=1; continue; }
		touch_asks "$d" "$rel" "${src#./}"
		# and the rule that records the dependencies
		for rule in scripts/vdeps.sh tools/tools.mk; do
			touch_asks "$d" "$rel" "$rule"
		done
		echo "app_deps_check: $c ok (${src#./}, the rule, quoted whitespace)"
	done
done

# --- C: what the compiler read -----------------------------------------------------------------
cmks=$(grep -l arm-none-eabi examples/*/Makefile examples/*/nodes/*/Makefile)
for mk in $cmks boot/boot.mk boards/*/display.mk; do
	# Every rule, its logical line (continuations joined), where it starts, and its recipe lines.
	# A recipe that runs $(CC) runs it as $(call c_build,$(<VAR>)) — an image's ELF, an app.o, a
	# boot.elf, or any other target — or, for the objects of a pinned archive ($(BUILD)/tx/,
	# $(BUILD)/nx/, $(BUILD)/lvgl/ — the kernel, the network stack, the graphics library), as
	# $(call c_object,$(<VAR>)). Either way the rule signs that same variable
	# ($$(call c_sign,$$@,$$(<VAR>)), or the objects' $$(call c_sign,$(BUILD)/<dir>,$$(<VAR>))),
	# carries its c_unrecorded, includes its records, and names no header: the record carries
	# those. A recipe that runs $(AR) runs it as $(call c_archive,$(AR_CMD)), signed by
	# $$(call c_sign,$$@,$$(AR_CMD)). A rule with no recipe only adds a prerequisite to one defined elsewhere (boot/boot.mk
	# relinks the application when the layout its LINK flags are read from changes) and is not a
	# compile.
	awk -v mk="$mk" '
		function done_rule() {
			if (tgt == "" || !cc) return
			if (bare) { print mk ":" start ": " tgt " runs the C compiler or ar without tools/tools.mk c_build, c_object or c_archive — what it reads and how it runs go untracked"; return }
			p = substr(rule, index(rule, ":") + 1)
			if (p ~ /\.h([[:space:]]|\)|$)/) print mk ":" start ": " tgt " names a header by hand — the record carries it"
			# an order-only signature is never compared: it sits before the |
			if (index(p, " | ") && index(p, "c_sign,") > index(p, " | ")) print mk ":" start ": " tgt "'"'"'s c_sign is order-only (after the |) — a changed command would not remake it"
			if (how == "c_archive") {
				if (var != "AR_CMD") print mk ":" start ": " tgt " archives with $(" var "), not the one $(AR_CMD)"
				if (index(rule, "$$(call c_sign,$$@,$$(AR_CMD))") == 0) print mk ":" start ": " tgt " does not sign the command it runs: $$(call c_sign,$$@,$$(AR_CMD))"
				return
			}
			if (match(tgt, /^\$\(BUILD\)\/(tx|nx|lvgl)\/%\.o$/)) {
				dir = substr(tgt, 10, index(substr(tgt, 10), "/") - 1); arch = toupper(dir)
				if (how != "c_object") { print mk ":" start ": " tgt " is an archive object built without c_object"; return }
				if (index(rule, "$$(call c_unrecorded,$$@)") == 0) print mk ":" start ": " tgt " has no $$(call c_unrecorded,$$@)"
				if (index(rule, "$$(call c_sign,$(BUILD)/" dir ",$$(" var "))") == 0) print mk ":" start ": " tgt " does not sign the command it runs: $$(call c_sign,$(BUILD)/" dir ",$$(" var "))"
				recs[mk SUBSEP arch] = 1
				return
			}
			if (how != "c_build") { print mk ":" start ": " tgt " runs c_object, which compiles one archive object — an image is c_build"; return }
			if (index(rule, "$(call c_unrecorded," tgt ")") == 0) print mk ":" start ": " tgt " has no $(call c_unrecorded," tgt ")"
			if (index(rule, "$$(call c_sign,$$@,$$(" var "))") == 0) print mk ":" start ": " tgt " does not sign the command it runs: $$(call c_sign,$$@,$$(" var "))"
			need[mk SUBSEP tgt] = 1
		}
		{ if (cont) { line = line " " $0 } else { line = $0; start_l = NR } }
		{ cont = sub(/\\$/, "", line); if (cont) next }
		# every compiler call in a recipe goes through c_build or c_object, after the recipe
		# prefixes (@ + -), and runs one variable — the one its rule signs
		substr(line, 1, 1) == "\t" {
			if (line ~ /\$\((CC|AR)\)/) { cc = 1; bare = 1 }
			if (match(line, /^\t[@+-]*\$\(call c_(build|object|archive),\$\([A-Za-z_][A-Za-z0-9_]*\)\)$/)) {
				cc = 1; how = line; sub(/^\t[@+-]*\$\(call /, "", how); sub(/,.*$/, "", how)
				var = line; sub(/^.*,\$\(/, "", var); sub(/\)\)$/, "", var)
			} else if (line ~ /c_(build|object|archive)/) { cc = 1; bare = 1 }
			next
		}
		# blank and comment lines may sit among the recipe lines of a rule
		line ~ /^[[:space:]]*(#.*)?$/ { next }
		{ done_rule(); tgt = ""; cc = 0; bare = 0; how = ""; var = "" }
		line ~ /^-include / { f = substr(line, 10); sub(/\.d$/, "", f); inc[mk SUBSEP f] = 1 }
		line ~ /^-include \$\(call c_records,\$\([A-Z]+_OBJ\)\)$/ { an = line; sub(/^.*\$\(call c_records,\$\(/, "", an); sub(/_OBJ\)\)$/, "", an); recinc[mk SUBSEP an] = 1 }
		line ~ /^[^#=:[:space:]][^=:]*:([^=]|$)/ {
			tgt = line; sub(/:.*/, "", tgt); rule = line; start = start_l
			# a recipe on the rule line itself, after a semicolon
			if (index(rule, ";") && substr(rule, index(rule, ";")) ~ /\$\(CC\)/) { cc = 1; bare = 1 }
		}
		END {
			done_rule()
			for (k in need) { split(k, a, SUBSEP); if (!(k in inc)) print mk ": " a[2] "'"'"'s record (" a[2] ".d) is never included" }
			for (k in recs) { split(k, a, SUBSEP); if (!(k in recinc)) print mk ": the " tolower(a[2]) " objects'"'"' records are never included: -include $(call c_records,$(" a[2] "_OBJ))" }
		}' "$mk"
	r=$(grep -nE '^[^#]*c_unrecorded' "$mk" | head -1 | cut -d: -f1)
	[ -n "$r" ] || continue
	i=$(grep -nE '^include \$\(REPO\)/tools/tools.mk' "$mk" | head -1 | cut -d: -f1)
	# boot/boot.mk and a board's display.mk are included by a Makefile that included tools.mk
	if [ "$mk" != boot/boot.mk ] && [[ $mk != boards/*/display.mk ]] && { [ -z "$i" ] || [ "$i" -gt "$r" ]; }; then
		echo "$mk uses c_unrecorded without including tools/tools.mk first"
	fi
done >"$tmpf"
if [ -s "$tmpf" ]; then
	sed 's/^/app_deps_check: /' "$tmpf"
	fail=1
fi
for mk in $cmks; do
	d=$(dirname "$mk")
	boot=0
	grep -qE '^[[:space:]]*\[boot\][[:space:]]*(#.*)?$' "$d/ecu.toml" 2>/dev/null && boot=1
	# One object of each archive the image links (tools/tools.mk c_object), before the targets
	# below rebuild the archive it lands in: recorded, current, stale without its record, and
	# stale on an edit to the forced board.h or on another flag.
	for a in tx nx lvgl; do
		[ -d "$d/build/$a" ] || continue
		o=$(cd "$d" && find "build/$a" -name '*.o' | sort | head -1)
		[ -n "$o" ] || continue
		if ! first "$a"; then
			[ -f "$d/$o.d" ] || { echo "app_deps_check: $d/$o built without its record"; fail=1; }
			continue
		fi
		make -C "$d" "$o" >/dev/null 2>&1 || { echo "app_deps_check: $d/$o does not build"; fail=1; continue; }
		[ -f "$d/$o.d" ] || { echo "app_deps_check: $d/$o built without its record"; fail=1; continue; }
		current "$d" "$o" || { echo "app_deps_check: $d/$o out of date after a build"; fail=1; continue; }
		rm -f "$d/$o.d"
		stale "$d" "$o" || { echo "app_deps_check: $d/$o without its record reads as up to date"; fail=1; }
		make -C "$d" "$o" >/dev/null 2>&1 && [ -f "$d/$o.d" ] || { echo "app_deps_check: $d/$o did not rebuild its record"; fail=1; continue; }
		bh=$(grep -m1 -E '(^|/)board\.h:$' "$d/$o.d" | sed 's/:$//')
		[ -n "$bh" ] || { echo "app_deps_check: $d/$o's record does not name the forced board.h"; fail=1; continue; }
		flags_check "$d" "$o" "$d/build/$a.sig"
		# how c_object records it is part of its signature: another record filter leaves it stale
		sigs_keep "$d"
		stale "$d" "$o" '--eval=override c_unpinned=cat' || { echo "app_deps_check: $d/$o ignores a change to how its record is written (c_unpinned)"; fail=1; }
		sigs_back
		stale "$d" "$o" -W "$bh" || { echo "app_deps_check: an edit to $bh leaves $d/$o up to date"; fail=1; }
		# and the archive is made by a signed command too (tools/tools.mk c_archive) — the ar command
		# and c_archive's own text, asked with its objects held old (-o), so only its OWN signature
		# answers
		if [ -f "$d/build/$a.a" ]; then
			make -C "$d" "build/$a.a" >/dev/null 2>&1 || { echo "app_deps_check: $d/build/$a.a does not build"; fail=1; continue; }
			objs=()
			while read -r f; do objs+=(-o "$f"); done < <(cd "$d" && find "build/$a" -name '*.o')
			sigs_keep "$d"
			stale "$d" "build/$a.a" "${objs[@]}" 'AR_CMD=$(AR) -rcs' || { echo "app_deps_check: $d/build/$a.a ignores a change of its ar command"; fail=1; }
			stale "$d" "build/$a.a" "${objs[@]}" "$other_archive" || { echo "app_deps_check: $d/build/$a.a ignores a change of c_archive"; fail=1; }
			# which signs the archive alone: its objects are not compiled by it
			current "$d" "$o" "$other_archive" || { echo "app_deps_check: a change of c_archive leaves $d/$o out of date"; fail=1; }
			sigs_back
			current "$d" "build/$a.a" || { echo "app_deps_check: $d/build/$a.a is not up to date with its signatures restored"; fail=1; }
		fi
		echo "app_deps_check: $d/$o ok (board.h, the flags, quoted whitespace, the record filter, the archive command, c_archive)"
	done
	for t in "$d"/build/*.elf "$d"/build/app.o "$d"/build/boot/boot.elf; do
		[ -f "$t" ] || continue
		rel=${t#"$d"/}
		k=$rel
		case $rel in build/boot/*) ;; *.elf) k=elf ;; esac
		if ! first "$k:$boot"; then
			[ -f "$t.d" ] || { echo "app_deps_check: $t built without its record ($t.d)"; fail=1; }
			continue
		fi
		make -C "$d" "$rel" >/dev/null 2>&1 || { echo "app_deps_check: $t does not build"; fail=1; continue; }
		[ -f "$t.d" ] || { echo "app_deps_check: $t built without its record ($t.d)"; fail=1; continue; }
		make -C "$d" -q $HOLD "$rel" >/dev/null 2>&1 || { echo "app_deps_check: $t out of date after a build"; fail=1; continue; }
		# without its record the target is not current, whatever its age
		rm -f "$t.d"
		if make -C "$d" -q $HOLD "$rel" >/dev/null 2>&1; then
			echo "app_deps_check: $t without its record reads as up to date"
			fail=1
		fi
		make -C "$d" "$rel" >/dev/null 2>&1 && [ -f "$t.d" ] || { echo "app_deps_check: $t did not rebuild its record"; fail=1; continue; }
		# The board's flash map where the image reads it (a [boot] node's app and bootloader must),
		# the board.h forced into every translation unit, and the rule that wrote the record — each
		# asked with make's what-if (-W, nothing touched) and the target's generated C and objects
		# held old (-o), so only the target's OWN record can make it stale. The spelling is the
		# record's: make matches a file by its name.
		bm=$(grep -m1 -E '(^|/)bootmap\.h:$' "$t.d" | sed 's/:$//')
		bh=$(grep -m1 -E '(^|/)board\.h:$' "$t.d" | sed 's/:$//')
		rule=$(grep -m1 -oE '[^ ]*/tools/tools\.mk$' "$t.d")
		if [ -z "$bm" ] && [ "$boot" = 1 ] && [ "$rel" != build/app.o ]; then
			echo "app_deps_check: $t is a [boot] node's image and its record does not name bootmap.h"
			fail=1
		fi
		[ -n "$bh" ] || { echo "app_deps_check: $t's record does not name the forced board.h"; fail=1; continue; }
		[ -n "$rule" ] || { echo "app_deps_check: $t's record does not name tools/tools.mk"; fail=1; continue; }
		old=()
		for o in build/app.o build/app.c build/canfd.c build/boot/boot.c; do
			[ "$o" != "$rel" ] && [ -f "$d/$o" ] && old+=(-o "$o")
		done
		# how the compiler is run (tools/tools.mk c_sign): another flag leaves it stale, the
		# same command current — with what it links held old, so only its OWN signature answers
		held=("${old[@]}")
		for a in build/tx.a build/nx.a build/lvgl.a; do
			[ -f "$d/$a" ] && held+=(-o "$a")
		done
		flags_check "$d" "$rel" "$t.sig" "${held[@]}"
		for h in $bm $bh $rule; do
			make -C "$d" -q $HOLD "${old[@]}" -W "$h" "$rel" >/dev/null 2>&1
			case $? in
				1) ;;
				0) echo "app_deps_check: an edit to $h leaves $t up to date — a dependency is missing"; fail=1 ;;
				*) echo "app_deps_check: make could not answer for $t with $h edited"; fail=1 ;;
			esac
		done
		echo "app_deps_check: $t ok (${bm:+$(basename "$bm"), }$(basename "$bh"), the rule, the flags, quoted whitespace)"
	done
done
exit $fail
