#!/usr/bin/env bash
# glue_link_check.sh — cross-link what no committed board image has, in a scratch copy of the tree.
#
# First a MULTI-THREAD GATEWAY: system_full's sysnode (three FDCAN buses, routes, DoIP) with a second
# app thread carrying an FB of its own. It is the shape that once could not link: the glue with the
# multi-bus Rx had no per-thread load cells and the glue with the load cells had no multi-bus Rx
# (#359). The host test (tools/loom2v/threadx_makefiles_test.v) pins that boards/common/comm_glue.c
# defines every symbol the generator can declare; this proves one such image actually links. The new
# FB sends EVENTS to one on the first thread, so a queue links in a node with no service too.
#
# Then system_full's domain and its CM4 image, with two more CM7 threads and one more on the CM4:
#   - signals between two threads of one core, on both (gen_xthread.v): a word two threads read, a
#     wide one, and DriveMode, persisted and now read on another thread than its writer's;
#   - a frame of several signals — Motorola, signed, scaled, a float — sent on a change with E2E and
#     SecOC, and one received with several signals (gen_tx.v, gen_rx.v);
#   - EVENT QUEUES (docs/communication.md "Queued signals"), one from CAN through the comm thread and
#     one between two app threads;
#   - the same between the two cores' images (tools/loom2v/gen_xqueue.v): from CAN and from an FB to
#     the CM4, back to the CM7, and between the CM4's own two threads;
#   - IO POINTS of the CM7's read and written by the CM4 (docs/io.md);
#   - a second SERVICE (docs/service-threads.md) that a queue wakes, with a buffer pool to the first;
#   - a buffer pool between the cores that the owner's PLATFORM code drains on the comm thread
#     (docs/bulk-transport.md), beside the one a service holds.
# Both images must link, reach no heap and use the exclusives their MCU has.
#
# And the S32K358's two images with a pool CM7_2 fills and a service on CM7_0 empties: no committed
# image there has one, and its doorbell (boards/s32k358frdm/doorbell.c) is linked nowhere else. Then the
# same two with a CAN BUS on CM7_2 (docs/multi-image.md "A bus on the second core"), and with what the
# committed pair has as well, the chip's own protection between the cores
# (boards/s32k358frdm/xrdc.c), without which that bus is refused.
#
# Every image here has the watchdog (docs/watchdog.md): its judge and each board's hardware watchdog link, and
# in the second core's image the judge and what it feeds.
#
# Builds a scratch copy of the tracked tree, so the checkout is never touched. Needs the ARM
# toolchain and `make deps` (third_party/), as the cross job has.
#
#   scripts/glue_link_check.sh
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

"$repo/scripts/scratch_tree.sh" "$tmp"

watched() { # watched <elf> [watch_core]: its threads are judged, what stands behind the judge is fed, and it watches the second core
	for sym in watch_start watch_pass board_watchdog_start board_watchdog_feed "${@:2}"; do
		[ "$(arm-none-eabi-nm "$1" | awk -v s="$sym" '$3 == s { print $2 }')" = T ] || { echo "glue_link_check: $1 does not link $sym" >&2; exit 1; }
	done
}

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
  period_ms = 100
  writes    = ["GwStep"]

[[signal]]
name   = "GwStep"
fields = { n = "u32", at = "u64" }
queue  = 8

[[fb]]
name   = "GwCount"
thread = "gw_main"

  [[fb.handler]]
  name  = "on_gw_step_received"
  on    = "GwStep"
  reads = ["GwStep"] # trailing comment terminates the nested block (vlang/v#27684)
EOF
cat > "$node/app/gw_tick.v" <<'EOF'
module app

import ports
import sig

pub struct GwTick {
pub mut:
	n u32
}

pub fn (mut fb GwTick) on_100ms(_ ports.GwTickIn, mut out ports.GwTickOut) {
	fb.n++
	out.gw_step.send(sig.GwStep{ n: fb.n })
}

pub struct GwCount {
pub mut:
	last sig.GwStep
}

pub fn (mut fb GwCount) on_gw_step_received(inp ports.GwCountGwStepIn, mut _ ports.GwCountGwStepOut) {
	fb.last = inp.gw_step
}
EOF

