#!/usr/bin/env bash
# The PC's end of a boards/linux node's Ethernet (docs/threadx-linux-port.md "Ethernet"): a TAP interface that you
# own, so the node needs no privileges, with an address on the node's network.
#
#   scripts/setup_tap.sh [interface] [address/prefix]     # tap0 10.77.0.1/24, examples/linux_eth's
#
# An address of "" gives none: for an interface that will be a port of a bridge.
set -euo pipefail

TAP="${1:-tap0}"
ADDR="${2-10.77.0.1/24}"
SUDO=sudo
[ "$(id -u)" != 0 ] || SUDO=

ip link show dev "$TAP" >/dev/null 2>&1 || $SUDO ip tuntap add dev "$TAP" mode tap user "$(id -un)"
[ -z "$ADDR" ] || $SUDO ip addr replace "$ADDR" dev "$TAP"
$SUDO ip link set up dev "$TAP"

echo "$TAP is up${ADDR:+, the PC is $ADDR on it}."
echo "  watch traffic:  sudo tcpdump -ni $TAP"
echo "  pull the cable: sudo ip link set $TAP down"
echo "  remove it:      sudo ip link del $TAP"
