# Communication patterns — blobly vs the AUTOSAR RTE/COM

blobly's **Loom** plays the role AUTOSAR gives the RTE (wiring + dispatch), and the
COM bridge plays the role of COM. The useful parts of AUTOSAR are the communication
*semantics*; the unpleasant parts are the thick, heavily-configurable middleware
that implements them. blobly keeps the semantics that earn their keep — generated,
lock-free, no-alloc — and skips the rest.

> We name things in blobly terms (Loom, FB, handler, IOC); AUTOSAR terms appear
> here only to compare. The good RTE idea — **typed ports + a coherent input
> snapshot per runnable** — is exactly blobly's core model.

## What we have, what AUTOSAR has

| Pattern | AUTOSAR (RTE / COM) | blobly | Status |
|---|---|---|---|
| Implicit sender-receiver — coherent input snapshot in, outputs committed out | `Rte_IRead` / `Rte_IWrite` | Loom snapshots the In ports before the handler, publishes Out after | ✅ have (it's the core model) |
| Last-is-best data semantics | S/R "data" element | IOC: seqlock / double / triple per signal on the host; on a target the triple buffer between threads, xioc across cores | ✅ have |
| Typed ports | PortInterface / data elements | generated `In`/`Out` port structs | ✅ have |
| Periodic trigger | `TimingEvent` | `[[fb.handler]] period_ms` (the `on_<period>` name is convention, not syntax) | ✅ have |
| Per-runnable private state | Inter-Runnable Variables (IRV) | the FB's private struct | ✅ have |
| Deadline / alive timeout, init value, invalidation | COM rx monitoring | COM rx deadline from start → `status = .timeout`; E2E/SecOC failure → `.integrity`; E2E lost-frame count | ✅ have[^host] |
| Transmission modes (cyclic / on-change / mixed, min-delay) | COM tx modes + filters | `[[frame]].tx` | ✅ have[^host] |
| Raw↔physical scaling at the boundary | RTE/COM data conversion | DBC codec in the bridge | ✅ have[^host] |
| Diagnostics request/response | DCM over the RTE | ISO-TP + the UDS server at the bus (`comm/uds`; the services it serves are listed in [communication.md](communication.md) §4, and which of them a node answers — with their sessions and 0x27 levels — is its configured service table, `[uds] services`, the role DCM's service table plays) | ✅ have — GENERATED for an application on the host, and on a ThreadX target's comm thread with constant DIDs, live DIDs on the node's own outputs and on its internal signals, 0x27 through the board's key seam and 0x11 performed after its answer has left the controller (bench-verified on the H755); 0x28 gates the comm thread's application frames; live DIDs on inputs are not built yet ([diagnostics.md](diagnostics.md) §5), and the programming handoff is generated from `[boot]`. The same server over DoIP is GENERATED too (`[doip]` on a ThreadX node: one server, both transports — bench-verified on the H735 sysnode); the bootloader (ISO-TP) is hand-wired |
| Fault memory — DTCs, debouncing, status byte, freeze frames, 0x19 / 0x14 | DEM, applications calling `Dem_SetEventStatus` | a test result on an FB Out port (`[[fault]]`), debounced on the producing thread, kept by a fault memory (`comm/fault`) on the comm thread; 0x19 / 0x14 / 0x85 served | ✅ have — GENERATED on the host and on a ThreadX target: FB-tested faults, signal-status faults with the comm thread as their detector (R5), freeze frames, extended data and persistence in the NvM journal (R6b) — [diagnostics.md](diagnostics.md) |
| Network management — coordinated bus sleep/wake | CanNm / NmIf | `comm/nm` + `[nm]` endpoint bindings (request/release, cluster listen, bench-verified) | ✅ have |
| Cross-core communication in one ECU | OS-Application partitioning + the OS **IOC** + per-core RTE config | an ordinary `[[signal]]` whose endpoints sit on different cores; the generator derives the transport (xioc) and emits an image per core from ONE config ([multi-image.md](multi-image.md)) | ✅ have |
| Runtime observability — thread/ISR/handler trace, per-handler timing, CPU load | ARTI/ORTI + vendor tracing tools, DLT | per-core flight recorder → multi-core swimlane, `stat` (per-handler last/max/mean µs), CpuLoad telemetry — all config-wired, dumped over the bus | ✅ have |
| Queued (event) sender-receiver — discrete events, each one delivered | `Rte_Send`/`Rte_Receive`, `isQueued` | `[[signal]] queue = N`: a fixed ring per event signal, FB → FB or CAN → FB; what does not fit is dropped and counted at the reader | ✅ have — on the host and on a target ([communication.md](communication.md), "Queued signals"); not across cores' images, not queued onto a bus |
| **Large / bulk data — a payload passed whole, not bit-packed into signals** | **LdCom** (transparent, no signal packing) + PduR + a TP for segmentation | ISO-TP exists, but only a **module** may own a link (`uds`, `trace`, `shell`) — an application has no bulk endpoint; cross-core SIGNALS carry up to 16 u32 lanes (`xioc_n`, #211), and cross-core BULK is GENERATED between two cores' platform code on a ThreadX target (`[[bulk]]`: the `bulk.h` pool, its placement and each image's calls — bench-verified on the H755) | ⚠️ partial — a `[[bulk]]` pool between cores is built; an endpoint an FB or a bus link can own is not ([um/move-data.md](um/move-data.md)) |
| React on reception, not on a clock | `DataReceivedEvent` | `[[fb.handler]] on = "<Signal>"`: run once per event of a queued signal, on the FB's thread's next pass | ✅ have — for queued signals; the thread is not woken early |
| Mode management (gate handlers / reconfigure by ECU state) | ModeDeclarationGroup, `ModeSwitchEvent` | — (only NM sleep/wake) | 🔜 planned |
| End-to-end protection (CRC + alive counter) | E2E library / transformer | `comm/e2e`: **AUTOSAR E2E Profiles 1 and 5** (P01 in Data ID mode BOTH), per-frame `[[frame]].e2e` or the DBC's E2E attributes | ✅ have — P01 and P05 bit-exact, pinned by vectors from an independent implementation; interoperable on CAN frames (P01 up to its 30 bytes, P05 on CAN-FD too). P02, P04, P07 and later (incl. the SOME/IP transformer profiles; a SOME/IP trailer is P01) and the other Data ID modes are not implemented (#305) |
| Authenticated messaging (MAC + freshness, anti-replay) | **SecOC** | `comm/secoc` (AES-128 **CMAC** + freshness), per-frame `[[frame]].secoc` | ✅ have |
| Transformer chain — serialize, then protect, on the data path | Transformers (`SomeIpXf` / `ComXf` → `E2EXf` → SecOC), `handleOutOfRange` on the data | a FIXED chain the generator emits per frame: the codec (DBC on CAN, the SOME/IP layout on eth) → E2E → SecOC (SecOC on CAN only) on tx, the reverse on rx (only an authentic frame reaches the E2E check) | ✅ have the chain — no configurable or custom transformers (skip); a sent value outside its DBC signal's range is saturated to the nearest end, not wrapped, unless the DBC's VAL_ table names it (#306, [communication.md](communication.md)) |
| Synchronous service call between components | Client-Server (`Rte_Call`) | — | 🚫 skip |
| RTE-managed critical sections | ExclusiveArea | — | 🚫 skip (by design) |
| Multiple instantiation, connector remap, port-defined arg values | RTE config surface | — | 🚫 skip |
| Atomic multi-signal update | COM signal groups / shadow buffers | per-PDU pack | 🚫 skip (PDU pack already atomic) |
| Measurement & calibration | MCD / XCP | — | 🚫 skip (separate concern) |
| Variant coding — per-vehicle parameters, coded in the workshop | NvM blocks behind DCM `WriteDataByIdentifier`, read via RTE calibration/NvM ports | `[[param]]`: an FB's read-only In field, one NvM journal record (`comm/param`), coded with 0x2E on the `[[did]]` that names it, range-checked before storage and again at restore | ✅ have — GENERATED on a ThreadX target (R7 of [diagnostics.md](diagnostics.md)); not on the host bridge |

## The gaps: how some were closed, and what the rest would take

- **Queued (event) S/R.** ✅ **done.** The IOC overwrites, so if the producer writes faster
  than the consumer reads, the writes in between are never seen. That is right for *state*
  (the newest speed wins) and lossy for *events*, where each occurrence matters: a button
  edge, a one-shot command. `queue = N` gives an event signal a fixed-size **SPSC
  ring**[^spsc] instead of a cell: still single-writer, still lock-free, still no-alloc. It is
  bounded, so a reader that falls behind loses events; the newest is the one dropped, and the
  reader is told how many it lost, where in the sequence they were lost.
- **Data-received triggering.** ✅ **done**, as the queue's other half. A handler with
  `on = "<Signal>"` takes the events, one per run, and a queued signal has no other reader. In
  AUTOSAR the two are independent; here a trigger on a latest value and a queue polled on a
  period are both refused, because the first cannot say how many arrivals it stands for and the
  second hands a periodic handler no event, or several. What is not built is an early wake: the
  handler runs on its thread's next pass.
- **Large / bulk data (the LdCom shape).** COM here packs *signals* into a PDU, so
  everything an application sends is bit-packed and bounded — 64 B (`com.max_pdu`)
  on a bus, and up to 16 u32 lanes (one PDU) across cores since the wide `xioc_n`
  derivation (#211). AUTOSAR's answer to "this payload is not a set of
  signals" is **LdCom**: pass the buffer through **transparently**, no packing, and
  let PduR + a TP segment it. The pieces exist here (`comm/isotp` segments, the
  bootloader block-transfers an image, `comm/trace` streams a ring), but only a
  **module** may own a link — an application has no bulk endpoint it can declare.
  Across cores the path is generated: a `[[bulk]]` pool whose producer and consumer
  sit on different cores of a ThreadX target gets its place in the shared window and
  its loan / publish / take / release calls from `ecu.toml`, and both of its ends are
  platform C, never an FB ([bulk-transport.md](bulk-transport.md)). What the rest
  would take: a transparent (unpacked) endpoint kind in `ecu.toml` that binds an
  owner-held buffer to a link. The constraint is our own, not
  AUTOSAR's: FBs stay driver-free, so the endpoint gets declared and the platform
  keeps the link. See [um/move-data.md](um/move-data.md).
- **Mode management.** The ECU modes exist — Startup, Run, PrepareSleep, Sleep and
  Shutdown, one rule (`ecu.decide`) — and an image that owns a generated satellite
  runs `ecu.Coordinator` across its cores, which today only takes the ECU from Startup
  to Run; bus sleep and wake follow NM ([lifecycle.md](lifecycle.md)). Nothing gates
  on the ECU mode: FB threads dispatch whatever the mode, and no image uses `ecu.ModeGroup`.
  Gating is lean to add — a *mode* is just a signal the Loom consults before
  dispatch, gating which handlers run and which TX modes apply. Missing because no
  example has needed state-dependent behaviour yet.
- **E2E protection.** ✅ **done.** Signals had validity but no integrity; `comm/e2e`
  adds a CRC + alive counter so a receiver detects corruption (CRC), repetition / a
  stuck sender (counter `delta == 0`), individual lost frames (counter skip,
  `delta > 1` → `lost`), and loss of the sender through E2E's own timeout — a real ISO
  26262 need. It's a generated
  stamp/check on a `[[frame]]` at the COM boundary, **independent of the transport**
  (it works on the raw frame bytes, over last-value *or* queued — it is *not* the
  same thing as the SPSC ring). `examples/overspeed` protects its `LampFrame`; the
  test recomputes the CRC with blobly_net's AUTOSAR Profile 1 (`e2e.p01_crc`, pinned to an independent implementation) and checks the counter advances.
- **SecOC.** ✅ **done.** E2E's *security* sibling: same wrap-on-tx / check-on-rx
  shape, but the unkeyed CRC becomes a **keyed AES-128 CMAC** and the counter
  becomes a **freshness value** (anti-replay). E2E stops *nature* (random faults,
  ISO 26262); SecOC stops a *person* (spoofing / tampering / replay, ISO-SAE
  21434) — only a key holder can forge the MAC. `comm/secoc` is unit-tested against
  the FIPS-197 (AES) and RFC 4493 (CMAC) vectors; `examples/overspeed` authenticates
  a `SecureFrame`. The real cost over E2E isn't the wiring (identical) — it's the
  crypto primitive and **key + freshness management** (distribution, sync,
  monotonicity across resets), which a production deployment must own.

## Why the skipped ones stay skipped

- **Client-Server / RPC** — the model is dataflow; the request/response that matters
  (diagnostics) is handled at the bus by UDS. Intra-ECU RPC adds call/timeout
  semantics for little gain; reach for it only if a concrete need appears.
- **Exclusive areas / locks** — the entire point of the IOC is *never spin*. Hard skip.
- **Multiple instantiation, connector remap, port-defined arg values** —
  over-engineering for codegen-from-one-config where every FB and wire is explicit.
- **Signal groups** — per-PDU packing already gives frame-level atomicity.

The line we hold: borrow a semantic only when it **extends** the model, lock-free and
no-alloc. That keeps blobly a lean alternative instead of a re-implementation of the
thing it avoids.

[^host]: On the host COM bridge. The lean ThreadX target codec generates cyclic tx and
    the trivial signal layout only for now (reception has the host's deadlines and layouts,
    from the same templates) — richer tx layouts and tx modes on target fail generation loudly rather than half-work (see
    [um/add-a-signal.md](um/add-a-signal.md)).

[^spsc]: **SPSC ring** = *single-producer, single-consumer ring buffer*: a fixed array
    with a producer-owned head index and a consumer-owned tail index (both atomic),
    so one writer enqueues and one reader dequeues with no locks and no allocation.
    It's the standard lock-free queue, and it matches the IOC's existing
    single-writer-per-channel rule — it just keeps a short FIFO of values instead of
    overwriting to the latest.