make -j"$(nproc)" -C "$node" all
gen="$node/gen/loom_gen.v"
grep -q 'g_sched_gw_aux' "$gen" || { echo "glue_link_check: the variant did not generate two app threads" >&2; exit 1; }
grep -q 'comm_rx_irq_enable_idx' "$gen" || { echo "glue_link_check: the variant is not a gateway" >&2; exit 1; }
[ "$(grep -c 'evq.push(' "$gen")" = 1 ] || { echo "glue_link_check: the gateway's queue has no sender" >&2; exit 1; }
if grep -q 'C.service_wait(' "$gen"; then echo "glue_link_check: the gateway has a service, so no image has a queue without one" >&2; exit 1; fi
"$repo/scripts/check_no_heap.sh" "$node/build/sysnode.elf"
watched "$node/build/sysnode.elf"
echo "glue_link_check: a multi-thread gateway links, with a queue between its threads"

# --- two cores ---
sys="examples/system_full"
node="$tmp/$sys/nodes/domain"
sat="$tmp/$sys/nodes/domain_m4"
ecu="$tmp/$sys/gen-domain.toml"
dbc="$tmp/$sys/compute.dbc"
cells() { # cells <node dir>: the byte cells its image has
	if [ -f "$1/gen/ioc_cells.h" ]; then sed -nE 's/^#define IOCB_N ([0-9]+) .*/\1/p' "$1/gen/ioc_cells.h"; else echo 0; fi
}
make -C "$node" gen
if grep -q 'xcore_bulk_consume' "$node/gen/loom_gen.v"; then echo "glue_link_check: the comm thread drains a service's pool" >&2; exit 1; fi
own_cells=$(cells "$node") sat_cells=$(cells "$sat")
# What is added goes into the COMPLETE ecu.toml sysgen wrote (gen-domain.toml), generated again by
# hand: a dissolved node's own ecu.toml may state no bus signal and no [[frame]].
threads='$1 == "name" { hit = $0 ~ ("\"" after "\"") }
	{ print }
	hit && $1 == (after == "fast" ? "name" : "priority") {
		n = split(add, t, " ")
		for (i = 1; i <= n; i++) {
			split(t[i], kv, ":")
			print "\n  [[partition.thread]]\n  name     = \"" kv[1] "\"\n  priority = " kv[2]
		}
		hit = 0
	}'
awk -v after=fast -v add="mid:12 pack:18" "$threads" "$ecu" | awk -v after=model -v add="aux:12" "$threads" > "$ecu.new"
mv "$ecu.new" "$ecu"
for t in mid pack aux; do
	[ "$(grep -c "^  name     = \"$t\"$" "$ecu")" = 1 ] || { echo "glue_link_check: domain's ecu.toml changed shape (no thread $t)" >&2; exit 1; }
done
# A partition whose FB owns a [[fault]] has one thread (loom2v refuses more), so the CM4's fault goes.
fb="$node/app/dynamics.v"
awk '$0 == "[[fault]]" { skip = 1 } skip && $0 == "" { skip = 0 } !skip' "$ecu" > "$ecu.new"
mv "$ecu.new" "$ecu"
awk '/^\tout\.fault\./ { skip = 1 } !skip { print } skip && $0 == "\t}" { skip = 0 }' "$fb" > "$fb.new"
mv "$fb.new" "$fb"
if grep -q '^\[\[fault' "$ecu" || grep -q 'out\.fault' "$fb"; then echo "glue_link_check: domain's fault changed shape" >&2; exit 1; fi
cat >> "$ecu" <<'EOF'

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
thread = "fast"

  [[fb.handler]]
  name      = "on_10ms"
  period_ms = 10
  writes    = ["XWord", "XWide"]

[[fb]]
name   = "XMid"
thread = "mid"

  [[fb.handler]]
  name      = "on_20ms"
  period_ms = 20
  reads     = ["XWord", "XWide", "DriveMode"]

[[fb]]
name   = "XSatW"
thread = "model"

  [[fb.handler]]
  name      = "on_10ms"
  period_ms = 10
  writes    = ["XSat", "XLamp"]

[[fb]]
name   = "XSatR"
thread = "aux"

  [[fb.handler]]
  name      = "on_10ms"
  period_ms = 10
  reads     = ["XSat", "XBtn"]

[[io.gpio]]
name      = "XBtn"
pin       = "PC13"
period_ms = 10

