# SOME/IP — signals and services over Ethernet

> Status: DESIGN (2026-07-19). Requirements: `requirements/net.toml`
> REQ-NET-013..017 (draft). Builds on docs/net.md — link/UDP/TCP/DoIP are
> bench-verified on the H735-DK, so this phase starts on a proven substrate.
> Nothing here is built; this page is the shape to argue with.
> (AUTOSAR-comparison note: this is the territory `ara::com` + the SOME/IP
> transformer occupy — blobly's version is the existing COM tables over a UDP
> socket plus a 16-byte standard header. No service middleware, no ARXML.)

## The one idea

A SOME/IP event is a **frame on an eth bus**. Same `[[signal]]`/`[[frame]]`
declarations, a payload layout fixed at build time, same frame→module routing
(docs/com-modules.md) — the only new things are a bus kind whose frames travel
as UDP datagrams instead of CAN frames, and the standard 16-byte SOME/IP header
in front of the payload so the wire is legible to commodity tooling (Wireshark
dissects it, scapy generates it, blobly_net's `blobly/someip` speaks
it). SOME/IP is adopted as a **wire format, not a middleware**: no service
discovery on the target, no dynamic types, no broker, no agent. Rejected
alternatives: DDS/XRCE (discovery + QoS caches + an agent process — alloc-shaped
machinery a closed, build-time-configured network doesn't need; even ROS 2
concluded real DDS doesn't fit MCUs), zenoh/MQTT-SN (router/broker topology),
IEEE 1722 ACF-CAN (L2, hostile to a sim-first socket workflow), and a bespoke
raw-UDP framing — the runner-up, cheaper by exactly one header, which is too
little savings to give up the dissector and the standard vocabulary.

This is the same absorption move the model keeps making: bus endpoints → COM
codec, cross-core endpoints → xioc slots, IO points → signal endpoints
(docs/io.md). Ethernet transport is config, not a parallel universe.

## The config surface (ecu.toml)

```toml
# An eth bus: frames on it are SOME/IP messages in UDP datagrams.
# interface — host sim: the local address to bind; target: the NetX IP instance.
[bus.eth0]
kind      = "eth"
interface = "192.168.0.50"
core      = 0

# The service identity + static endpoints. ONE eth bus (and one [someip]
# block) per image for now — ecucheck enforces the pair; a keyed
# [someip.<bus>] table is the generalisation if a second eth bus ever exists.
# version — the interface version carried in every header; explicitly managed,
# bumped on a breaking layout change (it is config next to the frames, so the
# bump is reviewed in the same diff that changes the layout).
# peer — where events/responses go and where requests come from. STATIC: no SD.
[someip]
bus     = "eth0"
service = 0x0100
version = 1
port    = 30490
peer    = "192.168.0.10:30490"
# NOTE deliberately no `instance`: without SD, nothing in the envelope or the
# static endpoints carries an instance identity — a config value no wire byte
# depends on is dead weight. The field arrives with the SD rung, if ever.

# Frames on an eth bus reuse the id field as the SOME/IP method/event id.
# Bit 15 classifies the id's ROLE, not its direction: set = event/notification
# (tx = we publish it, rx = we consume one), clear = method (P3
# request/response). signals declares membership — the eth path has no DBC;
# the layout is derived from this list (next section).
[[frame]]
name    = "BenchTelem"
bus     = "eth0"
id      = 0x8001
signals = ["CpuLoad", "BenchCounters"]
tx      = { mode = "cyclic", cycle_ms = 100 }
# optional: peer = "192.168.0.11:30491" — THIS event's static endpoint when it is not
# [someip].peer (a member of a segment of more than two; see the rx filter below)
# optional: group = "239.77.0.1:30490" — tx: the multicast group it is sent to in place of a
# peer; rx: the group this node joins to receive it ("Events to a multicast group" below)

# Module-owned frames don't use [[frame]] at all: a ComModule block binds its
# endpoints to eth event ids exactly as it binds CAN ids (docs/com-modules.md
# — ids appear once, in the module block; the module owns its payload bytes).
# This is how the P1 trace/telemetry egress is configured:
[trace]
bus    = "eth0"
record = 0x8002
```

## Payload layout without a DBC

On CAN, signal→frame membership and the bit layout come from the imported DBC;
an eth frame gets neither, so the config must supply both. Membership is the
frame's `signals` list. The layout is **derived, never authored**, from two
canonical orders: signals pack in `signals`-list order (an explicit TOML
ARRAY — order is part of its data model), and within a signal, fields pack
in NAME-SORTED order — `fields = { ... }` is a TOML *table*, whose key order
is NOT data (a formatter may reorder it, and `tools/sysgen` already sorts
field names), so table order can never be a wire contract. Each field at its
natural width, little-endian, byte-aligned, no other padding — deterministic
from the declarations alone, so there are no hand-written offsets to drift. The
generator emits the resulting layout table twice: into `gen/` for the image,
and into the trace manifest so the host side (blobly_net) decodes from the
same source of truth. Extending the DBC dialect to describe eth frames was
considered and rejected: it would put eth layout in a CAN-shaped artifact and
split the config across two files for no interop gain — the payload is
deployment-defined either way (see the wire subset below).

What ecucheck adds (same rule family as the io bindings, docs/io.md):

- an eth-bus frame id must fit 16 bits, and its bit-15 class must match the
  frame's role: event ids (bit 15 set) may be tx (we publish) or rx (we
  consume a peer's notification) — direction does NOT decide the class;
  method ids (bit 15 clear) exist only once the RPC phase does, and pair
  rx request with tx response;
- a `[[frame]]` on an eth bus is a SIGNAL frame: its `signals` list must be
  present, non-empty, and name signals whose bus endpoint is this frame's bus,
  and a signal may ride exactly one frame. One direction per frame: a tx
  frame's signals all have `to = <bus>`, an rx frame's all have
  `from = <bus>` — a mixed frame would make the bridge a second writer on a
  channel it doesn't own (the SPSC invariant), so it is rejected, not
  supported. Module frames are NOT `[[frame]]` entries — a ComModule block
  binds its endpoints to eth ids directly (the `[trace]` example above);
- eth ids are unique across EVERYTHING that binds one — signal frames and
  every module endpoint of every module — with exactly one modeled exception:
  a request/response endpoint pair shares its method id, disambiguated by
  message type. Two rx bindings on one id would route to only one of them;
  two tx bindings would give peers one id with two payload schemas;
- every field of an eth-frame signal must be a fixed-width scalar (`bool`,
  `u8`..`u64`, `i8`..`i64`, `f32`/`f64`) or an array of one with its length in the type
  (`samples = "[50]f32"`, "Large events and arrays" below) — the layout derivation has no
  meaning for strings, slices, or anything heap-shaped, and the no-alloc
  invariant forbids them in generated runtime code anyway;
- `service` must fit 16 bits, `version` 8 bits, `port` is 1..65535, and
  `peer` must parse as an address:port pair — narrowing happens
  in the header packing, so an over-wide value would otherwise silently
  collide instead of failing the build;
- the derived payload must fit one unfragmented Ethernet packet: `comm/someip`'s
  `max_event`, 1,400 bytes. With an E2E trailer it is 64 bytes, the trailer included,
  since that is what Profile 1's checksum is meant for. Segmentation (SOME/IP-TP) stays
  out of scope, so an oversize event is a config error, not a runtime surprise;
- a frame's `group` must be a multicast address:port outside 224.0.0.0/24, and is the
  only destination of the event it is on (`peer` beside it is refused on a tx frame);
- `[someip]` requires the (single) `kind = "eth"` bus; a `[someip]` block
  without eth frames, eth frames without a `[someip]` block, or a second eth
  bus are all errors — half-configured transports fail loud at build time.

## The wire subset

The 16-byte header, big-endian on the wire as the standard requires:

| Field | Size | blobly binding |
|---|---|---|
| Message ID | 32 | `service` (high 16) + frame `id` (low 16) |
| Length | 32 | 8 + payload length (bytes after this field) |
| Request ID | 32 | the notifications we send: 0x0000_0000, which is what a sender without session handling writes ([PRS_SOMEIP_00932]). A received one may carry any Session ID — a sender WITH session handling counts it from 1 (00933), and a receiver without it ignores the number (00935) — while its Client ID must be zero. (A per-frame session counter for loss detection was considered and dropped as nonconforming. Loss detection, when a frame opts in, is the existing `comm/e2e` protection as an explicit TRAILER appended after the derived layout — counter + CRC bytes of their own, counted in the 64-byte bound — never overlaid on signal bytes, which is what `protect` would do if pointed at the bare layout.) Requests: echoed into the response |
| Protocol version | 8 | 0x01 |
| Interface version | 8 | the configured `[someip] version`, explicitly managed — bumped in the same reviewed diff that breaks the layout. (A truncated config hash was considered and rejected: 1/256 silent collisions, and unrelated table edits would churn the version. Strict build-identity checking is host-side — the oracle compares the layout table the trace manifest carries.) |
| Message type | 8 | P1: NOTIFICATION (0x02). P3 adds REQUEST (0x00) / RESPONSE (0x80) / ERROR (0x81) |
| Return code | 8 | 0x00; P3 error paths use the standard codes |

The **payload** is NOT the CAN codec's output — the DBC codec packs signal
*values* at DBC bit positions with scaling and synthesizes rx-side fields; the
eth payload is the **derived layout** above (raw declared fields in the
CANONICAL order — signals-list order, name-sorted fields — little-endian,
natural widths), a small generated eth codec of its own.
For a module-bound frame the payload is the module's own bytes, exactly as on
CAN. Little-endian is a declared deviation from AUTOSAR's default big-endian
payload serialization: SOME/IP the wire standard does not mandate payload
endianness (it is deployment-defined), and the host-side oracle reads the same
config. The header is standard so the *envelope* is universally legible; the
payload is ours, exactly as a DBC is needed to read a CAN frame body.

On **rx**, the full envelope is validated against `[someip]` BEFORE anything
reaches the router: the UDP source must be the configured `peer`'s
address:port (static endpoints are a *filter*, not just a destination —
REQ-NET-017). An event with its own `peer` (a node exchanging events with more
than one member — the bench tool on system_full's `tel`, which hears telem and
sysnode) is sent to, and accepted only from, THAT address:port; the filter then
admits each configured talker and the event's branch holds it to its own, so a
known talker cannot inject another member's event, and an RPC request is still
the default peer's alone (proven on loopback by `tools/loom2v/eth_frame_peer_test.v`;
with no per-event peer the generated filter is the single compare it always was).
Then the complete 32-bit Message ID (service high half, not just the frame id), protocol and interface version, and a message type legal for the
phase must match; a notification's Client ID and Return Code must be ZERO
(the wire contract fixes them — a nonzero one is malformed, not tolerated), its
Session ID is not looked at; and the payload length must
satisfy the destination's contract — EQUAL to the derived signal-frame size
or a module endpoint's fixed dlc (the CAN bridge's `rx.len == dlc` rule; a
self-consistent short datagram must never let a fixed-layout decoder read
stale buffer bytes), while a flexible endpoint (`dlc: 0`, the existing
`comm/com/endpoint.v` semantics the shell's request endpoint uses) accepts
1..bound. Any mismatch is counted and
dropped (REQ-NET-015) — a configured event id under a foreign service never
enters the shared routing/codec path.

### Events to a multicast group

An event is sent to one address. When several nodes need it, or a tester should see it beside
its receiver, that address is a multicast **group** (REQ-NET-022):

```toml
[[frame]]                       # system.toml
name    = "PowerStatusEvent"
bus     = "tel"
id      = 0x8021
signals = ["PowerStatus"]
group   = "239.77.0.1:30490"
tx      = { mode = "mixed", cycle_ms = 1000, min_delay_ms = 100 }
```

The producer sends one datagram to the group. Every node whose FBs read the event joins the group
before its first pass, and there is still no discovery and no subscription: who sends, who receives
and where are all fixed by the configuration. What else holds:

- **The source is judged as ever.** The group says where a datagram goes, not who may send it: a
  receiver takes the event only from its producer's address:port, and counts anything else sent to
  the group as a drop (REQ-NET-017).
- **Any tool may listen.** It joins the group and hears the event without being in the
  configuration (blobly_net: a `someip` row with `group:`). An event without a `group` is seen by
  its one receiver only, as a switch sends it to no other port.
- **Whoever joins a group gets every event sent to it**, so events that share a group must have the
  same receivers; `syscheck` refuses others. Give each set of receivers its own group.
- **The port is the receivers' own on a board**, `[someip].port`, because its one UDP socket hears that
  port alone. On the PC each group has a socket of its own, at the group's port.
- **At most seven groups a node**: NetX's group table (`NX_MAX_MULTICAST_GROUPS`), and the PC's.
- 224.0.0.0/24 is refused: it is the routing protocols', and a switch floods it. 239.0.0.0/8 is the
  range set aside for private use.
- **A switch with IGMP snooping** sends a group only to the ports it was asked for on. Such a switch
  needs an IGMP querier on the segment, or it forgets who joined; without one, turn snooping off.

An RPC never goes to a group, and an event sent to a group does not make its receivers candidates
for a node's RPC client where another event names one.

On a board nothing filters groups in hardware: from the first join on, the MAC passes every multicast frame and
NetX drops those of groups the node did not join, so multicast that is not for a node costs it an
interrupt and a look at the header. A group costs no RAM (the table is part of NetX's IP instance).

Tested on the PC with two built images on one group (`tools/loom2v/eth_frame_peer_test.v`) and the
socket seam by itself (`driver/eth/eth_test.v`). Built for the boards (system_full's sysnode sends
`PowerStatusEvent`, telem receives it) and not yet run on one.

**A datagram may carry several messages**, each with its own header, back to back
and with no alignment ([PRS_SOMEIP_00535], 00140 to 00142); a stack that packs does
it without being asked, as vsomeip does. `someip.Walk` finds them: a message ends
where its Length says, and what follows is the next. The source is judged once, for
the datagram; every message then goes through the checks above on its own, so a
refused one costs its neighbours nothing. A Length the datagram does not hold, or
bytes too few for a header, end the walk with one counted drop, because nothing says
where another message would begin. The limit is one Ethernet frame,
`someip.max_datagram` = 1472 bytes; a longer datagram is dropped whole. A pass takes at
most 16 datagrams and reads each to its end, so it empties the socket's queue whatever
they hold: on a board the packets waiting there come out of the pool the node sends
from. Blobly itself sends one message to a datagram.

## What this deliberately is NOT

- **No SOME/IP-SD on the target.** Endpoints, services, and the
  subscriber are all fixed at build time from `[someip]`. Offer/find/subscribe
  over multicast is dynamic-topology machinery; a vehicle network fixed at
  config time doesn't have that problem. If third-party interop ever demands
  SD, it lands as a P4 rung — and even then, static-offer-only.
- **No ARXML/FIBEX import.** docs/architecture.md previously penciled SOME/IP
  config as "ARXML/FIBEX, not DBC"; this design supersedes that — the config
  is `ecu.toml`, same as everything else. An ARXML importer is host tooling
  (blobly_net territory) if a customer artifact ever forces it.
- **No segmentation (SOME/IP-TP), no dynamic-length types.** An event fits one
  datagram, checked at build time: 1,400 bytes of payload, decided 2026-12-25. An array
  has the length its type states, and all of it is sent.
- **No client/subscriber management.** One configured destination per event: a
  peer (the node's `[someip].peer` unless the event names its own), or a multicast
  group ("Events to a multicast group" below). Nobody subscribes.
- **Nothing tester-shaped.** Listening to a foreign service, decoding SD,
  subscribing, driving a SUT — that is blobly_net's half, and it stays there.
  The split of one protocol across the two repos, with what the tester does and
  does not do (2026-09-17), is blobly_net's `docs/ethernet_architecture.md`.

## Sim story (sim-first, as always)

`comm/someip` is ordinary tested V: header encode/decode + the tx/rx state,
unit-tested against golden byte vectors on the host, no sockets in sight —
the `comm/doip` split (tested V protocol over a four-call C byte-pipe seam,
`netx_glue.c`) is the proven pattern and applies unchanged. On the host build
the seam is a plain UDP socket on loopback, so the full path — cyclic event tx
from the comm thread, rx routing into modules — runs on the desk with
blobly_net (or `nc`/scapy/Wireshark) as the peer, the proven-on-vcan posture
carried to proven-on-lo. blobly_net's `blobly/someip` (its deferred phase E3)
becomes the oracle: host encodes ↔ target decodes and vice versa, the same
two-repo pincer the CAN stack used.

## Interop

`examples/host_someip/interop` runs that example's image against
[vsomeip](https://github.com/COVESA/vsomeip) 3.8.0, COVESA's SOME/IP stack, over loopback:

```sh
make deps-vsomeip                       # once: cmake, g++ and libboost-filesystem-dev; a few minutes
make -C examples/host_someip interop    # about 10 s, as root (or where a user may make a network namespace)
```

Run by hand, not in CI, after a change to `comm/someip`, `comm/e2e` or the eth thread's generator.
What it holds, with vsomeip on its default settings:

| Direction | Checked |
|---|---|
| Blobly to vsomeip | every event vsomeip delivers is what Blobly sent, in order, and vsomeip's own E2E Profile 1 check passes; with another data ID in vsomeip it fails |
| vsomeip to Blobly | an event with a session number is taken; two events in one datagram are both taken, the second protected by vsomeip's own E2E Profile 1; with another data ID that one is refused and the other still taken |

It found what loopback tests of our own could not: until then Blobly refused every event vsomeip
sent, first for its session number, then for being packed with another.

What it does not show is a mixed network without help. vsomeip neither sends nor delivers an event
until service discovery has brought the two ends together, and Blobly has none (below the wire
subset: "What this deliberately is NOT"). `interop.py` therefore speaks discovery on Blobly's
behalf. Beside a vsomeip node in a vehicle, something must do the same, or the P4 rung is needed.

## Phasing (bench rungs; H735-DK is the eth board)

1. **P1 — events tx (REQ-NET-013).** `comm/someip` header codec + the
   eth-bus tx path: a cyclic SIGNAL frame (the BenchTelem sketch) AND the
   trace module's record stream, both as NOTIFICATION events from the comm
   thread over the NetX UDP socket. The bench exercises ALL THREE configured
   tx modes REQ-NET-013 names — cyclic, on-change, mixed — not just the
   cyclic frame, or the requirement stays unverified. Bench: Wireshark's
   someip dissector decodes the stream from the H735; a scapy/blobly_net
   listener round-trips the payload against the config. This displaces the "dump trace over FDCAN"
   bandwidth ceiling ([[trace-as-com-module]]). REQ-NET-014 (the envelope) is
   *exercised* here but only *verified* at P3 — its text covers remote calls,
   which don't exist until then.
2. **P2 — events rx + routing (REQ-NET-015/017).** The rx direction:
   datagrams from the socket through the router into signals/module endpoints
   by frame id, same tables as CAN rx. REQ-NET-017 verifies HERE, not P1 —
   its enforced-on-reception clause needs an inbound path, and P1 has none.
   Bench: drive a signal (the lamp, in the io tradition) from a host-sent
   event; then the same event from a foreign source address, which must be
   counted and dropped, not routed.
3. **P3 — request/response (REQ-NET-014/016/018).** REQUEST/RESPONSE/ERROR
   message types with request-id correlation; the shell (comm/shell) reachable
   as a SOME/IP method — the CAN shell's 0x7F0 family gets an eth sibling.
   Methods are MODULE-bound: a method id maps to a module's rx (request) and
   tx (response) endpoints, and the module owns both payloads — which is why
   one frame with one `signals` layout never has to describe two directions.
   A signal-layout method (per-direction derived layouts on one id) is out of
   scope until a concrete need exists. Three constraints the ComModule
   contract imposes, settled now rather than discovered in P3:
   - **One in-flight request per method.** The module contract carries frames,
     not correlation tokens, so the someip adapter holds the pending Request
     ID and answers an overlapping request for the same method with the
     standard busy/not-ready error — bounded state, no correlation table.
     (The DoIP server's one-connection-at-a-time posture, same reasoning.)
     The slot cannot leak: the module contract never guarantees a response
     (`produce` may simply never answer a request the module drops), so the
     adapter releases the slot on a configured response deadline and answers
     the pending Request ID with an ERROR — a wedged module costs one timeout,
     not a permanently-busy method. And a released slot cannot mis-correlate:
     after a timeout the method enters a DRAIN state — the module's next
     response for it is discarded (it can only be the late answer to the
     timed-out request, since one request was in flight), and the method
     reopens on that discard or on a second deadline, whichever comes first.
     Bounded two-phase, no correlation token needed, no stale response ever
     attributed to a later Request ID.
   - **Responses are one PDU.** `comm/shell` builds up to 520-byte responses
     and streams them over ISO-TP on CAN; there is no ISO-TP over the eth
     path and no segmentation. The eth shell adapter is therefore a bounded
     sibling, not a transparent port: responses that fit one PDU pass, longer
     ones are truncated with a marker — unless the wider-eth-PDU open
     question is resolved first, which P3 planning must decide explicitly.
   - **State-changing methods need a gate that exists.** REQ-NET-012 covers
     diagnostic services; `comm/shell` has no authenticated-session mechanism,
     so nothing is "inherited". REQ-NET-018 requires access control for
     state-changing remote calls: until an authentication gate is built, the
     eth shell exposes the read-only command subset only. "Read-only subset"
     must be ENFORCEABLE, which today it is not: shell commands carry no
     access classification, and the generated `nm` command mixes inspection
     with the state-changing `req|rel` in one registration. P3 therefore adds
     an access class (read | mutate) to the shell command contract — validated
     at build, mutate barred without the gate — and splits `nm` accordingly.
     No classification, no eth shell exposure.
4. **P4 — SD, only if interop demands it.** Static offers + subscribe handling
   for a third-party consumer. Not scheduled; exists so the config surface
   above doesn't paint it out.

## Large events and arrays

An event carries up to **1,400 bytes of payload** in one datagram, and a signal in it may hold arrays:

```toml
[[signal]]
name   = "Scope"
fields = { channel = "u8", samples = "[50]f32" }   # 201 bytes: 1 + 50 x 4
from   = "app"
to     = "eth0"
```

- **In the FB** the field is a V fixed array: `out.scope.samples[i] = v`.
- **On the wire** the elements follow one another in index order, each little-endian, with no length
  in front and no padding. The fields keep their order by name.
- **An array holds** any of the fixed-width scalars. A struct, an array of arrays and a varying
  length are refused.
- **The event must be the signal's only way.** A signal that also goes to CAN, to another core or
  into a queue stays at 64 bytes of scalars, and so does one a DID reads.
- **The manifest** names it once: `ethlayout,<event>,<signal>,samples,1,200,[50]f32`.

What it costs is in [multicore-perf.md](multicore-perf.md) "What a large event costs"; `loom2v`
prints it for each event over 64 bytes. An event sent on change compares its whole payload each
pass, so one that always differs is better `cyclic`. `examples/host_someip` sends 1,400 bytes there
and back on a PC. The board images are built, not run: no board has carried an event over 64 bytes.

## An FB on the second core

An FB of a generated second core (`image =`) sends and receives events as one on the platform owner does: its
thread says where it runs, and nothing else in the configuration changes but its signals' ends (REQ-PLACE-011).
The eth thread stays the network's one owner. It takes what the FB sends from the channel between the cores, and
puts what it has received, with its E2E status and lost count, on the channel the FB reads
([multi-image.md](multi-image.md)).

- **A signal that crosses** holds up to 64 bytes of scalars, no array.
- **An event with signals of both cores** goes out once either core has written one of them; what the other has not
  written yet is zero. Two FBs on two threads of one core share an event by the same rule.
- **A core that stops** leaves its last value, which a `cyclic` event repeats until the watchdog restarts the node.
- **A hand-written second core** (`external = true`) sends, and receives nothing.

`examples/linux_eth` has its FB for SOME/IP and CAN on the second core and runs on a PC. No board has run it.

## Blocks from a pool

A signal is copied whole through its cells, which costs several times its size
([docs/service-threads.md](service-threads.md)). For large data made or used by a
[service](service-threads.md), an event can carry the buffers of a pool instead: the service holds one
end, and the eth bus is named at the other.

```toml
[[bulk]]
name     = "scope"
producer = "scope_thread"   # the service that fills the blocks
consumer = "eth0"           # each published block is sent as one event
bufsz    = 1408
nbuf     = 4

[[frame]]
name = "ScopeBlock"
bus  = "eth0"
id   = 0x8006
pool = "scope"              # in place of `signals`
```

With `producer = "eth0"` the pool is filled from the network: each event of that id is a block for the
service that consumes it. In the service nothing differs from a pool between two services: `loan`,
`write`, `publish` on one side, `take`, `read`, `release` on the other. `examples/host_someip` has both
directions in one service.

- **The payload is the block's bytes**, as long as the block is, from 0 to 1,400. The build knows no
  layout for it: the service gives it one, and a check (`e2e` is refused here) where it needs one. A
  buffer is a multiple of 32 bytes, so one that holds the largest event is 1,408; `publish` refuses more
  than 1,400 of it, and `size()` says so.
- **Sending** keeps the order and skips none: up to 4 blocks of a pool go out per pass of the Ethernet
  thread, a pass being about a millisecond. A block that the network stack refuses (the link is down) is kept
  and tried again, so with the cable out the pool fills, `loan` answers false, and the service decides
  what to leave out. When the link is back, the waiting blocks go first. The service is run again when a
  buffer comes back. A block the stack has accepted can still be lost, and nothing tells the service:
  on the way, as with any UDP, but also in the second it takes a board to notice a pulled cable, and
  before the peer has answered the first address request (ARP). Put a counter in the block where the
  receiver must notice.
- **Receiving** never waits: an event that finds no free buffer, or is longer than a block may be, is
  refused whole and counted with the other drops (`g_eth_rx_drops`). Size `nbuf` for the blocks that
  arrive before the service has run. The source filter and the group rules are as for any event.
- **RAM** is the pool's: `nbuf` x (`bufsz` + 12) bytes and a 96-byte header, whatever the number of threads. The
  build prints it. The code for one pool in each direction was 3 KB of flash on the H723, with
  a service that uses them.
- **Where**: a service and the Ethernet thread of one image. The end that fills a pool sets it up, and a
  pool is carried by exactly one event.
- **Not yet**: a node of a system (`system.toml`) declares its events there, which has no `pool`, so
  this is for a node configured by its own `ecu.toml`. Run on a PC only, over loopback; the board code
  is built and its generated functions are compared with the PC's, but no board has run it.

## Open questions (for when the phase starts)

- **E2E on an event wider than 64 bytes.** Profile 1's 8-bit checksum is not meant for
  it; AUTOSAR's profiles for long payloads (4, 5, 7) are not implemented on SOME/IP, so
  such an event is refused with `e2e`.
- **The `[someip]`/bus schema split.** `kind = "eth"` on the bus vs inferring
  from the `[someip]` binding — settle in ecumodel when the schema lands
  (reserved-name and validation details follow the io.md precedent).
- **H755 ETH bring-up.** The NUCLEO-H755ZI has the same MAC family + RMII PHY;
  the multicore node gets eth by porting `boards/h735dk/eth.c`, a separate
  bench rung when multi-node-over-eth is wanted (docs/multi-node.md).
- **NM on eth.** UDP-NM (`comm/nm_udp` over the same `comm/nm` state machine,
  docs/architecture.md) is orthogonal to SOME/IP and stays its own decision.

See docs/net.md (substrate + security posture), docs/com-modules.md (routing),
docs/multi-node.md (the system tier this feeds), [[eth-middleware-someip]].

## P1 implementation status (2026-07-19)

**Rungs 1-2 MERGED (#153):** `comm/someip` (header codec, notification builder,
the `Drop`-reason rx envelope gate) and the ecumodel/ecucheck schema battery.
The host oracle (blobly_net `blobly/someip`, its phase E3 core) is merged on
that repo's main — golden vectors byte-compatible with `comm/someip`.

**Rung 3 — codegen (this branch):** loom2v understands `kind = "eth"`:

- `[someip]` + eth `[[frame]]`s parse into the model; eth signals skip DBC
  resolution (their layout is derived, docs above), and an eth bus is excluded
  from the CAN bridge (`bridge_buses`, `emit_bridges`) — no `can.Channel`, no
  DBC codec, no comm thread for it yet.
- `gen/loom_gen.v` gains the eth section: `someip_*` identity consts, per-frame
  `<frame>_event_id`/`<frame>_len` (+ E2E trailer offsets when configured), and
  a no-alloc `<frame>_pack(mut d [com.max_pdu]u8, ...)` per TX frame writing
  the canonical layout (rx unpack arrives with the rx rung).
- `gen/trace-manifest.csv` gains `someip`/`ethframe`/`ethlayout` rows — the
  oracle decodes payloads from the same source of truth as the codec.
- `examples/host_someip` exercises it end to end: config → generated codec +
  manifest → compiled image (`make example NAME=host_someip`); no wire yet.

Next: the UDP tx rung — the eth comm thread wrapping packed payloads in the
`comm/someip` header over a loopback socket (proven-on-lo), reusing
`com.TxState` for the tx modes; then the H735 NetX rung (bench).

## P1 UDP tx status (2026-07-19, PROVEN ON LO)

The first SOME/IP bytes on a wire. `driver/eth` (the UDP seam: POSIX host
backend, the NetX target backend is the H735 rung) + the generated eth comm
thread (`partition_<eth>` in loom_gen.v): acquire the tx frames' signals from
IOC, pack the derived layout, gate on `com.TxState` (the same cyclic/event/
mixed machinery as CAN), stamp the E2E trailer, wrap in the `comm/someip`
notification header, one datagram to the static peer. run() gains the eth
Socket param (last, after the CAN channels); main.v binds the node's static
endpoint.

Verified live on loopback (examples/host_someip): five consecutive datagrams
captured and byte-checked — exact header (service/event/len/zero Request ID/
proto/iface/NOTIFICATION), little-endian derived payload with the ticks
counter advancing, E2E trailer counter incrementing at the derived offsets,
~100 ms cyclic cadence, correct static source endpoint. And the pincer: the
same captured datagram parses + validates through blobly_net's
`blobly/someip` oracle (net#49). The pack functions write through a pointer into
the one datagram buffer, each event at its own length.

Next: the automated on-wire test (@verifies REQ-NET-013 needs all three tx
modes exercised by a harness, not a hand check), then the H735 NetX rung.

## H735 NetX rung status (2026-07-19, BENCH-VERIFIED)

SOME/IP events off real silicon: `examples/h735_someip`, hand-wired per the
h735_doip precedent (tested V — comm/someip + comm/e2e — over a one-call NetX
glue seam; full loom2v target integration is its own rung). The glue brings up
ThreadX + NetX on the P1 driver stack, binds the node's static endpoint
(192.168.0.50:30490), and the V loop emits the BenchTelem wire — identical
bytes to host_someip — every 100 ms. The seam mirrors the driver/eth host
contract (ip[4]/port/bytes), so the target backend slots under driver/eth
unchanged at the codegen-target rung.

Bench: five consecutive datagrams received on a LAN host and byte-verified —
envelope exact, ticks advancing, E2E trailer counter stepping, correct static
source. SWD counters (openocd): someip_tx_ok at exactly 10/s, zero failures.
Bench notes: WSL NAT mode delivers neither subnet broadcasts nor unsolicited
inbound UDP — the working recipe is unicast to the Windows host's LAN IP with
the listener PRIMING the stateful firewall (one datagram out of the listening
socket first); newlib rand() must be overridden or NetX drags malloc into the
no-alloc image (the h735_net lesson, re-paid here).

## P2 rx status (2026-07-20, host-proven)

The receive direction, host-first: the generated eth comm thread now drains
its socket every pass — nonblocking `recv` on the driver/eth seam (POSIX
backend; the NetX seam already carries source ip/port for this) — and runs
each message through the design's rx chain (several to a datagram since the interop test, above): **source filter** (the configured
static peer endpoint is the only legal talker, REQ-NET-017) → **envelope
gate** (`comm/someip check_event`, REQ-NET-015) → **route by event id** →
router length check (the payload IS the configured frame, exactly) →
`<frame>_unpack` (pack's exact inverse, generated from the same
`ecumodel.eth_layouts` derivation) → IOC publish on the signal's configured
transport. Every refusal is a counted drop — never a fault — with a
rate-limited stderr notice (no count in the text: `-gc none` forbids
interpolation in generated runtime code).

The `#154` reject-until-rung gate for rx frames is lifted. The rx-side E2E
check followed immediately (its interim reject-gate lifted with it): an rx
frame with `e2e` gets an `e2e.RxState` in the bridge and the trailer is
checked BEFORE unpack, exactly as the CAN bridge gates decode — `ok`/`lost`
are usable (loss flagged, data valid), a wrong CRC/data-id is a counted drop. Since #299 the
verdict is published too, by the CAN bridge's rule (comm/e2e `RxState.receive`): a received E2E
frame requires `e2e.timeout_ms` — E2E's own sender-loss timeout (REQ-E2E-002) — and a
`status = "RxStatus"` on each of its signals, which reads `ok`, `timeout` (the sender went
silent; the value is withheld) or `integrity` (a corrupt frame; withheld), on the host and the
ThreadX eth thread alike; a `lost` field (u16/u32), required beside it (#334), carries the
frames the sequence showed missing — the verdict for a gap is `ok`, so the counter is the only
report of a skipped sequence.
In system.toml the frame states `timeout_ms` and sysgen gives it, with the status and lost
fields, to the receiving node only.
that leaves the frame's rx state and the frames after it intact. An `rx`
deadline block on an eth frame stays validator-rejected (no `RxState`
deadline path is generated yet — a stale command would look fresh). `examples/host_someip` gained the round trip: `BenchCmd`
(0x8010, rx) carries `LampCmd.level` in; the app mirrors it out on `BenchEcho`
(0x8004, event mode) — and the harness (`e2e_test.v`, @verifies REQ-NET-015 /
REQ-NET-017) proves: a good frame from the peer echoes back end to end; the
same valid frame from a rogue port does not; and a malformed flood (short,
wrong proto/service/iface, cleared event bit, inconsistent Length, wrong
payload length, unrouted id) is dropped without wedging the good frames that
follow.

`examples/host_someip` carries both rx paths: plain `BenchCmd` and protected
`BenchCmdSafe` (0x8011, trailer `ctr@1/crc@2`), both mirrored onto the one
`BenchEcho` (the sum — disjoint test ranges keep the legs unambiguous). The
harness protects its probe datagrams through the REAL `comm/e2e` and asserts:
a protected frame accepted end to end, a tampered payload dropped without
wedging the protected path, and the drop notice on stderr.

Next: the loom2v target rung (NetX backend under driver/eth, retiring the
hand-wired h735_someip glue) or P3 RPC.

## P3 RPC transport status (2026-07-20, host layer)

The transport layer of request/response, ahead of method routing:
`comm/someip` gains `request()` / `response()` / `error_response()` — the
correlation law in code: a response mirrors its request's service, method and
Request ID verbatim, differing only in message type, length and return code;
an error reply (0x81) carries a standard `rc_*` and no payload — and
`check_request`, the server-side twin of `check_event`: method ids have bit
15 CLEAR, the Request ID must carry a live session (nonzero — a dead session
could not correlate the response), return code fixed at ok, plus the shared
proto/service/iface/Length/oversize discipline. Whether a method id is
actually SERVED is the router's decision at the routing rung (unknown method
answers `rc_unknown_method`, not a silent drop). Golden request vector pinned
on both repos (blobly_net oracle net#53 mirrors the session-liveness rule and
the exact bytes — the pincer again). The method config surface, the generated
routing, and the client adapter state (one in-flight per method, deadline,
drain) are the routing rung; REQ-NET-016 earns its @verifies there, when a
configured method is invocable end to end.

## Target rung status (2026-07-20, BENCH-VERIFIED — full pipeline on silicon)

The FULL loom2v pipeline on the H735: `examples/h735_someip` is now generated
from ecu.toml (the hand-wired netx_glue rung is retired). (`h735_someip` has since been retired
too: system_full's `telem` node runs the same generated pipeline from `system.toml` and carries every
event it verified, the E2E-protected `BenchCmdSafe` / `BenchSafeStatus` pair included — see the
bench note below.) What the rung built:

- **Size-proportional IOC** (`boards/common/ioc.h`): the triple-buffer payload
  generalized from the demo-sized `sig_t{2xu32}` to caller-owned byte arenas —
  3 x the SIGNAL's struct per channel, length-bounded volatile copies, IOC_MAX
  64 then and one event's 1,400 bytes now, as the loud ceiling only (since then the pool is also sized to the node's own
  channels, `gen/ioc_cells.h`). Anything bigger is not signal state and stays
  on owner-buffer paths (trace ring, ISO-TP link). The scalar `sig_t` layer
  survives as wrappers, so every existing pool glue and generated contract is
  unchanged (all seven prior target images rebuilt + h735_threadx re-benched).
- **`driver/eth/eth_netx.c`**: the NetX backend under the same `blob_eth_*`
  ABI as the POSIX seam — `blob_eth_open` brings up the image's one NetX
  (`netx_up.c`, shared with DoIP) at the endpoint, waits for the PHY link and
  starts the 1 Hz link-poll svc thread; real-datagram-length
  recv (the MSG_TRUNC contract), -1/0 no-data/empty sentinels, tx/fail SWD
  counters. Selected by the Makefile source list, as the CAN backends are.
- **The generated eth thread** (`eth_thread_entry`): the host bridge's exact
  chain over target seams — bounded drain, source filter, envelope gate,
  route, length check, rx-side E2E, unpack, byte-IOC publish; acquire via the
  ever-published gate, pack, TxState, E2E stamp/rollback, NetX send. Signals
  cross threads through the byte IOC pool (`iocb_*`, glue-owned, arenas
  carved size-proportionally at boot). Drop/ok counters are exported globals
  (`g_eth_rx_drops`/`g_eth_rx_ok`) — SWD-observable, the semihosting-never rule.
- **Channel-free eth-only images**: an image whose only bus is eth needs no
  [telemetry]/CAN — the app entry and run() emit channel-free (the io-only
  shape's rule), and eth signals never conjure the CAN comm thread.

Bench (H735-DK, 2026-07-20): generated BenchTelem events byte-verified on a
LAN listener — envelope exact, all payload field relations live (load = q%100,
ticks = q+0x01020304 in all four bytes, wraps = q+1000), E2E counter stepping
loss-free, cyclic resending unchanged layouts at the 300 ms cadence. The rx
round trip proven: BenchCmd level 0x2A from the configured peer echoed back on
BenchEcho; a wrong-iface frame refused. SWD counters exact: g_eth_rx_ok = 1,
g_eth_rx_drops = 2 (the firewall-priming short datagram + the wrong-iface
frame — counted, never faulting).

The eth thread and the host bridge are one emitter (`tools/loom2v/gen_event.v`): each event's
packing, timing, E2E and checks are the same generated functions on a PC and on a board, which
differ only in the clock, the cells' names and the socket call. NM-gating eth tx is an open
question for the NM-on-eth rung.

## P3 routing status (2026-07-20, BENCH-VERIFIED — a served method on silicon)

The RPC phase closes its routing rung: `[shell]` binds to the eth bus with
ONE method id (`method = 0x0001`, bit 15 clear) and the generated eth thread
serves it — a REQUEST datagram takes the RPC branch (mtype-split before the
event gate): `check_request` (live Request ID both halves, rc ok) →
the router's method match (an UNKNOWN method id answers `rc_unknown_method`
0x81 — a served port is never a silent drop; a malformed envelope IS a
counted drop) → the REQ-NET-018 access gate (`allow_mutate`, default CLOSED:
a state-changing command answers `rc_denied` 0x20 BEFORE it runs; a build
without the gate exposes only read-class methods) → `shell.dispatch` (the
transport-free core the CAN shell now shares) → ONE response datagram,
correlation mirrored verbatim by `someip.response`. Single in-flight per
method by construction — dispatch is synchronous on the eth thread.

The wide-PDU open question resolved by its own recorded trigger ("when a
real payload outgrows a CAN-FD frame"): `someip.max_rpc = 1024` bounds a
method RESPONSE only — events and requests keep the 64-byte `max_pdu`, the
whole codec/router path keeps its sizing, and a response rides one datagram,
never segmentation. Shell command classes: `register` (read) vs
`register_mut` (state-changing; `nm rel`-class), the gate unit-tested at the
dispatch seam. Single-bus (eth-only) images only for this rung — a CAN comm
thread would register its shell commands from another execution context.

Bench (H735-DK, `examples/h735_someip/bench_test.sh` — now
`examples/system_full/nodes/telem/bench_test.sh` against telem, the io hwtest pattern probed
from the Windows host): `uptime` answered with the Request ID
(client+session) mirrored byte-exact, rc ok, live payload; unknown method →
0x81/`rc_unknown_method`; dead-session request silently dropped; `help` →
a 107-byte response in one datagram; events streaming throughout.
**REQ-NET-016 VERIFIED on target** on the H735 (`h735-someip-hwtest`, recorded via
`BLOB_HWTEST=1 make trace`). That check moved with the example's retirement to
`telem-someip-hwtest` and is pending a telem bench run (the H723 needs its Ethernet cabled), so the
ledger reads covered until it runs. On the PC the same calls are checked on every pull request (`telem-linux`:
telem on boards/linux). REQ-NET-018 stays groundwork-verified at the
dispatch seam (untagged) until a build really exposes a mutating method.

Note on `allow_mutate = true` (the open half of REQ-NET-018): the current
gate is BUILD-TIME + the static source filter — opening it trusts the
configured peer endpoint, nothing stronger. An authenticated per-session
grant (the boot chain's 0x29-style challenge, key-separated) is the
requirement's completion rung; until it exists, ship mutating methods only
on links where the peer endpoint is a trusted boundary. The gate default
stays closed. `watch`, how close each thread has come to the watchdog's limit
([watchdog.md](watchdog.md)), is served; `stat` is deliberately not (a cross-thread
stats snapshot is its own rung — the reader would tear the FB schedulers'
u64 totals).
