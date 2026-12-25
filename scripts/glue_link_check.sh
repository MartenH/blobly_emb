#!/usr/bin/env bash
# glue_link_check.sh — cross-link a MULTI-THREAD GATEWAY: system_full's sysnode (three FDCAN
# buses, routes, DoIP) with a second app thread carrying an FB of its own. No committed image has
# that shape, and it is the one that once could not link: the glue with the multi-bus Rx had no
# per-thread load cells and the glue with the load cells had no multi-bus Rx (#359). The host
# test (tools/loom2v/threadx_makefiles_test.v) pins that boards/common/comm_glue.c defines every
# symbol the generator can declare; this proves one such image actually links.
#
# Then h755_threadx and its satellite, each with signals between two of its threads (gen_xthread.v),
# which no committed node has either: a word two threads read, a wide one, and LoadCmd, persisted
# and now read on another thread than its writer's. Both images must link and reach no heap.
#
# The owner also packs and unpacks what no committed board image does (gen_tx.v, gen_rx.v): a frame of
# several signals — Motorola, signed, scaled, a float — sent on a change with E2E and SecOC, and one
# received with several signals.
#
# Last the same owner with EVENT QUEUES (docs/communication.md "Queued signals"), one from
# CAN through the comm thread and one between two app threads. No committed target image has one yet,
# so this is what holds the generated queue code to the image rules: it links, and no heap is reachable.
# The same image then gets a SERVICE (docs/service-threads.md) that a queue wakes, and then two services
# with buffer pools.
#
# And the S32K358's two images with a pool CM7_2 fills and a service on CM7_0 empties: no committed
# image there has one, and its doorbell (boards/s32k358frdm/doorbell.c) is linked nowhere else.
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

# --- signals between two threads ---
node="$tmp/examples/h755_threadx"
sat="$tmp/examples/h755_m4_app"
cat >> "$node/ecu.toml" <<'EOF'

[[signal]]
name   = "XWord"
fields = { v = "u16", ok = "bool" }

[[signal]]
name   = "XWide"
fields = { a = "f64", b = "u8" }

[[signal]]
name   = "XSat"
fields = { a = "u32", b = "u32", c = "u32" }

[[fb]]
name   = "XWriter"
thread = "load_fast"

  [[fb.handler]]
  name      = "on_10ms"
  period_ms = 10
  writes    = ["XWord", "XWide"]

[[fb]]
name   = "XMid"
thread = "load_mid"

  [[fb.handler]]
  name      = "on_20ms"
  period_ms = 20
  reads     = ["XWord", "XWide", "LoadCmd"]

[[fb]]
name   = "XSlow"
thread = "ctrl_slow"

  [[fb.handler]]
  name      = "on_100ms"
  period_ms = 100
  reads     = ["XWord", "XWide"]

[[fb]]
name   = "XSatW"
thread = "m4_app"

  [[fb.handler]]
  name      = "on_10ms"
  period_ms = 10
  writes    = ["XSat"]

[[fb]]
name   = "XSatR"
thread = "m4_stress"

  [[fb.handler]]
  name      = "on_10ms"
  period_ms = 10
  reads     = ["XSat"]

[[signal]]
name   = "PackPress"
fields = { kpa = "f32" }
from   = "app"
to     = "can0"

[[signal]]
name   = "PackTemp"
fields = { c = "i16" }
from   = "app"
to     = "can0"

[[signal]]
name   = "PackOn"
fields = { on = "bool" }
from   = "app"
to     = "can0"

[[signal]]
name   = "InPress"
fields = { kpa = "f32" }
from   = "can0"
to     = "app"

[[signal]]
name   = "InGear"
fields = { g = "u8" }
from   = "can0"
to     = "app"

[[frame]]
name  = "PackFrame"
bus   = "can0"
tx    = { mode = "event", min_delay_ms = 20 }
e2e   = { data_id = 0x2C, crc_pos = 4, counter_pos = 5 }
secoc = { key = "00 01 02 03 04 05 06 07 08 09 0a 0b 0c 0d 0e 0f", data_id = 0x2C, fresh_pos = 6, mac_pos = 7, mac_len = 1 }

[[fb]]
name   = "Pack"
thread = "load_fast"

  [[fb.handler]]
  name      = "on_20ms"
  period_ms = 20
  reads     = ["InPress", "InGear"]
  writes    = ["PackPress", "PackTemp", "PackOn"] # trailing comment terminates the nested block (vlang/v#27684)
EOF
cat >> "$node/bus.dbc" <<'EOF'