[[io.gpio]]
name      = "XLamp"
pin       = "PB0"
period_ms = 10
init      = false

[[signal]]
name   = "XBtn"
fields = { on = "bool" }
from   = "io"
to     = "dynamics"

[[signal]]
name   = "XLamp"
fields = { on = "bool" }
from   = "dynamics"
to     = "io"

[[signal]]
name   = "PackPress"
fields = { kpa = "f32" }
from   = "powertrain"
to     = "can0"

[[signal]]
name   = "PackTemp"
fields = { c = "i16" }
from   = "powertrain"
to     = "can0"

[[signal]]
name   = "PackOn"
fields = { on = "bool" }
from   = "powertrain"
to     = "can0"

[[signal]]
name   = "InPress"
fields = { kpa = "f32" }
from   = "can0"
to     = "powertrain"

[[signal]]
name   = "InGear"
fields = { g = "u8" }
from   = "can0"
to     = "powertrain"

[[frame]]
name  = "PackFrame"
bus   = "can0"
tx    = { mode = "event", min_delay_ms = 20 }
e2e   = { data_id = 0x2C, crc_pos = 4, counter_pos = 5 }
secoc = { key = "00 01 02 03 04 05 06 07 08 09 0a 0b 0c 0d 0e 0f", data_id = 0x2C, fresh_pos = 6, mac_pos = 7, mac_len = 1 }

[[fb]]
name   = "Pack"
thread = "fast"

  [[fb.handler]]
  name      = "on_20ms"
  period_ms = 20
  reads     = ["InPress", "InGear"]
  writes    = ["PackPress", "PackTemp", "PackOn"]

[[signal]]
name   = "KeyEvent"
fields = { key = "u16" }
from   = "can0"
to     = "powertrain"
queue  = 8

[[signal]]
name   = "KeyStep"
fields = { key = "u16", at = "u64" }
queue  = 16

[[fb]]
name   = "KeyPad"
thread = "mid"

  [[fb.handler]]
  name   = "on_key_event_received"
  on     = "KeyEvent"
  reads  = ["KeyEvent"]
  writes = ["KeyStep"]

[[fb]]
name   = "KeyCount"
thread = "fast"

  [[fb.handler]]
  name  = "on_key_step_received"
  on    = "KeyStep"
  reads = ["KeyStep"]

[[signal]]
name   = "PackStart"
fields = { n = "u32" }
queue  = 4

[[signal]]
name   = "PackState"
fields = { done = "u32" }

[[fb]]
name   = "PackOrder"
thread = "fast"

  [[fb.handler]]
  name      = "on_100ms"
  period_ms = 100
  reads     = ["PackState"]
  writes    = ["PackStart"] # trailing comment terminates the nested block (vlang/v#27684)

[[service]]
name        = "Packer"
thread      = "pack"
wait_ms     = 50
deadline_ms = 1000
stack       = 2048
reads       = ["PackStart", "XWord", "XWide"]
writes      = ["PackState"]

[[bulk]]
name     = "log"
producer = "pack"
consumer = "detail"
bufsz    = 512
nbuf     = 2 # trailing comment terminates the nested block (vlang/v#27684)

[[bulk]]
name     = "raw"
producer = "dynamics"
consumer = "powertrain"
bufsz    = 64
nbuf     = 2 # trailing comment terminates the nested block (vlang/v#27684)

[[signal]]
name   = "KeyFar"
fields = { key = "u16" }
from   = "can0"
to     = "dynamics"
queue  = 8

[[signal]]
name   = "Order"
fields = { id = "u32", at = "u64", last = "bool" }
from   = "powertrain"
to     = "dynamics"
queue  = 4

[[signal]]
name   = "Done"
fields = { id = "u32" }
from   = "dynamics"
to     = "powertrain"
queue  = 6

[[signal]]
name   = "SatStep"
fields = { n = "u32" }
from   = "dynamics"
to     = "dynamics"
queue  = 5

[[fb]]
name   = "Orders"
thread = "fast"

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
thread = "model"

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
thread = "aux"

  [[fb.handler]]
  name  = "on_sat_step_received"
  on    = "SatStep"
  reads = ["SatStep"] # trailing comment terminates the nested block (vlang/v#27684)
EOF
cat >> "$dbc" <<'EOF'

