#!/bin/sh
# examples/s32k358_app's bus checks through blobly_net: the CpuLoad cadence (cpuload.lua), then the
# trace tool (blobly_net's cmd/trace_dump, the Trace Chart's headless twin) asking op_ident and
# dumping the ring. Needs the image running (../bench_test.sh --flash, which leaves the ring frozen by
# the overrun trigger), J15 wired to a CAN adapter blobly_net opens and terminated, the adapter named
# by BLOB_S32K358_CAN (an interface without a rate: cansub:e5a16adf/3, can0, ...), and blobly_net
# beside this repo (or BLOBLY_NET). Exit 2 (SKIP) when either is missing, 1 for every other way the
# run did not pass: a check failed, or a tool refused it (the runner's own exit 2, a bad interface or
# a project that does not load, is no missing bench).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
if [ -z "${BLOB_S32K358_CAN:-}" ]; then
	echo "SKIP: BLOB_S32K358_CAN not set (the interface J15 is wired to, e.g. cansub:e5a16adf/3)"
	exit 2
fi
net=${BLOBLY_NET:-$here/../../../../blobly_net}
. "$here/../../../scripts/blobly_net_check.sh"
require_blobly_net "$net" || exit 2
man=$here/../gen/trace-manifest.csv
[ -f "$man" ] || { echo "FAIL: $man missing — build the image first (make -C examples/s32k358_app)"; exit 1; }
cd "$net"

rc=0
v -enable-globals run cmd/script/run.v --interface "CAN=$BLOB_S32K358_CAN" "$here/cpuload.lua" || rc=$?
[ $rc = 0 ] || { echo "FAIL: blobly_net's runner exited $rc (1 a test failed, 2 it refused the run, 3 a script error, 4 a timeout)"; exit 1; }

# The trace tool on the same bus. trace_dump opens a bare address, so a CANsub channel is given the
# image's rate (the row's: s32k358_app.blobnet); a SocketCAN link's rate is the link's (ip link).
# trace_dump prints a verdict per step and exits 0 whatever it found, so its words are the result.
case $BLOB_S32K358_CAN in
cansub:*) iface=$BLOB_S32K358_CAN@500000 ;;
*) iface=$BLOB_S32K358_CAN ;;
esac
# built first, so the compiler's notices stay out of the words read below
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
v -enable-globals -o "$tmp/trace_dump" cmd/trace_dump/dump.v >"$tmp/build.log" 2>&1 || {
	tail -n 20 "$tmp/build.log"
	echo "FAIL: cmd/trace_dump did not build"
	exit 1
}
out=$("$tmp/trace_dump" "$iface" 0 "$man" 2>&1) || {
	printf '%s\n' "$out"
	echo "FAIL: cmd/trace_dump exited non-zero"
	exit 1
}
printf '%s\n' "$out"
rc=0
printf '%s\n' "$out" | grep -q '^manifest matches the image ' \
	&& echo "  ok: op_ident answered with this build's manifest identity" \
	|| { echo "  FAIL: op_ident did not answer with gen/trace-manifest.csv's identity"; rc=1; }
n=$(printf '%s\n' "$out" | sed -n 's/^total timeline records: \([0-9]*\)$/\1/p')
[ "${n:-0}" -gt 0 ] && echo "  ok: the dump read $n record(s)" \
	|| { echo "  FAIL: the dump read no records"; rc=1; }
printf '%s\n' "$out" | grep -q 'OVERRAN (trigger)' \
	&& echo "  ok: the dump carries the overrun trigger's record" \
	|| { echo "  FAIL: no record in the dump carries flag_overran"; rc=1; }
printf '%s\n' "$out" | grep -q '^(!) ' \
	&& { echo "  FAIL: the dump contradicts the manifest (the (!) lines above)"; rc=1; } || :
[ $rc = 0 ] && echo "PASS: s32k358_app on the bus — CpuLoad once a second, the trace tool read op_ident and a dump" \
	|| echo "FAILED"
exit $rc
