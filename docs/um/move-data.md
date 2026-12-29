# How do I move data from A to B?

Pick by **how far it crosses** and **how big it is**. The size limits below are hard —
most are build-time panics, not runtime truncation.

## The one principle

blobly separates **signal state** from **bulk**, and they are not interchangeable:

- **Signal state** is latest-value-wins: small, published continuously, and a reader only
  ever wants the newest complete value. Transports are wait-free and never block, so a
  slow reader costs the writer nothing. This is what `[[signal]]` generates. (`queue = N` makes
  one a queue of small events instead: each one delivered, in order, while its reader keeps up.)
- **Bulk** is a payload that must arrive *whole*: a log window, a firmware image, a
  measurement block. It needs an owner-held buffer, pacing, and an acknowledgement.

`boards/common/ioc.h` states the boundary outright: anything past the ceiling *"is not
signal state and rides an owner-buffer path (trace ring, ISO-TP link), never an IOC
cell."* Sending bulk as a signal is the mistake this page exists to prevent.

## The table

| crossing | transport (the actual mechanism) | payload cap | generated? |
|---|---|---|---|
| same thread | plain struct field | — | ✅ derived |
| thread → thread, **same core** | IOC cell — the *crossing* is derived, and the signal's size decides its form (`boards/common/ioc.h`): one aligned word for up to 4 bytes, the triple buffer above that. The PC runs the same cells (`osal/osal_cells.c`) | **64 B** (`IOC_MAX`) | ✅ derived |
| thread → thread, same core, **every event** | event queue (`boards/common/evq.h`), a ring declared by `queue = N` on the signal; also CAN frame → FB. On the host the two partitions may sit on different cores | **64 B** an event, 1..64 waiting; the queues one handler sends hold at most 256 B together | ✅ derived |
| **core → core**, same chip | one aligned word for up to 4 bytes, a ring above that (`boards/common/xioc.h`), **both directions**, derived from where the FBs sit: satellite → owner (to a bus — the owner drain transmits it — or to an owner FB that reads it) and owner → satellite (an owner FB's output, or a frame the owner's comm thread receives, to a satellite FB that reads it — channels in the owner-written window). Layout-handshake-gated both ways; satellite → satellite has no path | **1..16 u32 lanes** (one PDU): `bool`/`u8`/`u16`/`u32`/`i8`/`i16`/`i32`/`f32` one lane each, `u64`/`i64`/`f64` two; to a bus only what the comm thread encodes (`bool`…`i32`), DLC ≥ 4×lanes, >2 lanes needs FD — see below | ✅ derived |
| **core → core**, same chip, **every event** | the same queue in two pieces (`boards/common/xevq.h`), the ring in the sender's shared window, **both directions**; also CAN frame → a satellite's FB. The reader looks each tick, nothing wakes it | **64 B** an event, 1..64 waiting, within the window (about 4 KB a direction, shared with the signals) | ✅ derived |
| service → service, **a block** | a `[[bulk]]` pool (`boards/common/bulk.h`): each end is a `[[service]]`'s `bulk.Tx` or `bulk.Rx` ([../service-threads.md](../service-threads.md)) | `bufsz` × `nbuf`, stated in `ecu.toml` | ✅ derived |
| **core → core**, a block | the same pool in the shared window: a service on the owner's core, platform code on the satellite's | the board's window (24 KB for what each core writes of all pools) | ✅ pool derived; the satellite's end is platform code |
| ECU → ECU, one frame | CAN frame (`driver/can`) | 8 B classic / **64 B** FD | ✅ derived |
| ECU → ECU, a PDU | COM (`comm/com`) | **64 B** (`com.max_pdu`) | ✅ derived |
| ECU → ECU, bulk | ISO-TP (`comm/isotp`) — host/sim, and a `threadx` target's comm thread (constant and own-output DIDs there so far) | the node's **`[isotp] max_message`**: 8–4095 B, **520 B** by default | ✅ config |
| ECU → ECU, firmware | UDS `0x34`/`0x36`×N/`0x37` over **ISO-TP**, or over **DoIP** on a `[doip]` node (its bootloader is its DoIP entity too) | image-sized, block-paced | ✅ bootloader |
| Ethernet event | SOME/IP notification (`comm/someip`) over UDP — **NetX Duo** on target, POSIX socket on host | **64 B** | ✅ config |
| Ethernet RPC reply | SOME/IP response, same UDP path | **1024 B** (`max_rpc`) | ✅ config |
| Ethernet diagnostics | DoIP (`comm/doip`) over **NetX TCP** — a module + service thread, not an app path | the node's `[isotp] max_message` of UDS data (520 B by default) — a frame of `doip.msg_len` of it (8 B DoIP header + 4 B addresses); a bigger message is rejected (generic NACK 0x02) and discarded, the connection kept | ✅ `[doip]` in `ecu.toml` (a ThreadX node): the node's one UDS server over TCP as well as ISO-TP |

