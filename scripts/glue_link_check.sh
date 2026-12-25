#!/usr/bin/env bash
# glue_link_check.sh — cross-link a MULTI-THREAD GATEWAY: system_full's sysnode (three FDCAN
# buses, routes, DoIP) with a second app thread carrying an FB of its own. No committed image has
# that shape, and it is the one that once could not link: the glue with the multi-bus Rx had no
# per-thread load cells and the glue with the load cells had no multi-bus Rx (#359). The host
# test (tools/loom2v/threadx_makefiles_test.v) pins that boards/common/comm_glue.c defines every
# symbol the generator can declare; this proves one such image actually links.
#
# And a second one: h755_threadx with EVENT QUEUES (docs/communication.md "Queued signals"), one from
# CAN through the comm thread and one between two app threads. No committed target image has one yet,
# so this is what holds the generated queue code to the image rules: it links, and no heap is reachable.
# The same image then gets a SERVICE (docs/service-threads.md) that a queue wakes, and then two services
# with buffer pools.
#
# Builds a scratch copy of the tracked tree, so the checkout is never touched. Needs the ARM
# toolchain and `make deps` (third_party/), as the cross job has.
#
#   scripts/glue_link_check.sh
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
[ -d "$repo/third_party/threadx" ] || { echo "glue_link_check: run 'make deps' first" >&2; exit 2; }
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

node="$tmp/examples/system_full/nodes/sysnode"
# a second app thread in the gateway partition ...
awk '{ print } /^  name = "gw_main"$/ { print ""; print "  [[partition.thread]]"; print "  name = \"gw_aux\"" }' \
	"$node/ecu.toml" > "$node/ecu.toml.new"
mv "$node/ecu.toml.new" "$node/ecu.toml"
grep -q 'name = "gw_aux"' "$node/ecu.toml" || { echo "glue_link_check: sysnode's ecu.toml changed shape" >&2; exit 1; }
# ... with an FB on it (appended LAST: sysnode's ecu.toml keeps its partition and FBs at the end)
cat >> "$node/ecu.toml" <<'EOF'

[[fb]]
name   = "GwTick"
thread = "gw_aux"

  [[fb.handler]]
  name      = "on_100ms"
  period_ms = 100 # trailing comment terminates the nested block (vlang/v#27684)
EOF
cat > "$node/app/gw_tick.v" <<'EOF'
module app

import ports

pub struct GwTick {
pub mut:
	n u32
}

pub fn (mut fb GwTick) on_100ms(inp ports.GwTickIn, mut out ports.GwTickOut) {
	fb.n++
}
EOF

make -C "$node" all
grep -q 'g_sched_gw_aux' "$node/gen/loom_gen.v" || { echo "glue_link_check: the variant did not generate two app threads" >&2; exit 1; }
grep -q 'comm_rx_irq_enable_idx' "$node/gen/loom_gen.v" || { echo "glue_link_check: the variant is not a gateway" >&2; exit 1; }
echo "glue_link_check: a multi-thread gateway links"

node="$tmp/examples/h755_threadx"
sed -i 's/^BO_ 512 WorkloadFrame/BO_ 292 EventFrame: 8 Tester\n SG_ KeyEvent : 8|12@1+ (1,0) [0|4095] "" SUT\n\n&/' "$node/bus.dbc"
cat >> "$node/ecu.toml" <<'EOF'

[[signal]]
name   = "KeyEvent"
fields = { key = "u16" }
from   = "can0"
to     = "app"
queue  = 8

[[signal]]
name   = "KeyStep"
fields = { key = "u16", at = "u64" }
from   = "app"
to     = "app"
queue  = 16

[[fb]]
name   = "KeyPad"
thread = "ctrl_slow"

  [[fb.handler]]
  name   = "on_key_event_received"
  on     = "KeyEvent"
  reads  = ["KeyEvent"]
  writes = ["KeyStep"]

