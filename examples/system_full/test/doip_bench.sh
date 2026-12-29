#!/bin/sh
# The h735_node DoIP bench (doip_h735_node.lua) as a verification check: needs the H735 running
# h735_node on the LAN, the CANsub on can_net, and blobly_net beside this repo (or BLOBLY_NET).
set -e
here=$(cd "$(dirname "$0")" && pwd)
net=${BLOBLY_NET:-$here/../../../../blobly_net}
. "$here/../../../scripts/blobly_net_check.sh"
require_blobly_net "$net" || exit 2
cd "$net"
exec v -enable-globals run cmd/script/run.v "$here/doip_h735_node.lua"