BO_ 768 PackFrame: 8 domain
 SG_ PackPress : 7|12@0+ (0.1,0) [0|400] "kPa" tester
 SG_ PackTemp : 16|9@1- (0.5,0) [-40|120] "C" tester
 SG_ PackOn : 25|1@1+ (1,0) [0|1] "" tester

BO_ 769 InFrame: 4 tester
 SG_ InPress : 7|12@0+ (0.1,0) [0|400] "kPa" domain
 SG_ InGear : 16|3@1+ (1,0) [0|7] "" domain

BO_ 770 EventFrame: 8 tester
 SG_ KeyEvent : 8|12@1+ (1,0) [0|4095] "" domain

BO_ 771 KeyFrame: 8 tester
 SG_ KeyFar : 8|12@1+ (1,0) [0|4095] "" domain
EOF
cat > "$node/app/xthread.v" <<'EOF'
module app

import ports

pub struct XWriter {
pub mut:
	n u16
}

pub fn (mut fb XWriter) on_10ms(_ ports.XWriterIn, mut out ports.XWriterOut) {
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

pub fn (mut fb XMid) on_20ms(inp ports.XMidIn, mut _ ports.XMidOut) {
	fb.sum += u32(inp.x_word.v) + u32(inp.x_wide.b) + inp.drive_mode.mode
}

pub struct XSatW {
pub mut:
	n u32
}

pub fn (mut fb XSatW) on_10ms(_ ports.XSatWIn, mut out ports.XSatWOut) {
	fb.n++
	out.x_sat.a = fb.n
	out.x_sat.b = fb.n
	out.x_sat.c = fb.n
	out.x_lamp.on = fb.n % 100 < 50
}

pub struct XSatR {
pub mut:
	sum u32
}

pub fn (mut fb XSatR) on_10ms(inp ports.XSatRIn, mut _ ports.XSatROut) {
	fb.sum += inp.x_sat.a + inp.x_sat.b + inp.x_sat.c
	if inp.x_btn.on {
		fb.sum++
	}
}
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
# the ends of the queues between the two images: a frame's event and an owner FB's to the satellite, a
# satellite FB's back, and one between the satellite's own threads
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
	out.order.send(sig.Order{ id: fb.n, last: fb.done == fb.n })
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
		s.block[0] = u8(inp.x_word.v) + inp.x_wide.b
		io.log.write(0, &s.block[0], 512)
		io.log.publish(512)
		s.done++
	}
	out.pack_state.done = s.done
}
EOF
# the CM7's end of `raw`, whose two parts lie behind those of `model`, each in the half of its writer
cat >> "$node/target_ext.c" <<'EOF'

void xcore_bulk_consume(void) {
    bulk_t p = bulk_parts(xcore_bulk_sat(BULK_TX_BYTES(32u, 256u)), xcore_bulk_own(BULK_RX_BYTES(32u)));
    uint32_t len;
    int idx;
    if (!bulk_valid(p, 2u, 64u)) return;
    while ((idx = bulk_take(p, 2u, 64u, &len)) >= 0) bulk_release(p, 2u, (uint32_t)idx);
}
EOF
# ModelDetail takes the log's blocks beside the CM4's
sed -i 's/^	for io.model.take() {$/	for io.log.take() {\n		io.log.release()\n	}\n&/' "$node/app/model_detail.v"
grep -q 'io.log.take()' "$node/app/model_detail.v" || { echo "glue_link_check: model_detail.v changed shape" >&2; exit 1; }
(cd "$tmp" && bin/.tool-dbc2cfg "$dbc" "$node/gen/dbc_gen.v" \
	&& bin/.tool-loom2v "$ecu" "$dbc" "$node/sig/signals_gen.v" "$node/ports/ports_gen.v" \
		"$node/gen/loom_gen.v" "$node/gen/trace-manifest.csv")