### Coming from AUTOSAR COM? The numbers you're used to

If your intuitions are COM-shaped, here is where each familiar bound lands — most of them
map one-to-one, because both stacks ultimately bow to the same frames:

| you're used to (AUTOSAR) | there | here |
|---|---|---|
| signal in a CAN I-PDU | 8 B (classic L-PDU) | same — 8 B classic frame |
| signal in a CAN FD I-PDU | up to 64 B | same — `com.max_pdu` = 64 B, and it is the ceiling for *every* signal path |
| large `ComSignalLength` byte-arrays (`UINT8_N`/`UINT8_DYN`) — FlexRay-sized L-PDUs (~254 B) **or** a COM signal carried over a TP | any I-PDU, incl. TP-backed | **not a signal here.** No FlexRay (its niche moved to CAN FD / Ethernet), and a COM-signal-over-TP maps to the *bulk* side: ISO-TP, the bootloader block transfer, or a `[[bulk]]` pool between cores — "signal" never exceeds one PDU |
| **CanTp** (ISO-TP) message | 4095 B (2³²−1 with the 2016 escape) | the node's `[isotp] max_message`, 8–4095 B (no escape), **520 B** by default — configured per node, and only that node's buffers grow |
| **LdCom** — a payload passed whole, no signal packing | transparent, TP-segmented | the gap this page keeps pointing at: modules own links today; on one chip a `[[bulk]]` pool between services is the equivalent ([../service-threads.md](../service-threads.md)) |
| **OS IOC** cross-core | size is whatever the generator is configured to emit | derived — mechanism AND generator shipped (`xioc_n` + the loom2v lane derivation, REQ-INV-006): a cross-core signal carries up to 64 bytes, both directions, its fields packed. Placement-independence holds **FB to FB** for every field type, and **satellite→bus** within the bus encode's types; it does not hold for the reverse move of a bus-bound signal (a multi-field producer relocating ONTO the owner core), which rejects loudly until the local/remote encode paths unify. Silicon: tear re-run at wide widths bench-queued; the owner → satellite direction ran on the H755 (`system_full` `test/xcore_h755_node.lua`, 14/14 on 2026-11-06), not yet tear-stressed |
| **SecOC / E2E** on a protected PDU | in-PDU protection fields at profile-defined positions | same — `[[frame]].e2e` / `.secoc` with explicit `crc_pos`/`counter_pos`/`fresh_pos`/`mac_pos` (not necessarily trailing bytes), re-protected on gateway re-encode |
| J1939 TP / big diag transfers | 1785 B / TP-paced | the bootloader's UDS `0x34`/`0x36`×N block transfer — image-sized, block-paced |

Two deliberate differences worth internalising rather than fighting:

- **There is no configurable signal length past the PDU.** AUTOSAR lets config declare
  byte-array signals as big as the biggest bus allows, which is how 254 B FlexRay-era
  signals ended up in configs that outlived FlexRay. Here "signal" *means* "fits one PDU";
  bigger is bulk, and the build fails loudly instead of packing it anyway.
- **The ISO-TP maximum is the node's, and small by default.** 4095 B reassembly buffers per
  connection are real RAM on a no-alloc target, so a link holds no buffer of its own: its owner
  gives it one, sized by the node's `[isotp] max_message` (520 B unless configured). Everything
  that follows the diagnostic connection — its request and response buffers, the server's response
  capacity, the node's DoIP limit, a gateway's routed messages, the bootloader's buffers and blocks —
  is sized by that one number, generated, so a node pays only for what it configures and nothing is
  a hard-coded copy. The shell response and the trace dump keep their own fixed 520 B: they are not
  the diagnostic connection.