BO_ 768 PackFrame: 8 SUT
 SG_ PackPress : 7|12@0+ (0.1,0) [0|400] "kPa" Tester
 SG_ PackTemp : 16|9@1- (0.5,0) [-40|120] "C" Tester
 SG_ PackOn : 25|1@1+ (1,0) [0|1] "" Tester

BO_ 769 InFrame: 4 Tester
 SG_ InPress : 7|12@0+ (0.1,0) [0|400] "kPa" SUT
 SG_ InGear : 16|3@1+ (1,0) [0|7] "" SUT
EOF
cat > "$node/app/pack.v" <<'EOF'
module app

import ports

pub struct Pack {
pub mut:
	n u32
}

pub fn (mut fb Pack) on_20ms(inp ports.PackIn, mut out ports.PackOut) {
	fb.n++
	out.pack_press.kpa = inp.in_press.kpa + 0.5
	out.pack_temp.c = i16(fb.n % 100)
	out.pack_on.on = inp.in_gear.g > 1
}
EOF
cat > "$node/app/xthread.v" <<'EOF'
module app

import ports

pub struct XWriter {
pub mut:
	n u16
}

pub fn (mut fb XWriter) on_10ms(inp ports.XWriterIn, mut out ports.XWriterOut) {
	fb.n++
	out.x_word.v = fb.n
	out.x_word.ok = true
	out.x_wide.a = f64(fb.n)
	out.x_wide.b = u8(fb.n)
}

pub struct XMid {
pub mut:
	sum u32
}

pub fn (mut fb XMid) on_20ms(inp ports.XMidIn, mut out ports.XMidOut) {
	fb.sum += u32(inp.x_word.v) + u32(inp.x_wide.b) + inp.load_cmd.iters
}

pub struct XSlow {
pub mut:
	sum u32
}

pub fn (mut fb XSlow) on_100ms(inp ports.XSlowIn, mut out ports.XSlowOut) {
	fb.sum += u32(inp.x_word.v) + u32(inp.x_wide.b)
}

pub struct XSatW {
pub mut:
	n u32
}

pub fn (mut fb XSatW) on_10ms(inp ports.XSatWIn, mut out ports.XSatWOut) {
	fb.n++
	out.x_sat.a = fb.n
	out.x_sat.b = fb.n
	out.x_sat.c = fb.n
}

pub struct XSatR {
pub mut:
	sum u32
}

pub fn (mut fb XSatR) on_10ms(inp ports.XSatRIn, mut out ports.XSatROut) {
	fb.sum += inp.x_sat.a + inp.x_sat.b + inp.x_sat.c
}
EOF
make -C "$node" all
make -C "$sat" all
# LoadCmd and XWord, a cell each; XWide one per reader thread; the two floats, whole
grep -q 'IOCB_N 6 ' "$node/gen/ioc_cells.h" || {
	echo "glue_link_check: the owner's cells are not the six expected" >&2
	exit 1
}
grep -q 'IOCB_N 1 ' "$sat/gen/ioc_cells.h" || {
	echo "glue_link_check: the satellite's cell is missing" >&2
	exit 1
}
# the board packs with the DBC codec, in the frame's own function
for want in 'pack_frame_pack_press_set(mut fr.data' 'pack_frame_pack_temp_set(mut fr.data' \
	'in_frame_in_gear_raw(rx.data)' 'st.e2e_tx_pack_frame.' 'st.secoc_tx_pack_frame.'; do
	grep -qF "$want" "$node/gen/loom_gen.v" || { echo "glue_link_check: the owner lacks $want" >&2; exit 1; }
done
for elf in "$node/build/h755_threadx.elf" "$sat/build/h755_m4_app.elf"; do
	"$repo/scripts/check_no_heap.sh" "$elf"
	"$repo/scripts/check_exclusives.sh" --board h755zi "$elf" # its MCU has them
done
echo "glue_link_check: signals between two threads link on both cores"
echo "glue_link_check: a board packs and unpacks frames of several signals"

# --- event queues ---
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
make -C "$node" all
[ "$(grep -c 'evq.push(' "$node/gen/loom_gen.v")" = 2 ] || { echo "glue_link_check: the queues' two senders were not generated" >&2; exit 1; }
"$repo/scripts/check_no_heap.sh" "$node/build/h755_threadx.elf"
echo "glue_link_check: an image with event queues links, and allocates nothing"

# ... and queues between the two cores' images (tools/loom2v/gen_xqueue.v): a frame's event and an
# owner FB's to the satellite, a satellite FB's back, and one between the satellite's own threads
sed -i 's/^BO_ 512 WorkloadFrame/BO_ 293 KeyFrame: 8 Tester\n SG_ KeyFar : 8|12@1+ (1,0) [0|4095] "" SUT\n\n&/' "$node/bus.dbc"
cat >> "$node/ecu.toml" <<'EOF'