[[fb]]
name   = "KeyCount"
thread = "load_fast"

  [[fb.handler]]
  name  = "on_key_step_received"
  on    = "KeyStep"
  reads = ["KeyStep"] # trailing comment terminates the nested block (vlang/v#27684)
EOF
cat > "$node/app/keys.v" <<'EOF'
module app

import ports
import sig

pub struct KeyPad {}

pub fn (mut fb KeyPad) on_key_event_received(inp ports.KeyPadKeyEventIn, mut out ports.KeyPadKeyEventOut) {
	out.key_step.send(sig.KeyStep{ key: inp.key_event.key })
	out.key_step.send(sig.KeyStep{ key: inp.key_event.key, at: inp.key_event_lost })
}

pub struct KeyCount {
pub mut:
	n    u32
	last sig.KeyStep
}

pub fn (mut fb KeyCount) on_key_step_received(inp ports.KeyCountKeyStepIn, mut _ ports.KeyCountKeyStepOut) {
	fb.n++
	fb.last = inp.key_step
}
EOF
# the example's own frames need no DBC codec, so its Makefile generates none; EventFrame's layout does
make -C "$tmp" bin/.tool-dbc2cfg
(cd "$tmp" && bin/.tool-dbc2cfg examples/h755_threadx/bus.dbc examples/h755_threadx/gen/dbc_gen.v)
make -C "$node" all
[ "$(grep -c 'evq.push(' "$node/gen/loom_gen.v")" = 2 ] || { echo "glue_link_check: the queues' two senders were not generated" >&2; exit 1; }
"$repo/scripts/check_no_heap.sh" "$node/build/h755_threadx.elf"
echo "glue_link_check: an image with event queues links, and allocates nothing"

# ... and a service below its FB threads, woken by an FB's events and heard by another
awk '{ print }
	/^ *name *= "ctrl_slow"/ { hit = 1 }
	hit && /^ *priority/ { print "\n  [[partition.thread]]\n  name     = \"pack\"\n  priority = 14"; hit = 0 }' \
	"$node/ecu.toml" > "$node/ecu.toml.new"
mv "$node/ecu.toml.new" "$node/ecu.toml"
grep -q 'name     = "pack"' "$node/ecu.toml" || { echo "glue_link_check: h755_threadx's ecu.toml changed shape" >&2; exit 1; }
cat >> "$node/ecu.toml" <<'EOF'

[[signal]]
name   = "PackStart"
fields = { n = "u32" }
from   = "app"
to     = "app"
queue  = 4

[[signal]]
name   = "PackState"
fields = { done = "u32" }
from   = "app"
to     = "app"

[[fb]]
name   = "PackOrder"
thread = "load_fast"

  [[fb.handler]]
  name      = "on_100ms"
  period_ms = 100
  reads     = ["PackState"]
  writes    = ["PackStart"] # trailing comment terminates the nested block (vlang/v#27684)

[[service]]
name    = "Packer"
thread  = "pack"
wait_ms = 50
stack   = 2048
reads   = ["PackStart"]
writes  = ["PackState"]
EOF
cat > "$node/app/packer.v" <<'EOF'
module app

import ports
import sig

pub struct PackOrder {}

pub fn (mut fb PackOrder) on_100ms(inp ports.PackOrderIn, mut out ports.PackOrderOut) {
	out.pack_start.send(sig.PackStart{ n: inp.pack_state.done })
}

pub struct Packer {
pub mut:
	done u32
}

pub fn (mut s Packer) on_wake(inp ports.PackerIn, mut out ports.PackerOut) {
	if inp.pack_start_new {
		s.done++
	}
	out.pack_state.done = s.done
}
EOF
make -C "$node" all
grep -q 'C.service_wait(0' "$node/gen/loom_gen.v" || { echo "glue_link_check: the service was not generated" >&2; exit 1; }
"$repo/scripts/check_no_heap.sh" "$node/build/h755_threadx.elf"
echo "glue_link_check: an image with a service links, and allocates nothing"