Transports are **derived, never configured** — you declare a `[[signal]]`'s endpoints and
the generator picks the mechanism from where they sit. See
[add-a-signal.md](add-a-signal.md).

## "I want to send object data between two cores"

**If it fits in 64 bytes, it is a signal** (its fields are packed into 32-bit words, two 16-bit or
four 8-bit fields to a word; either direction between the cores). A worked example
that builds end-to-end today (2 fields → DLC 8, classic CAN):

```toml
[[signal]]
name   = "M4Wide"
fields = { n = "u32", lo = "u16" }   # on the wire one u32 LANE per field, in field order
from   = "m4"
to     = "can0"
```

A signal of up to 4 bytes is one aligned word (5 bytes with its published byte); `{u32, u32}` takes one of
the four bench-verified pair cells. A wide (`xioc_n`) channel carries the rest with the same plain-store discipline as the pair
cell — **host-tear-tested at mechanism level; the H755 silicon re-run at wide widths is
bench-queued**, so its runtime assurance is one rung below the pair cell's 200k-read
bench evidence until then. A stale or restarting satellite reads as *never-fresh* (the
layout REQ/ACK handshake + exact-geometry checks), never as blended values.

**The DBC side of a bus-bound signal of several fields** (pair AND wide, on either core — the same
lane contract; a signal of one field takes any DBC layout):
`DLC ≥ 4 × lanes` (bytes past the lanes keep the frame's initial payload, as an owner FB's
frame does, and an SG there is not held to the lane rules); the `[[signal]].name` SG anchored
at bit 0 (lane 0); **every** lane owned by exactly one SG; each SG unsigned, little-endian, factor 1 / offset 0, ≤32 bits,
and at least as wide as the field its lane carries. Anything else panics with the exact
violation. Past 2 lanes the DLC exceeds 8, which means an FD frame — and CAN-FD only
has discrete lengths (12/16/20/24/32/48/64 B), so **bus-bound lane counts are limited
to 1–6, 8, 12 or 16** (7, 9–11 and 13–15 lanes make 28/36–44/52–60 B payloads no CAN
frame can carry; pad the signal to the next valid count or keep it to-partition).
And the ThreadX comm thread still rejects FD entirely, so **3+ lanes to a bus waits
for the FD comm owner** (the generator says so loudly).

What still rejects, deliberately: more than 64 bytes; on a bus, more than one u32 lane per field
(the memory between the cores is packed, a frame laid out in lanes is not); a satellite's `f32` and 64-bit types (the shared
window's sent signals carry `bool`…`i32`; an owner FB's go out through the codec).

**If it does not fit, an application uses a `[[service]]` and a `[[bulk]]` pool**
([../service-threads.md](../service-threads.md)), never a wider signal. A pool's ends are two
services', or a service's on the owner's core and platform C on the satellite's (`system_full`'s
[`h755_node`](../../examples/system_full/nodes/h755_node), pool `model`), or platform C's on both cores
([../bulk-transport.md](../bulk-transport.md)). The generator places it and gives each side its own
calls. Do not place rings or shared-window channels by hand: platform ownership does not exempt a
crossing from having one declared owner.

Beside it stands the older **cross-core trace handoff** in
[`boards/common/xcore_map.h`](../../boards/common/xcore_map.h), **platform instrumentation** whose two
sides live in the platform's C (`boards/common/xcore_owner.c` / `xcore_sat.c`), never in an FB.
Copying its shape into FB-facing code would create exactly the cross-partition shared
mutable state the isolation rule forbids, and a new platform need takes a `[[bulk]]` pool. It is
documented as what it is, the one sanctioned instance and not a template:

- a **window in shared memory** both cores can reach — D3 SRAM4 (`0x38000000`, 64 KB),
  uncached on both by policy, so plain volatile accesses are coherent and no cache
  maintenance is needed;
- two small **control cells**, the owner's `{req_seq, op}` and the satellite's `{ack_seq, count, …}`,
  each in the half of the core that writes it: **one writer per cell**, so no atomics and no locks;