touch "$node/gen/.stamp" # so the build takes these, and does not generate the node again
make -j"$(nproc)" -C "$node" all
make -j"$(nproc)" -C "$sat" all
gen="$node/gen/loom_gen.v"
watched "$node/build/domain.elf" watch_core
watched "$sat/build/domain_m4.elf"
# XWord, DriveMode, PackState a cell each; XWide one per reader thread; the two floats, whole
[ "$(cells "$node")" = $((own_cells + 7)) ] && [ "$(cells "$sat")" = $((sat_cells + 1)) ] || {
	echo "glue_link_check: the images have $(cells "$node") and $(cells "$sat") byte cells, not $own_cells + 7 and $sat_cells + 1" >&2
	exit 1
}
# the board packs with the DBC codec, in the frame's own function; the queues have their senders, the
# service its wait, and each pool its end
for want in 'pack_frame_pack_press_set(mut fr.data' 'pack_frame_pack_temp_set(mut fr.data' \
	'in_frame_in_gear_raw(rx.data)' 'st.e2e_tx_pack_frame.' 'st.secoc_tx_pack_frame.' 'C.service_wait(1' \
	'bulk.forget(bulk_model_ptr())' 'st.end_model.attach(bulk_model_ptr(), u32(32), u32(256), unsafe { nil }, 0)'; do
	grep -qF "$want" "$gen" || { echo "glue_link_check: the owner lacks $want" >&2; exit 1; }
done
[ "$(grep -c 'evq.push(' "$gen")" = 3 ] || { echo "glue_link_check: the three queues' senders were not generated" >&2; exit 1; }
# the CM4's lamp and button: the CM7's io thread serves both, and has sampled the button before the CM4 runs
served=$(sed -n '/^fn io_thread_entry(/,/^}/p' "$gen")
for want in 'xr_x_lamp[1] != 0)' 'xdown_pub_x_btn(sig.XBtn{ on: x_btn_v })'; do
	grep -qF "$want" <<< "$served" || { echo "glue_link_check: the io thread lacks $want" >&2; exit 1; }
