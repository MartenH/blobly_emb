#!/usr/bin/env bash
# app_threads_check.sh — four threads with application code of their own, run on the simulated board.
#
# Application code runs without privileges and reaches its own thread's memory (docs/memory-protection.md
# "The call"). With two such threads the processor has to exchange one's memory for the other's whenever
# one interrupts the other inside a handler, and a service of a buffer pool also asks the platform for its
# end. No committed board image does either: every node that runs its handlers so has one thread of them.
# This puts the two FBs and the two services of scripts/app_threads/ in the place of system_full's
# zone_a's, builds that for boards/sim_m7, and check.py runs it in QEMU.
#
# Builds a scratch copy of the tracked tree, so the checkout is never touched. Needs the ARM toolchain,
# QEMU (qemu-system-arm) and `make deps` (third_party/), as the cross job has.
#
#   scripts/app_threads_check.sh
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
[ -d "$repo/third_party/threadx" ] || { echo "app_threads_check: run 'make deps' first" >&2; exit 2; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# the tracked tree as it stands in the working tree (edits, new files; a deleted one skipped),
# plus the third-party sources by link
(cd "$repo" && git ls-files -z --cached --others --exclude-standard --deduplicate \
	| while IFS= read -r -d '' f; do
		case "$f" in third_party/*) continue ;; esac
		if [ -f "$f" ] || [ -L "$f" ]; then printf '%s\0' "$f"; fi
	done | xargs -0 cp --parents -t "$tmp")
ln -s "$repo/third_party" "$tmp/third_party"

node="$tmp/examples/system_full/nodes/zone_a"
rm -r "$node/app"
mkdir "$node/app"
cp "$repo/scripts/app_threads/app.v" "$node/app/"
cp "$repo/scripts/app_threads/ecu.toml" "$node/ecu.toml"
make -C "$node" BOARD=sim_m7 BUILD=build/sim all image
[ "$(grep -c 'C\.app_bind(&' "$node/gen/loom_gen.v")" = 4 ] \
	|| { echo "app_threads_check: not four threads whose handlers run without privileges" >&2; exit 1; }
"$repo/scripts/app_threads/check.py" "$node/build/sim"
