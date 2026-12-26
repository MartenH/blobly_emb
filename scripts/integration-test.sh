#!/usr/bin/env bash
# Integration test for a blobly example: run its built app on a (v)CAN bus and
# drive/assert it with blobly_net (which knows the DBC): the Lua suites with its headless
# runner, the Python ones with its Python package and pytest.
#
#   scripts/integration-test.sh examples/overspeed
#
# BLOBLY_NET names the blobly_net checkout; without it, the pinned one `make deps-blobly-net` fetches.
#
# The example must provide test/vcan.yml (blobly_net project pointing at $IFACE,
# no simulation — the app IS the ECU) and one or more test/*.lua or test/test_*.py.
# A Lua script that declares its own project (`-- @project <file>` in its leading comment — e.g. one
# where blobly_net simulates a peer ECU) runs against that project, in an invocation of its own.
# A Python suite starts the app itself (its conftest.py), so it runs before the one that the Lua suites
# share. Its Python is the one `make deps-blobly-py` makes, or what PYTHON names.
set -euo pipefail

EX="${1:?usage: integration-test.sh <example-dir>}"
EX="$(cd "$EX" && pwd)"
IFACE="${IFACE:-vcan0}"
PYTHON="${PYTHON:-$(cd "$(dirname "$0")/.." && pwd)/third_party/blobly-py/bin/python}"
status=0
BLOBLY_NET="${BLOBLY_NET:-$(cd "$(dirname "$0")/.." && pwd)/third_party/blobly_net}"

[ -x "$EX/bin/app" ] || { echo "build the example first (make all in $EX)"; exit 1; }
ip link show "$IFACE" >/dev/null 2>&1 || { echo "bring up $IFACE: sudo make vcan"; exit 1; }

compgen -G "$EX/test/*.lua" >/dev/null || compgen -G "$EX/test/test_*.py" >/dev/null || {
    echo "no test/*.lua and no test/test_*.py in $EX"; exit 1; }
if compgen -G "$EX/test/test_*.py" >/dev/null; then
    if "$PYTHON" -c 'import blobly, pytest'; then
        (cd "$EX" && "$PYTHON" -B -m pytest test) || status=1
    else
        echo "the Python suites did not run: make deps-blobly-py, or set PYTHON"; status=1
    fi
fi
compgen -G "$EX/test/*.lua" >/dev/null || exit $status

. "$(dirname "$0")/blobly_net_check.sh"
require_blobly_net "$BLOBLY_NET" || exit 1
# The suites stamp and check E2E with blobly_net's AUTOSAR Profile 1 helpers (e2e.p01_protect,
# MartenH/blobly_net#374): an older checkout fails every E2E test with a nil global, which reads as
# a firmware regression. Say what it is instead.
grep -q 'function e2e.p01_protect' "$BLOBLY_NET/blobly/script/prelude.v" 2>/dev/null || {
    echo "BLOBLY_NET=$BLOBLY_NET predates blobly_net#374 (e2e.p01_protect): update it"; exit 1; }
# A suite that authenticates with 0x29 (diag:authenticate) needs blobly_net's ACR client: an older
# checkout fails it with a nil method, which reads as a firmware regression.
if grep -lq ':authenticate(' "$EX"/test/*.lua 2>/dev/null; then
    grep -q 'function self:authenticate' "$BLOBLY_NET/blobly/script/prelude.v" 2>/dev/null || {
        echo "BLOBLY_NET=$BLOBLY_NET has no diag:authenticate (0x29): update blobly_net"; exit 1; }
fi

# Run the example ECU in the background; always clean it up.
"$EX/bin/app" "$IFACE" >/dev/null 2>&1 &
app=$!
trap 'kill $app 2>/dev/null || true' EXIT
sleep 0.6

# blobly_net drives + asserts; its runner exits non-zero if any test fails.
cd "$EX"
# Which scripts declare their own project: the RUNNER's rule (blobly_net
# blobly/script/project_decl.v, declaration_in), mirrored — the leading comment is every line
# up to the first non-blank line that is not a `--` comment; a declaration is a comment line
# whose text after its dashes starts with @project. One awk pass, so no pipe to lose a match to.
declares_project() {
    awk '{ t = $0; gsub(/^[ \t]+|[ \t]+$/, "", t)
           if (t == "") next
           if (substr(t, 1, 2) != "--") exit
           sub(/^-+[ \t]*/, "", t)
           if (t ~ /^@project/) { found = 1; exit } }
         END { exit !found }' "$1"
}
# Built once: `v run` compiles the runner on every call, and each declared script is a call.
runner="$(mktemp -d)/run"
trap 'kill $app 2>/dev/null || true; rm -rf "$(dirname "$runner")"' EXIT
v -enable-globals -o "$runner" "$BLOBLY_NET/cmd/script/run.v"
plain=() declared=()
for t in test/*.lua; do
    if declares_project "$t"; then declared+=("$t"); else plain+=("$t"); fi
done
if [ ${#plain[@]} -gt 0 ]; then "$runner" --project test/vcan.yml "${plain[@]}" || status=1; fi
for t in "${declared[@]}"; do "$runner" "$t" || status=1; done
exit $status