- a **buffer** after the satellite's (the trace path carries 256 records × 8 B = 2 KB);
- a **request/ack handshake**: the owner posts `req_seq++`, the satellite services it in
  its own loop and replies `ack_seq = req`. Neither side ever blocks on the other.

That is ~40 lines of C per side (`xcore_trace_*` in `boards/common/xcore_owner.c` and
`xcore_sat.c`) and it is hand-written, not generated.

**Why the lane discipline is not laziness:** `xioc` is wait-free on *both* sides using
only plain 32-bit stores and barriers, because the H755's cores do not arbitrate
`LDREX`/`STREX` between each other — the triple buffer that works within a core tore
**162 reads in 200k** across cores (measured 2026-07-12). The wide channel scales that
discipline to one PDU (16 lanes) with the lap-detection argument preserved; packing
*within* lanes (#212) is a wire-contract decision, not a constant to bump.

### The shape of a pool: loan → fill → publish (what iceoryx solves)

A `[[bulk]]` pool uses the **loan/publish** pattern (borrowed
from Eclipse iceoryx — the zero-copy transport behind AUTOSAR Adaptive's `ara::com`;
survey in [../bulk-transport.md](../bulk-transport.md)). The pattern exists to kill two problems at
once, both of which any home-grown design here would otherwise hit:

- **The producer must not allocate** — but if it owns a static buffer instead, it must
  either freeze that buffer until the consumer acks (fine for one transfer in flight —
  that *is* the dtrace handshake) or let the transport *copy* out of it, where a
  concurrent reader can tear the copy. The fork bites the moment the producer must keep
  writing while an earlier payload is still outstanding — which is what a pool buys.
- **Copying bulk is the cost the path exists to avoid** — a 2 KB window copied
  producer→transport→consumer crosses the bus matrix three times.

The pattern dissolves both by inverting ownership — **the transport hands the producer a
buffer, never the reverse:**

```
producer:  loan()    -> a free buffer from the pool   (fails when the pool is empty)
           fill      -> write the payload IN PLACE — no staging copy
           publish() -> ownership moves via the descriptor ring; the producer
                        must not touch the buffer again
consumer:  take()    -> the oldest published buffer, by reference — still no copy
           release() -> the buffer returns to the pool
```

Zero copies end to end for platform code; a service copies once at each end, since its
end hands out no address. No allocation anywhere (the pool is fixed at build time from
`ecu.toml`, so the RAM cost is visible in config); and back-pressure is **explicit and
designed** — when the consumer falls behind, `loan()` fails and the *producer* decides
drop-newest / count-overflows, instead of a silent tear or an unbounded queue. Loss stays detectable, never silent — the same discipline as everything else on
this page. One ownership subtlety decided up front: on exhaustion the producer's safe
choices are **drop-newest or count overflows**. Drop-*oldest* would mean reclaiming a
buffer the consumer may already hold by reference — only a transport-coordinated reclaim
of a still-*queued* (not yet taken) entry can ever do that safely.

The consumer side is a **service thread** (see the Ethernet section below) — it sleeps on
the doorbell where the board provides one, and falls back to polling where it doesn't
(the portable contract treats the doorbell as an optimization, never a correctness
requirement).

## "I want to move object data to/from another ECU"

First, the structural point that decides everything else: **off-chip bulk is a module concern,
not an FB concern**, and a service has no link to another ECU either. FBs read and write *signals* — COM-decoded, ≤64 B, latest-value-wins. A
multi-frame payload is owned by a **ComModule** (`uds`, `trace`, `shell`) that holds the
link and its buffer. There is no "raw bulk PDU → FB port" path, by design: an FB would
have to own a reassembly buffer and a timeout, which is exactly what the module does.

### On CAN — ISO-TP

Declare the connection — the transport of the node's one diagnostic server (`[uds]`,
docs/diagnostics.md §3.1, which also sets which UDS services it answers):

```toml
[isotp]
bus      = "can0"
rx_id    = 0x101      # Request  (DBC)
tx_id    = 0x102      # Response (DBC)
bs       = 8          # flow-control block size we grant
stmin_ms = 0          # min separation we ask the sender for
```

