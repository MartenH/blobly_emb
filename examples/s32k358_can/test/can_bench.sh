#!/bin/sh
# examples/s32k358_can's bus checks through blobly_net (can_check.lua); with --busoff also the two
# that ask for CANH to be shorted to CANL by hand (BLOB_S32K358_SHORT, which the script reads). Needs the image running
# (../bench_test.sh --flash), J15 wired to a CAN adapter blobly_net opens and terminated, the
# adapter named by BLOB_S32K358_CAN (an interface without a rate: cansub:e5a16adf/3, vcan0, ...),
# and blobly_net beside this repo (or BLOBLY_NET). Exit 2 (SKIP) when either is missing, 1 when a
# check failed.
set -e
here=$(cd "$(dirname "$0")" && pwd)
if [ "${1:-}" = "--busoff" ]; then
	BLOB_S32K358_SHORT=1
	export BLOB_S32K358_SHORT
fi
if [ -z "${BLOB_S32K358_CAN:-}" ]; then
	echo "SKIP: BLOB_S32K358_CAN not set (the interface J15 is wired to, e.g. cansub:e5a16adf/3)"
	exit 2
fi
net=${BLOBLY_NET:-$here/../../../../blobly_net}
. "$here/../../../scripts/blobly_net_check.sh"
require_blobly_net "$net" || exit 2
cd "$net"
exec v -enable-globals run cmd/script/run.v --interface "CAN=$BLOB_S32K358_CAN" "$here/can_check.lua"
