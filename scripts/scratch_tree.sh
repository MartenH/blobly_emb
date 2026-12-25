#!/usr/bin/env bash
# scratch_tree.sh DIR — a copy of the tracked tree as it stands in the working tree (edits, new files; a
# deleted one skipped) in DIR, with the third-party sources by link. What a check builds there cannot
# touch the checkout.
set -euo pipefail
dir="$(cd "$1" && pwd)"
repo="$(cd "$(dirname "$0")/.." && pwd)"
[ -d "$repo/third_party/threadx" ] || { echo "$(basename "$0"): run 'make deps' first" >&2; exit 2; }
(cd "$repo" && git ls-files -z --cached --others --exclude-standard --deduplicate \
	| while IFS= read -r -d '' f; do
		case "$f" in third_party/*) continue ;; esac
		if [ -f "$f" ] || [ -L "$f" ]; then printf '%s\0' "$f"; fi
	done | xargs -0 cp --parents -t "$dir")
ln -s "$repo/third_party" "$dir/third_party"