The generator emits a `diag.Connection` (`comm/diag`: the `isotp.Link`, the UDS server and their
buffers) into the ECU state and wires the comm loop to it — you do not write the segmentation. Two scoping facts before
you plan around it:

- **On a ThreadX target, constant DIDs and the node's own outputs.** The comm thread serves
  the connection (on its `[telemetry].bus`); a signal-backed DID may name a signal this node
  transmits from a local FB, or one an FB on a generated satellite core writes (an input is refused
  at generation), and a security gate is served
  through the board's key seam (`boards/common/diag_board.c`; docs/diagnostics.md).
- **The generated link is a UDS endpoint, not an API.** It lives in private bridge state
  and every completed message is fed straight to the plain **UDS server** — `0x10`/`0x22`/
  `0x2E`/`0x3E` only. The firmware block transfer (`0x34`/`0x36`×N/`0x37`) is **not** in
  it: those services live in `boot.Prog`, which binds its own transport in the bootloader
  images — a generated diagnostic endpoint does not accept downloads. And there is no
  generated hook for another consumer to call `send`/`take` on the link.

A **new bulk consumer** therefore owns its *own* `isotp.Link` inside a ComModule.
`comm/trace` and `comm/shell` are the module-owned-link examples — but note both are
**outbound** streamers (their FC handlers pass only flow control frames to a send in flight, and
drop anything else on the id; neither binds a receive buffer or ever calls `take()`). For the complete **inbound** consume-and-dispatch loop, read
`comm/diag` (`Connection.on_frame` → `serve`: `take` → handle → `send` → `produce`) or the three
bootloader loops (`examples/boot_sim` and the target boot manager `boot/target/main.v` —
each runs the full loop into `boot.Prog.handle`, and
they are the closest match for a bulk-transfer consumer). Whichever
direction, `send`/`take` are only the payload calls — a private link *works* only wired
into the module's frame loop, four obligations:

- **feed rx** — every CAN frame on the link's **receive id only** (`rx_id`, exactly as
  the generated bridge filters) goes to `l.on_frame(now, pdu)`; without it nothing ever
  reassembles. Never feed the `tx_id` too: the link is id-agnostic, so with tx echo on
  it would parse the module's own responses as new inbound transfers.
- **tick** — `l.tick(now)` every comm cycle; EVERY deadline advances here — the **N_As**
  bound on a message whose first frame finds no room to leave, the N_Bs timeout (the FC wait
  on a send) and the **N_Cr** receive deadline (the max gap between consecutive frames of an
  in-flight receive). A message N_As or N_Bs gives up is counted in `l.tx_aborts`. A peer that dies after its FirstFrame is
  abandoned once N_Cr elapses instead of wedging the link `.receiving` forever. N_Cr is
  armed when the CTS is actually emitted (not at FF reception), so a backpressured
  consumer that hasn't sent flow control yet is never wrongly timed out.
- **drain tx** — `l.poll(now, mut pdu)` under the channel's readiness gate, sending each
  frame it yields. This is also how the RECEIVING side emits its flow-control frames —
  a consumer that never polls stalls its peer's multi-frame send.
- **buffers** — `l.bind_rx(buf, cap)` and `l.bind_tx(buf, cap)` give the link its receive and
  transmit buffers; `cap` is the longest message it takes in and sends (at most 4095). A link
  that is never bound sends nothing and refuses every first frame.
- **send** — `l.send(src, len)`; returns **`false`** if a transfer is already in flight or
  `len` exceeds the transmit capacity. *Check the return* — a dropped message is otherwise
  invisible.
- **receive** — `l.take(dst)` copies out one fully reassembled message and returns its
  length, or `0` if none is ready. **`dst` must hold the link's receive capacity** (or be its
  receive buffer) — `take` copies whatever arrived through the raw pointer without a capacity
  check, so a smaller buffer is an out-of-bounds write waiting for a large message.

And one mandatory line: call **`l.init_defaults()`** before first use. The N_As, N_Bs and
**N_Cr** timeouts and the WAIT-frame cap live there; a zero-valued link waits forever on
a full transmit queue, a lost flow control or a stalled receive. (On target there is no `_vinit`, so nothing runs it for you — the generated
bridge and both production modules call it explicitly.)