[[signal]]
name   = "KeyFar"
fields = { key = "u16" }
from   = "can0"
to     = "m4"
queue  = 8

[[signal]]
name   = "Order"
fields = { id = "u32", at = "u64" }
from   = "app"
to     = "m4"
queue  = 4

[[signal]]
name   = "Done"
fields = { id = "u32" }
from   = "m4"
to     = "app"
queue  = 6

[[signal]]
name   = "SatStep"
fields = { n = "u32" }
from   = "m4"
to     = "m4"
queue  = 5

[[fb]]
name   = "Orders"
thread = "load_fast"

  [[fb.handler]]
  name      = "on_100ms"
  period_ms = 100
  writes    = ["Order"]

  [[fb.handler]]
  name  = "on_done_received"
  on    = "Done"
  reads = ["Done"]

[[fb]]
name   = "Worker"
thread = "m4_app"

  [[fb.handler]]
  name   = "on_order_received"
  on     = "Order"
  reads  = ["Order"]
  writes = ["Done", "SatStep"]

  [[fb.handler]]
  name  = "on_key_far_received"
  on    = "KeyFar"
  reads = ["KeyFar"]

[[fb]]
name   = "SatCount"
thread = "m4_stress"

  [[fb.handler]]
  name  = "on_sat_step_received"
  on    = "SatStep"
  reads = ["SatStep"] # trailing comment terminates the nested block (vlang/v#27684)
EOF
cat > "$node/app/xqueues.v" <<'EOF'
module app

import ports
import sig

pub struct Orders {
pub mut:
	n    u32
	done u32
	lost u32
}

pub fn (mut fb Orders) on_100ms(_ ports.OrdersIn, mut out ports.OrdersOut) {
	fb.n++
	out.order.send(sig.Order{ id: fb.n })
}

pub fn (mut fb Orders) on_done_received(inp ports.OrdersDoneIn, mut _ ports.OrdersDoneOut) {
	fb.done = inp.done.id
	fb.lost = inp.done_lost
}

pub struct Worker {
pub mut:
	key u16
}

pub fn (mut fb Worker) on_order_received(inp ports.WorkerOrderIn, mut out ports.WorkerOrderOut) {
	out.done.send(sig.Done{ id: inp.order.id })
	out.sat_step.send(sig.SatStep{ n: inp.order.id })
}

pub fn (mut fb Worker) on_key_far_received(inp ports.WorkerKeyFarIn, mut _ ports.WorkerKeyFarOut) {
	fb.key = inp.key_far.key
}

pub struct SatCount {
pub mut:
	n u32
}

pub fn (mut fb SatCount) on_sat_step_received(inp ports.SatCountSatStepIn, mut _ ports.SatCountSatStepOut) {
	fb.n += inp.sat_step.n
}
EOF
make -C "$node" all
make -C "$sat" all
calls() { # calls <file> <function>: how often generated code calls it, its declaration aside
	grep -v '^fn C\.' "$1/gen/loom_gen.v" | grep -c "$2(" || true
}
got="$(calls "$node" C.xcore_oq_push) $(calls "$node" C.xcore_uq_pop) $(calls "$sat" C.xcore_oq_pop) $(calls "$sat" C.xcore_uq_push) $(calls "$sat" evq.push)"
[ "$got" = "2 1 2 1 1" ] || {
	echo "glue_link_check: the queues between the cores were not generated ($got)" >&2
	exit 1
}
for elf in "$node/build/h755_threadx.elf" "$sat/build/h755_m4_app.elf"; do
	"$repo/scripts/check_no_heap.sh" "$elf"
	"$repo/scripts/check_exclusives.sh" --board h755zi "$elf"
