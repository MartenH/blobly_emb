#!/usr/bin/env bash
# stlink_release.sh [serial]: leave an STM32H7 board as a power cycle would, with no debugger on it.
#
# st-flash and OpenOCD leave DHCSR.C_DEBUGEN set, so the board's next crash stops at a breakpoint
# instead of restarting it; `st-flash --connect-under-reset` also arms DEMCR's vector catches, so the
# next reset by software (ECUReset, a crash, the bootloader) halts at the reset vector and the node is
# gone. Neither bit falls with a system reset (docs/lifecycle.md "With a debugger attached"). st-flash
# cannot clear them; OpenOCD can, through the memory ports alone: attached to a core it would set them.
# Port 0 is the only core or the CM7, port 3 an H755's CM4.
set -u
serial=${1:-}
command -v openocd >/dev/null 2>&1 || {
	echo "stlink_release: no openocd: power-cycle the board, or its next software reset may halt it" >&2; exit 0; }
free() { echo "$1 mww 0xE000EDFC 0x01000000; $1 mww 0xE000EDF0 0xA05F0000; echo \"$1 free [$1 read_memory 0xE000EDF0 32 1]\""; }
out=$(timeout 30 openocd -f interface/stlink-dap.cfg -c "transport select dapdirect_swd" \
	${serial:+-c "adapter serial $serial"} \
	-c "gdb_port disabled; tcl_port disabled; telnet_port disabled; adapter speed 1800" \
	-c "swd newdap h7 cpu -irlen 4 -expected-id 0x6ba02477; dap create h7.dap -chain-position h7.cpu" \
	-c "target create core0 mem_ap -dap h7.dap -ap-num 0; target create core1 mem_ap -dap h7.dap -ap-num 3 -defer-examine" \
	-c init -c "$(free core0)" -c "catch {core1 arp_examine; $(free core1)}" -c shutdown 2>&1)
grep -q '^core0 free' <<<"$out" || { echo "$out" >&2; echo "stlink_release: FAILED: power-cycle the board" >&2; exit 1; }