**The cap is the capacity you bind** — on a node's diagnostic connection its `[isotp]
max_message` (8–4095 B, 520 B by default: `isotp.min_message`, `isotp.message_limit`,
`isotp.default_message`), on the shell and the trace their own 520 B (one trace dump block: 8 B
header + 64 records × 8 B). For anything image-sized use the bootloader's block transfer instead —
it acks per block, its block follows the connection's maximum, and ISO-TP flow control paces it.

**Both directions fail loudly:**

- **Sending too much** — `send()` returns `false` and transmits nothing.
- **Being *asked* to receive too much** — a FirstFrame declaring more than the receive
  capacity (or an escape FirstFrame, any length above 4095) starts no reassembly and is answered at
  once with an OVFLW flow control, so the peer fails immediately instead of timing out
  (REQ-CAN-TP-015). An OVFLW we *receive* aborts our transmission the same way.

### On Ethernet — SOME/IP over UDP

**An FB never opens a socket.** `make lint` (a CI gate) rejects `import driver` anywhere
except `main.v` and the generated bridge, so there is no `udp_send()` to call from
application code. That is the same rule as everywhere else here: the app reads and writes
signals; *which wire they leave on is configuration.*

So "send this over Ethernet" is a one-word change — the bus a signal points at:

```toml
[bus.eth0]
kind      = "eth"
interface = "192.168.0.50"

[someip]
bus     = "eth0"
service = 0x0100
version = 1
port    = 30490