done
echo "glue_link_check: queues between the two cores link in both images"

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
# fills in the shared window. load_mid becomes the second service's thread (an image has four), its
# FBs moving to load_fast.
sed -i -e '/name  *= "load_mid"/,/priority/ s/= 12/= 15/' -e 's/^thread  *= "load_mid"/thread = "load_fast"/' \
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
grep -q 'C.service_wake(1) // Sender' "$node/gen/loom_gen.v" || { echo "glue_link_check: the other core's doorbell does not wake the pool's service" >&2; exit 1; }
grep -q 'st.pools_sender.xfer.attach(bulk_xfer_ptr(), u32(4), u32(256), unsafe { nil }, 0)' "$node/gen/loom_gen.v" || { echo "glue_link_check: the shared pool's end was not generated" >&2; exit 1; }
if grep -q 'xcore_bulk_consume' "$node/gen/loom_gen.v"; then echo "glue_link_check: the comm thread still drains a service's pool" >&2; exit 1; fi
# the pools' arena in the image: as large as the generator asked for, and on a cache line
arena=$(arm-none-eabi-nm -S "$node/build/h755_threadx.elf" | awk '$4 == "g_bulk" {print $1, $2}')
want=$(sed -nE 's/.*-d bulk_lines=([0-9]+).*/\1/p' "$node/gen/loom_build.mk")
[ -n "$arena" ] && [ -n "$want" ] || { echo "glue_link_check: no arena for the pools ('$arena', '$want')" >&2; exit 1; }
[ $((16#${arena#* })) = $((want * 32)) ] && [ $((16#${arena% *} % 32)) = 0 ] || { echo "glue_link_check: the pools' arena is '$arena', not $want lines of 32 bytes, on 32" >&2; exit 1; }
"$repo/scripts/check_no_heap.sh" "$node/build/h755_threadx.elf"
echo "glue_link_check: an image with buffer pools links, and allocates nothing"

# the S32K358: the same shape over its own doorbell
node="$tmp/examples/s32k358_threadx"
sat="$tmp/examples/s32k358_cm7_2_app"
awk '{ print }
	/^ *name *= "app_main"/ { hit = 1 }
	hit && /^ *priority/ { print "\n  [[partition.thread]]\n  name     = \"drain\"\n  priority = 14"; hit = 0 }' \
	"$node/ecu.toml" > "$node/ecu.toml.new"
mv "$node/ecu.toml.new" "$node/ecu.toml"
grep -q 'name     = "drain"' "$node/ecu.toml" || { echo "glue_link_check: s32k358_threadx's ecu.toml changed shape" >&2; exit 1; }
cat >> "$node/ecu.toml" <<'EOF'

[[service]]
name    = "Drain"
thread  = "drain"
wait_ms = 100

[[bulk]]
name     = "xfer"
producer = "sat"
consumer = "drain"
bufsz    = 256
nbuf     = 4 # trailing comment terminates the nested block (vlang/v#27684)
EOF
cat > "$node/app/drain.v" <<'EOF'
module app

import ports

pub struct Drain {
pub mut:
	n     u32
	block [256]u8
}

pub fn (mut s Drain) on_wake(_ ports.DrainIn, mut _ ports.DrainOut, mut io ports.DrainPools) {
	for io.xfer.take() {
		io.xfer.read(0, &s.block[0], io.xfer.len())
		io.xfer.release()
		s.n++
	}
}
EOF
cat > "$node/pool_ext.c" <<'EOF'
#include <stddef.h>
#include "xcore.h"
size_t xcore_bulk_base(void) { return (size_t)XCORE_BULK_ADDR; }
EOF
cat "$node/pool_ext.c" - > "$sat/pool_ext.c" <<'EOF'
#include "bulk.h"
#include "xcore_api.h"
void xcore_bulk_produce(void) {
	static int up;
	bulk_t *p = (bulk_t *)XCORE_BULK_ADDR;
	if (!up) {
		bulk_init(p, 4u, 256u);
		up = 1;
	}
	int i = bulk_loan(p, 4u);
	if (i >= 0) {
		bulk_publish(p, 4u, (uint32_t)i, 256u);
		xcore_doorbell_ring();
	}
}
EOF
for d in "$node" "$sat"; do
	sed -i '/^BSP *= /s/ = / = pool_ext.c /' "$d/Makefile"
	grep -q '^BSP *= pool_ext.c' "$d/Makefile" || { echo "glue_link_check: $d/Makefile changed shape" >&2; exit 1; }
done
make -C "$node" all
make -C "$sat" all
grep -q 'C.service_wake(0) // Drain' "$node/gen/loom_gen.v" || { echo "glue_link_check: the S32K358's doorbell does not wake the pool's service" >&2; exit 1; }
# the handler in the image is the doorbell's, not the weak stop of weak_irq.c
[ "$(arm-none-eabi-nm "$node/build/app.elf" | awk '$3 == "INT0_IRQHandler" { print $2 }')" = T ] || { echo "glue_link_check: the S32K358's doorbell interrupt is not in the image" >&2; exit 1; }
for elf in "$node/build/app.elf" "$sat/build/app.elf"; do
	"$repo/scripts/check_no_heap.sh" "$elf"
	"$repo/scripts/check_exclusives.sh" "$elf"
done
echo "glue_link_check: an S32K358 whose cores share a pool links, and allocates nothing"