done
before=$(sed -n '/^pub fn boot() {/,/C.xcore_clocks_ready()/p' "$gen")
grep -qF 'xdown_pub_x_btn(' <<< "$before" || { echo "glue_link_check: the CM4 starts before its button is read" >&2; exit 1; }
calls() { # calls <node dir> <function>: how often generated code calls it, its declaration aside
	grep -v '^fn C\.' "$1/gen/loom_gen.v" | grep -c "$2(" || true
}
got="$(calls "$node" C.xcore_oq_push) $(calls "$node" C.xcore_uq_pop) $(calls "$sat" C.xcore_oq_pop) $(calls "$sat" C.xcore_uq_push) $(calls "$sat" evq.push)"
[ "$got" = "2 1 2 1 1" ] || { echo "glue_link_check: the queues between the cores were not generated ($got)" >&2; exit 1; }
[ "$(calls "$node" C.xcore_bulk_consume)" = 1 ] || { echo "glue_link_check: the comm thread does not drain the platform's pool" >&2; exit 1; }
# the CM4's doorbell wakes both: the service that holds `model`, and the comm thread for `raw`
rung=$(sed -n '/^fn xcore_doorbell_rung() {/,/^}/p' "$gen")
[ "$(grep -c 'C.service_wake(.*// ModelDetail$' <<< "$rung")" = 1 ] && [ "$(grep -c 'C.comm_wake()' <<< "$rung")" = 1 ] || {
	echo "glue_link_check: the other core's doorbell does not wake both ends of the shared pools" >&2
	exit 1
}
# the pools' arena in the image: as large as the generator asked for, and on a cache line
arena=$(arm-none-eabi-nm -S "$node/build/domain.elf" | awk '$4 == "g_bulk" {print $1, $2}')
want=$(sed -nE 's/.*-d bulk_lines=([0-9]+).*/\1/p' "$node/gen/loom_build.mk")
[ -n "$arena" ] && [ -n "$want" ] || { echo "glue_link_check: no arena for the pools ('$arena', '$want')" >&2; exit 1; }
[ $((16#${arena#* })) = $((want * 32)) ] && [ $((16#${arena% *} % 32)) = 0 ] || { echo "glue_link_check: the pools' arena is '$arena', not $want lines of 32 bytes, on 32" >&2; exit 1; }
for elf in "$node/build/domain.elf" "$sat/build/domain_m4.elf"; do
	"$repo/scripts/check_no_heap.sh" "$elf"
	"$repo/scripts/check_exclusives.sh" --board h755zi "$elf" # its MCU has them
done
echo "glue_link_check: signals between two threads link on both cores"
echo "glue_link_check: a board packs and unpacks frames of several signals"
echo "glue_link_check: queues between the two cores link in both images"
echo "glue_link_check: io points read and written by the CM4 link in both images"
echo "glue_link_check: event queues, a second service and a pool between two services link, and allocate nothing"
echo "glue_link_check: a pool between the cores that platform code drains links beside a service's"

# the S32K358: a service on CM7_0 holds the end of a pool CM7_2 fills, over that board's own doorbell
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
name        = "Drain"
thread      = "drain"
wait_ms     = 100
deadline_ms = 1000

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
cat > "$sat/pool_ext.c" <<'EOF'
#include "bulk.h"
#include "xcore_api.h"
void xcore_bulk_produce(void) {
	static int up;
	bulk_t p = bulk_parts(xcore_bulk_sat(0u), xcore_bulk_own(0u));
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
sed -i '/^BSP *= /s/ = / = pool_ext.c /' "$sat/Makefile"
grep -q '^BSP *= pool_ext.c' "$sat/Makefile" || { echo "glue_link_check: $sat/Makefile changed shape" >&2; exit 1; }
make -C "$node" all
make -C "$sat" all
grep -q 'C.service_wake(0) // Drain' "$node/gen/loom_gen.v" || { echo "glue_link_check: the S32K358's doorbell does not wake the pool's service" >&2; exit 1; }
# what CM7_2 raises on CM7_0 arrives at the message unit's handlers, not the weak stops of weak_irq.c, and the
# doorbell's calls board_doorbell_isr, which it names weakly
for f in MU_A_1_IRQHandler MU_A_2_IRQHandler board_doorbell_isr; do
	[ "$(arm-none-eabi-nm "$node/build/app.elf" | awk -v f="$f" '$3 == f { print $2 }')" = T ] || { echo "glue_link_check: what CM7_2 raises on CM7_0 ($f) is not in the image" >&2; exit 1; }
done
for elf in "$node/build/app.elf" "$sat/build/app.elf"; do
	"$repo/scripts/check_no_heap.sh" "$elf"
	"$repo/scripts/check_exclusives.sh" "$elf"
done
echo "glue_link_check: an S32K358 whose cores share a pool links, and allocates nothing"

# ... and with a CAN bus on CM7_2 (tools/loom2v/gen_satcomm.v, REQ-PLACE-012), beside that pool:
# FlexCAN1, which the board wires to nothing, so both images are built with it in loopback. Its frames
# are one CM7_2's FBs read alone, a queued one, two signals of one frame, one CM7_0 reads and two both do,
# those three protected (E2E, SecOC); one CM7_2 builds and sends, and two CM7_0 builds, a protected one
# of a value of CM7_2's and one with a value of its own.
awk '$0 == "[bus.can0]" { print "[bus.can1]\ninterface = \"vcan1\"\nfd        = false\ncore      = 1\n" } { print }' \
	"$node/ecu.toml" > "$node/ecu.toml.new"
mv "$node/ecu.toml.new" "$node/ecu.toml"
grep -q '^\[bus.can1\]' "$node/ecu.toml" || { echo "glue_link_check: s32k358_threadx's ecu.toml changed shape" >&2; exit 1; }
cat >> "$node/ecu.toml" <<'EOF'

[[signal]]
name   = "BodyCmd"
fields = { v = "u32" }
from   = "can1"
to     = "sat"

[[signal]]
name   = "BodyEvent"
fields = { v = "u32" }
from   = "can1"
to     = "sat"
queue  = 8

[[signal]]
name   = "Keyed"
fields = { v = "u8", status = "RxStatus" }
from   = "can1"
to     = "app"

[[signal]]
name   = "PedalPos"
fields = { v = "u16" }
from   = "can1"
to     = "sat"

[[signal]]
name   = "PedalRate"
fields = { v = "f32", status = "RxStatus" }
from   = "can1"
to     = "sat"

[[signal]]
name   = "Torque"
fields = { v = "u16", status = "RxStatus", lost = "u16" }
from   = "can1"
to     = "app"

[[signal]]
name   = "Brake"
fields = { v = "u16", status = "RxStatus", lost = "u16" }
from   = "can1"
to     = "app"

[[signal]]
name   = "BodyStatus"
fields = { v = "u32" }
from   = "sat"
to     = "can1"

[[signal]]
name   = "BodySafe"
fields = { v = "u16" }
from   = "sat"
to     = "can1"

[[signal]]
name   = "DriveStatus"
fields = { v = "u32" }
from   = "app"
to     = "can1"

[[frame]]
name = "Pedal"
bus  = "can1"
rx   = { timeout_ms = 100 }

[[frame]]
name = "Torque"
bus  = "can1"
e2e  = { data_id = 0x41, crc_pos = 2, counter_pos = 3, timeout_ms = 100 }

[[frame]]
name = "Brake"
bus  = "can1"
e2e  = { data_id = 0x42, crc_pos = 2, counter_pos = 3, timeout_ms = 100 }

[[frame]]
name  = "Keyed"
bus   = "can1"
secoc = { key = "10 11 12 13 14 15 16 17 18 19 1a 1b 1c 1d 1e 1f", data_id = 0x20, fresh_pos = 1, mac_pos = 2, mac_len = 4 }

[[frame]]
name = "BodyStatus"
bus  = "can1"
tx   = { mode = "cyclic", cycle_ms = 100 }

[[frame]]
name = "BodySafe"
bus  = "can1"
tx   = { mode = "cyclic", cycle_ms = 20 }
e2e  = { data_id = 0x43, crc_pos = 2, counter_pos = 3 }

[[frame]]
name = "DriveStatus"
bus  = "can1"
tx   = { mode = "cyclic", cycle_ms = 50 }

[[fb]]
name   = "SatBody"
thread = "sat_main"

  [[fb.handler]]
  name      = "on_10ms"
  period_ms = 10
  reads     = ["BodyCmd", "PedalPos", "PedalRate", "Brake", "Keyed"]
  writes    = ["BodyStatus", "BodySafe"]

  [[fb.handler]]
  name  = "on_event"
  on    = "BodyEvent"
  reads = ["BodyEvent"]

[[fb]]
name   = "Drive"
thread = "app_main"

  [[fb.handler]]
  name      = "on_10ms"
  period_ms = 10
  reads     = ["Torque", "Brake", "Keyed"]
  writes    = ["DriveStatus"] # trailing comment terminates the nested block (vlang/v#27684)
EOF
awk -v add='BO_ 768 BodyCmd: 4 Tester
 SG_ BodyCmd : 0|32@1+ (1,0) [0|4294967295] "" SUT

BO_ 769 Pedal: 8 Tester
 SG_ PedalPos : 7|12@0+ (1,0) [0|4095] "" SUT
 SG_ PedalRate : 24|16@1- (0.5,0) [-16384|16383.5] "" SUT

BO_ 770 Torque: 4 Tester
 SG_ Torque : 0|16@1+ (1,0) [0|65535] "" SUT

BO_ 771 Brake: 4 Tester
 SG_ Brake : 0|16@1+ (1,0) [0|65535] "" SUT

BO_ 772 BodyStatus: 4 SUT
 SG_ BodyStatus : 0|32@1+ (1,0) [0|4294967295] "" Tester

BO_ 773 BodySafe: 4 SUT
 SG_ BodySafe : 0|16@1+ (1,0) [0|65535] "" Tester

BO_ 774 DriveStatus: 4 SUT
 SG_ DriveStatus : 0|32@1+ (1,0) [0|4294967295] "" Tester

BO_ 775 BodyEvent: 4 Tester
 SG_ BodyEvent : 0|32@1+ (1,0) [0|4294967295] "" SUT

BO_ 776 Keyed: 6 Tester
 SG_ Keyed : 0|8@1+ (1,0) [0|255] "" SUT
' '/^BA_DEF_ BO_/ { print add } { print }' "$node/bus.dbc" > "$node/bus.dbc.new"
mv "$node/bus.dbc.new" "$node/bus.dbc"
cat > "$node/app/body.v" <<'EOF'
module app

import ports

pub struct SatBody {
pub mut:
	n u32
}

pub fn (mut fb SatBody) on_10ms(inp ports.SatBodyIn, mut out ports.SatBodyOut) {
	if inp.pedal_rate.status == .ok && inp.pedal_rate.v > 0 {
		fb.n += inp.pedal_pos.v
	}
	if inp.keyed.status == .ok {
		fb.n += inp.keyed.v
	}
	out.body_status.v = fb.n + inp.body_cmd.v
	out.body_safe.v = if inp.brake.status == .ok { inp.brake.v } else { 0 }
}

pub fn (mut fb SatBody) on_event(inp ports.SatBodyBodyEventIn, mut _ ports.SatBodyBodyEventOut) {
	fb.n += inp.body_event.v
}

pub struct Drive {
pub mut:
	n u32
}

pub fn (mut fb Drive) on_10ms(inp ports.DriveIn, mut out ports.DriveOut) {
	if inp.torque.status == .ok && inp.brake.status == .ok {
		fb.n += inp.torque.v - inp.brake.v
	}
	if inp.keyed.status == .ok {
		fb.n += inp.keyed.v
	}
	out.drive_status.v = fb.n
}
EOF
for d in "$node" "$sat"; do
	sed -i '0,/^CFLAGS /s//CAN_DEFS += -DBLOB_FLEXCAN_LOOPBACK=2u\nCFLAGS /' "$d/Makefile"
	grep -q '^CAN_DEFS += -DBLOB_FLEXCAN_LOOPBACK=2u' "$d/Makefile" || { echo "glue_link_check: $d/Makefile changed shape" >&2; exit 1; }
done
# with the cores left unprotected from each other this bus is refused
sed -i 's/^\[target\]$/&\ncore_protection = false/' "$node/ecu.toml"
if make -C "$node" gen > "$tmp/refused.log" 2>&1 || ! grep -q 'bus "can1" is on the second core, and \[target\] core_protection = false' "$tmp/refused.log"; then
	echo "glue_link_check: a bus went to the second core with the cores unprotected from each other" >&2
	exit 1
fi
sed -i 's/^core_protection = false$/core_protection = true/' "$node/ecu.toml"
make -C "$node" all
make -C "$sat" all
watched "$node/build/app.elf" watch_core
watched "$sat/build/app.elf"
# CM7_0 turns the protection on and takes the interrupt of a refused access; CM7_2 proves one refusal
for want in "$node XRDC_IRQHandler" "$node xrdc_start" "$sat xrdc_prove"; do
	read -r dir sym <<< "$want"
	[ "$(arm-none-eabi-nm "$dir/build/app.elf" | awk -v s="$sym" '$3 == s { print $2 }')" = T ] || { echo "glue_link_check: $dir does not link $sym" >&2; exit 1; }
done
# CM7_2 takes its controller's receive interrupt
[ "$(arm-none-eabi-nm "$sat/build/app.elf" | awk '$3 == "FlexCAN1_1_IRQHandler" { print $2 }')" = T ] || { echo "glue_link_check: CM7_2's image does not take FlexCAN1's receive interrupt" >&2; exit 1; }
# ... and CM7_0's image leaves that controller out (BLOB_FLEXCAN_MINE): the vector stays the weak stop
[ "$(arm-none-eabi-nm "$node/build/app.elf" | awk '$3 == "FlexCAN1_1_IRQHandler" { print $2 }')" = W ] || { echo "glue_link_check: CM7_0's image takes FlexCAN1's interrupt too" >&2; exit 1; }
grep -q 'g_sat_tx_can1  SatTx_can1' "$node/gen/loom_gen.v" || { echo "glue_link_check: CM7_0 builds no frame for CM7_2's bus" >&2; exit 1; }
for elf in "$node/build/app.elf" "$sat/build/app.elf"; do
	"$repo/scripts/check_no_heap.sh" "$elf"
	"$repo/scripts/check_exclusives.sh" "$elf"
done
# a board that gives its second core no controller refuses the bus, by name
if make -C "$sat" BOARD_SAT_CAN= all > "$tmp/refused.log" 2>&1 || ! grep -q 'bus "can1" is on the core of partition "sat"' "$tmp/refused.log"; then
	echo "glue_link_check: a second core with no CAN controller was given a bus" >&2
	exit 1
fi
# ... and one with nothing to hold its cores apart refuses the word
if make -C "$sat" BOARD_CORE_PROTECTION= all > "$tmp/refused.log" 2>&1 || ! grep -q 'core_protection is stated, but nothing on this board' "$tmp/refused.log"; then
	echo "glue_link_check: a board that cannot hold its cores apart was told to" >&2
	exit 1
fi
echo "glue_link_check: an S32K358 with a CAN bus on each core, held apart by the chip, links and allocates nothing"