# ... and buffer pools: one between two services of this image, one the other core's platform code
# fills in the shared window. load_mid becomes the second service's thread (an image has four).
sed -i -e '/name  *= "load_mid"/,/priority/ s/= 12/= 15/' -e 's/^thread    = "load_mid"/thread    = "load_fast"/' \
	-e '/^name     = "xfer"/,/^consumer/ s/^consumer = "app"/consumer = "load_mid"/' "$node/ecu.toml"
grep -q '^consumer = "load_mid"' "$node/ecu.toml" || { echo "glue_link_check: h755_threadx's ecu.toml changed shape" >&2; exit 1; }
cat >> "$node/ecu.toml" <<'EOF'

[[service]]
name    = "Sender"
thread  = "load_mid"
wait_ms = 50

[[bulk]]
name     = "log"
producer = "pack"
consumer = "load_mid"
bufsz    = 512
nbuf     = 2 # trailing comment terminates the nested block (vlang/v#27684)
EOF
cat > "$node/app/packer.v" <<'EOF'
module app

import ports
import sig

pub struct PackOrder {}

pub fn (mut fb PackOrder) on_100ms(inp ports.PackOrderIn, mut out ports.PackOrderOut) {
	out.pack_start.send(sig.PackStart{ n: inp.pack_state.done })
}

pub struct Packer {
pub mut:
	done  u32
	block [512]u8
}

pub fn (mut s Packer) on_wake(inp ports.PackerIn, mut out ports.PackerOut, mut io ports.PackerPools) {
	if inp.pack_start_new && io.log.loan() {
		io.log.write(0, &s.block[0], 512)
		io.log.publish(512)
		s.done++
	}
	out.pack_state.done = s.done
}

pub struct Sender {
pub mut:
	n     u32
	block [512]u8
}

pub fn (mut s Sender) on_wake(_ ports.SenderIn, mut _ ports.SenderOut, mut io ports.SenderPools) {
	for io.log.take() {
		io.log.read(0, &s.block[0], io.log.len())
		io.log.release()
		s.n++
	}
	for io.xfer.take() {
		io.xfer.read(0, &s.block[0], io.xfer.len())
		io.xfer.release()
		s.n++
	}
}
EOF
make -C "$node" all
grep -q 'bulk.retract(bulk_xfer_ptr())' "$node/gen/loom_gen.v" || { echo "glue_link_check: the shared pool outlives a reset" >&2; exit 1; }
grep -q 'st.pools_sender.xfer.attach(bulk_xfer_ptr(), unsafe { nil }, 0)' "$node/gen/loom_gen.v" || { echo "glue_link_check: the shared pool's end was not generated" >&2; exit 1; }
if grep -q 'xcore_bulk_consume' "$node/gen/loom_gen.v"; then echo "glue_link_check: the comm thread still drains a service's pool" >&2; exit 1; fi
# the pools' arena in the image: as large as the generator asked for, and on a cache line
arena=$(arm-none-eabi-nm -S "$node/build/h755_threadx.elf" | awk '$4 == "g_bulk" {print $1, $2}')
want=$(sed -nE 's/.*-d bulk_bytes=([0-9]+).*/\1/p' "$node/gen/loom_build.mk")
[ -n "$arena" ] && [ -n "$want" ] || { echo "glue_link_check: no arena for the pools ('$arena', '$want')" >&2; exit 1; }
[ $((16#${arena#* })) = "$want" ] && [ $((16#${arena% *} % 32)) = 0 ] || { echo "glue_link_check: the pools' arena is '$arena', not $want bytes on 32" >&2; exit 1; }
"$repo/scripts/check_no_heap.sh" "$node/build/h755_threadx.elf"
echo "glue_link_check: an image with buffer pools links, and allocates nothing"
