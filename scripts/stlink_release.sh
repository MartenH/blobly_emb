#!/usr/bin/env bash
# stlink_release.sh [serial [address...]]: leave an STM32H7 board as a power cycle would, with no debugger on it,
# and zero the words at the addresses.
#
# st-flash and OpenOCD leave DHCSR.C_DEBUGEN set, so the board's next crash stops at a breakpoint
# instead of restarting it; `st-flash --connect-under-reset` also arms DEMCR's vector catches, so the
# next reset by software (ECUReset, a crash, the bootloader) halts at the reset vector and the node is
# gone. Neither falls with a system reset (docs/lifecycle.md "With a debugger attached"). st-flash
# cannot clear them; OpenOCD can, through the memory ports alone: attached to a core it would set them.
# Port 0 is the only core or the CM7, port 3 an H755's CM4 (on a part without one it reads 0).
set -u
serial=${1:-}
zero=$([ $# -lt 2 ] || printf 'core0 mww %s 0; ' "${@:2}")
fail() { echo "stlink_release: $1: power-cycle the board, or its next crash or reset may halt it" >&2; exit 1; }
command -v openocd >/dev/null 2>&1 || fail "no openocd"
free() { echo "$1 mww 0xE000EDFC 0x01000000; $1 mww 0xE000EDF0 0xA05F0000; echo \"$1 [$1 read_memory 0xE000EDF0 32 1] [$1 read_memory 0xE000EDFC 32 1]\""; }
out=$(timeout 30 openocd -f interface/stlink-dap.cfg -c "transport select dapdirect_swd" \
	${serial:+-c "adapter serial $serial"} \
	-c "gdb_port disabled; tcl_port disabled; telnet_port disabled; adapter speed 1800" \
	-c "swd newdap h7 cpu -irlen 4 -expected-id 0x6ba02477; dap create h7.dap -chain-position h7.cpu" \
	-c "target create core0 mem_ap -dap h7.dap -ap-num 0; target create core1 mem_ap -dap h7.dap -ap-num 3" \
	-c init -c "$zero$(free core0)" -c "$(free core1)" -c shutdown 2>&1) || { echo "$out" >&2; fail "openocd failed"; }
for core in core0 core1; do
	read -r _ dhcsr demcr < <(grep "^$core 0x" <<<"$out") || { echo "$out" >&2; fail "$core did not answer"; }
	(( (dhcsr & 1) == 0 && (demcr & 0x7F1) == 0 )) || fail "$core keeps DHCSR $dhcsr, DEMCR $demcr"
done