[[signal]]
name   = "BenchLoad"
fields = { load = "u8" }
from   = "app"
to     = "eth0"       # <- CAN would be "can0"; nothing else differs
```

That signal becomes a **SOME/IP notification** in a UDP datagram: the standard 16-byte
header plus the build-time payload layout, legible to Wireshark and to blobly_net's
`someip` module. Bench-verified on the H735 (NetX).

**The limits, and they are tight:**

| | limit |
|---|---|
| event payload (tx and rx) | **64 B** (`com.max_pdu`) |
| rx datagram buffer | `[80]u8` = 16 B header + 64 B — **an oversize datagram truncates and is dropped by the Length gate** |
| method response | **1024 B** (`max_rpc`) — the one payload allowed past the PDU bound |
| addressing | one static peer ip/port, or for an event a multicast group that several nodes join (`group`, [someip.md](../someip.md#events-to-a-multicast-group)); a datagram from anywhere but its configured sender is discarded |

### TCP/UDP from an application — the service-thread pattern

Blocking socket work has a home, and it is not an FB (which must finish inside its period
and may never block): it is a **service thread** — an ordinary ThreadX thread paced by the
*data* instead of the clock. NetX is ThreadX-native, so
`nx_tcp_socket_receive(&sock, &packet, timeout_ticks)` blocks that thread properly, with a
timeout — no polling, no callbacks.

DoIP is that pattern, generated: `[doip]` in a ThreadX node's `ecu.toml` (see
`examples/system_full/nodes/h735_node`) gets

- `driver/eth/doip_netx.c`, which owns the sockets and the threads and exposes a byte-pipe seam
  (`doip_stream_recv/send`, timeout in ticks, plus a drop and a notify);
- a dedicated thread running the generated **V protocol loop** against that seam — blocking recv
  with a bounded timeout, every byte above the stream unit-tested V (`comm.doip`) — which hands
  each request to the node's ONE server on the comm thread through a mailbox (`comm.diag`'s
  `serve_remote`).

The seam is the point: the thread never calls NetX directly, so the loop stays pure V and
testable on the host, and the isolation rule holds (the glue is the driver boundary, like
`main.v`).

**Which NetX API:** the **native `nx_*` services** (`nx_tcp_socket_*`, `nx_udp_socket_*`),
which is what every shipped example uses. The vendored tree also carries a **BSD
socket-compat addon** (`third_party/netxduo/addons/BSD`) — don't reach for it: it layers
its own internal locking and select emulation over the native calls to fake POSIX, buys
nothing here (the native calls already block-with-timeout from a thread), and widens the
no-alloc surface for free. One native-API trap is already documented and will bite a
re-accept loop: server sockets accept with `NX_WAIT_FOREVER` and bound only the receive —
see [../net.md](../net.md) ("`nx_tcp_server_socket_accept` … is a NetX trap").

Today you copy that glue by hand — a **scoped stopgap**, not the architecture: the copy
is the example's *platform* layer (the same standing as `main.v`, and the only place
NetX/ThreadX interop may live), never application code, and each copy is a stand-in for
the shared port that should exist. Making the service thread + seam **declarable**
(a `[[partition.thread]]` with an endpoint binding, glue generated once, not copied) is
the roadmap item that retires the pattern.

**What does not exist today** — worth knowing before you design around it:

- **No app-facing socket API.** No UDP stream, no TCP connect, no app-initiated
  request/response from an FB. TCP on the target is used by **DoIP** (UDS over TCP,
  diagnostics only — the firmware services live in `boot.Prog`, which has no DoIP
  binding yet) — a module, not an application path.
- **No streaming.** The eth signal path is latest-value-wins, like every other signal
  path. Continuous or unbounded data has no first-class route; today that means platform
  glue owning the socket in `main.v`, the same shape as bulk on CAN.
- **No service discovery** — SOME/IP is adopted as a *wire format*, not a middleware. The
  peer is configured, not discovered.

If you need one of those now, it is platform work (a module owning the socket), not
something you can reach from an FB. The roadmap tracks making the ordinary cases —
UDP/TCP/RPC from an application — first-class rather than special.

See [../someip.md](../someip.md) and [../net.md](../net.md).

### Which ECU it even goes to

Nothing above says *which* node. That is the system layer — **for signals**: declare the
nodes and buses in `system.toml` and the generator wires each node's half and any
explicitly declared gateway route. Bulk does *not* ride that layer: `sysgen` lowers
buses, NM and cross-node signals, but never emits an `[isotp]` block or wires a
DoIP/SOME/IP connection — a bulk endpoint is **node-local configuration** on each side,
and `sysgen` offers no diagnostic proxy: it rejects a raw route of frames the DBC
declares **non-cyclic** — which honest DBCs do for SF/FF/CF/FC event traffic — but the
checker only knows what the DBC says, so a DBC that stamps those ids with a cycle time
routes them straight through, and a standalone hand-authored `ecu.toml` route forwards
them regardless. Every such forward rides the freshest-wins retry slot — one lost CF
kills the transfer (see [gateway-a-frame.md](gateway-a-frame.md)); `system.toml` is not
protection, just a DBC-honesty check. Ethernet connections are not routed at all.
Start with
[two-node-io.md](two-node-io.md) (a signal across two real ECUs, end to end), then
[system-from-nodes.md](system-from-nodes.md) for how `system.toml` and `ecu.toml` merge.
If the two ECUs are on *different* buses, the traffic crosses a gateway —
[gateway-a-frame.md](gateway-a-frame.md).

## Pacing bulk without starving the bus

The trace dump is the reference for streaming a large window out of a running ECU without
a `malloc` or a stall: `pack_chunk()` emits **one ISO-TP payload at a time**, each block
self-describing, and the owner interleaves rx-drain between chunks so back-pressure and
liveness stay with the bus owner. Copy that shape for any new bulk producer — freeze,
snapshot, then stream in bounded chunks.

## See also

- [add-a-signal.md](add-a-signal.md) — declaring endpoints; how transports are derived
- [../multi-image.md](../multi-image.md) — cross-core signals and the xioc slot model
- [../multicore-perf.md](../multicore-perf.md) — IOC transports, measured costs, `ioc_bench`
- [../communication.md](../communication.md) — COM, router, ISO-TP, UDS
- [gateway-a-frame.md](gateway-a-frame.md) — moving traffic between buses
- [two-node-io.md](two-node-io.md) · [system-from-nodes.md](system-from-nodes.md) ·
  [../multi-node.md](../multi-node.md) — getting data to a *different ECU* at all
- [../com-modules.md](../com-modules.md) — why bulk is owned by a module, not an FB
- [../bulk-transport.md](../bulk-transport.md) — the bulk design survey: how ROS 2/iceoryx/
  RPMsg/Linux solve this, the portable contract, and the service-thread model
