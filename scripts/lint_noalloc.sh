#!/usr/bin/env bash
# Enforce the no-dynamic-allocation house style in the runtime layers (FBs,
# generated code, comms stack). Bans V's heap-backed constructs: `string`,
# `map[...]`, growable `[]T`. Fixed arrays like `[64]u8` are fine and stay.
#
# Scanned: comm/, loom/, and each example's runtime files (incl. the generated
# bus bridge in gen/, which stays no-alloc). Excluded: each example's main.v (the
# thin platform entry — init-time socket open / string ifname is OK) and *_test.v.
# Also the isolation rules the compiler does not know: who may import a driver, that the bootloader's services
# name no transport, and that application code has no state, no storage and no C of its own.
set -euo pipefail

dirs=("comm" "loom" "ecu" "boot" "nvm" "examples")
# string keyword | map literal/type | empty-bracket slice type []T
pattern='(\bstring\b|\bmap\[|\[\][A-Za-z_])'
fail=0

# Reviewed exceptions: files whose `string` uses are COMPILE-TIME LITERALS only —
# schema/registry metadata (endpoint names, command names/help) pointing at rodata,
# never concatenated, interpolated, or otherwise built at runtime. A V string literal
# is a {ptr,len} view of static data: no heap. Growable []T / map stay banned here too.
allow=("comm/com/endpoint.v" "comm/shell/shell.v" "comm/nm_can/module.v")

for d in "${dirs[@]}"; do
	[ -d "$d" ] || continue
	while IFS= read -r -d '' f; do
		skip=0
		for a in "${allow[@]}"; do [ "$f" = "$a" ] && skip=1; done
		[ "$skip" = "1" ] && continue
		if grep -nE "$pattern" "$f"; then
			echo "  ^ banned dynamic-allocation construct in $f"
			fail=1
		fi
	done < <(find "$d" -name '*.v' -not -name 'main.v' -not -name '*_test.v' -print0)
done

# Partition isolation: only the platform entry (main.v) and the generated COM bus
# bridge (gen/loom_gen.v) may touch a driver — both are the IO boundary. FBs /
# signals / other generated files must reach the bus only through signals. A test is in no image,
# and one may hold the far end of the node's bus (examples/service/events_e2e_test.v).
if grep -rnE '^\s*import\s+driver' examples/ --include='*.v' 2>/dev/null | grep -vE '/(main\.v|gen/loom_gen\.v|[A-Za-z0-9_]+_test\.v):'; then
	echo "  ^ only main.v or the generated bus bridge (gen/loom_gen.v) may import a driver"
	fail=1
fi

# The programming services know no transport: a binding hands them requests as bytes (docs/bootloader.md).
if sed 's://.*$::' boot/prog.v | grep -nE '^\s*import\s' | grep -vE 'import\s+(comm\.uds|bcrypto)\s*$'; then
	echo "  ^ boot/prog.v may import the diagnostic services and the cryptography only"
	fail=1
fi

# Application memory: what an FB writes is its own fields and the outputs it is handed, which the
# generator places in its thread's application memory (docs/memory-protection.md). A global, a static
# local or a C function of its own would be state or a call the generator knows nothing of.
while IFS= read -r -d '' f; do
	if sed 's://.*$::' "$f" | grep -nE '\b__global\b|\bstatic\b|\bC\.[A-Za-z_]'; then
		echo "  ^ application code may not declare a global or a static, or call C, in $f"
		fail=1
	fi
	# What outlives a reset is a signal that ecu.toml says is kept (docs/nvm.md): the storage and the generated
	# globals that hold it are not the application's to name.
	if sed 's://.*$::' "$f" | grep -nE '^\s*import\s+(nvm|boot)\b|(^|[^.A-Za-z0-9_])g_(nvm[a-z0-9_]*|fmem|param)\b'; then
		echo "  ^ application code reaches persistent data through its signals only, in $f"
		fail=1
	fi
done < <(find examples -path '*/app/*.v' -not -name '*_test.v' -print0)

if [ "$fail" -ne 0 ]; then
	echo "no-alloc lint FAILED"
	exit 1
fi
echo "no-alloc + isolation lint passed"
