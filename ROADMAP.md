# blobly_emb — Roadmap

A V-language automotive ECU stack: no-alloc, sim-first, codegen from `ecu.toml` /
`system.toml`, ThreadX on target, CAN-FD-first. This file is the forward-looking
"what's coming"; shipped detail lives in git history and `docs/`.

Status keys: ✅ shipped · 🔨 in progress · ⏭️ next · 🧭 planned · ⛔ blocked

---

## Consolidation → one reference system  🔨

The example count (~45 dirs) has outgrown its usefulness — most are single-feature demos and a
maintenance burden. GOAL: grow **`examples/system_full`** into the ONE reference system that
exercises every shipped feature across its three real nodes, and **retire the one-offs as each
feature lands there**. Net fewer examples, and one integration test that actually means something.

The three nodes (all on the bench, one `system.toml`):
- **h755_node** (H755, dual-core) — AMP: a CM4 co-processor streaming into a cross-core `[[bulk]]`
  pool a service on the CM7 consumes; cross-core signals (xioc); `[shell]` (bulkperf/ps/bmc);
  two-core trace; nm; nvm/persist. *Absorbs* h755_threadx, h755_m4_app.
- **h735_node** (H735, gateway) — 2-bus routing (done) + protected routes (E2E/SecOC), ext-id,
  CAN-FD payloads, and the eth/SOME-IP stack on its Ethernet. *Absorbs* h735_net/someip/doip.
- **h723_node** (H723, canfd_net) — a producer node + IO (GPIO/ADC/PWM). *Absorbs* io_*, h723_*.

Rungs — each folds a feature-set AND retires the matching examples, one reviewable PR:
1. 🔨 **h755_node dual-core** (`#235`, bench-verified) — CM4 co-processor satellite + cross-core
   `[[bulk]]` "model" stream + `bulkperf` (28 MB/s over CAN) + cross-core **CpuLoad** (both cores
   in the frame) + `[shell]` + nvm/persist `DriveMode` + the NM cluster it needs. Fixed two real
   loom2v bugs: a single-thread satellite registered no FBs (ran an empty scheduler) and the
   matching state-struct name mismatch.
2. 🧭 **h755_node two-core trace + xioc signals** — the owner-FB cross-core read shipped (#238), and
   signals cross h755_node's cores both ways (`DynCmd`/`HostLedLevel`/`PtState` down, `DynEcho`/`DynLed`/`DynPt` up;
   on the H755 2026-11-05, see *Owner → satellite signals*) → h755_threadx + h755_m4_app retired
3. 🧭 **h755_node nm + nvm/persist** (nm + persist already landed in rung 1)
4. 🧭 **h723_node IO** (GPIO/ADC/PWM) → retire io_*
5. 🧭 **h735_node protected routes + ext-id + FD payloads** (the `gw_*` examples went into `gateway`
   without it, below)
6. 🧭 **h735_node eth + SOME/IP + DoIP** — incl. a DoIP diagnostic over Ethernet that reads/writes
   the persisted NvM data (e.g. `DriveMode`), tying the networking node to persistence → retire
   h735_net/someip/doip. *Landed 2026-10-02:* DoIP on h735_node (`[doip]`, #338; declared in
   system.toml, #343), SOME/IP on h735_node (a member of `eth_net`, #343), and all three examples retired
   (#342; h735_someip in #348, its E2E receive bench is `h723_someip`'s now). The NvM-backed DID remains

Kept standalone (not features of a running system): `bulk_bench` (host micro-bench), `minimal`,
and `h735_app` — the one bare-metal target (`[target] kind = "baremetal"`), so the single-core
superloop emitter and its P3c-0 trace runner stay built, bench-tested and verified.

Retired without a rung (#340): `h735_io_lamp` (an LED driven from a CAN frame, as h723_node's headlamp is) and
`h735_threadx` (the H735 ThreadX image is h735_node; the
loom2v target tests generate from its config, kept as `tools/loom2v/testdata/threadx_node`). The
CAN shell and the exec-hook trace now run on silicon on the H755 only (h755_node):
no H735 image carries them until h735_node gains a `[shell]` / `[trace]`.

**The rest of the cut, 38 examples to 17**, in four steps, one PR each. The boards forward only
frames whose layout does not change, so signal routes and protected routes stay in PC examples
rather than in h735_node (rung 5):
1. ✅ Removed: `system_bench` (the first multi-node demo, no build;
   `system_full`), `h755_io` (the H755 GPIO node, written by hand), `s32k358_app` (its FBs run
   in `s32k358_threadx`) and `h755_canfd` (a hand-written two-bus echo). No image runs the H755's
   second CAN controller, or CAN-FD on the H755, any more, and the superloop is built for the H735
   alone.
2. ✅ PC examples merged: `gw_*` into `gateway`, which now has every kind of route, the cross-core
   one too, and `system_gw` into `system_fw`; `io_gpio`, `io_adc` and `io_pwm` into `io`; `events`
   and `blocks` into `service`. `trace_demo` is the trace example; `trace_multicore` and
   `trace_comm` are loom2v testdata now, generated and compiled by `trace_ident_test.v`.
3. ✅ `system_io`, `h755_threadx` and `h755_m4_app` folded into `system_full`: the two-node I/O demo is
   h723_node's button and headlamp, with h755_node deciding across the gateway; the two-core stack is h755_node and h755_node_m4.
   `h755_threadx`'s configuration is loom2v testdata (`two_core`), and `scripts/glue_link_check.sh`
   links its extra shapes from h755_node.
4. ⏳ `h755_io_analog` last: h755_node has its analog input, its 20 kHz PWM and its register checks
   (`nodes/h755_node/io_regs_bench.sh`), and it goes once they have passed on the board.

---

## Communication stack

- ✅ **COM TX modes** — cyclic / on-change / on-write, DBC-driven codegen
- ✅ **Routing P2a/P2b** — signal routes (decode → re-encode) and frame routes
  (raw PDU forward) with a full-contract firewall
- ✅ **Protected routing P2c** — E2E (CRC+counter) and SecOC (AES-CMAC) re-protect
  on re-encode, and source-verify on ingest
- ✅ **Extended-id (29-bit)** — `#180`, all 5 driver backends, id-width-exact rx
- ✅ **CAN-FD payloads (DLC>8)** — `#181`, fdcan M_CAN backend (FD DLC-codes/FDF/
  BRS + 64-byte message-RAM elements); **on-silicon H755 FDCAN validation still
  pending the bench**
- ✅ **Signal-route extended destinations** — `#182`, a signal route re-encodes
  into a 29-bit dest frame; candb attribute index keyed by (id, ext)
- ✅ **Cross-core signal routes** (`#199`+P2) — a signal route whose buses sit on
  different cores lowers to an IOC crossing: cfg2v allocates the channel, the source
  bridge publishes the decoded f64, the destination bridge composes + transmits on
  its own channel. Frame routes cross-core are a CONTRACT error (REQ-TOPO-010 —
  a raw PDU is bulk's job). vcan-verified (`examples/gateway`, `RemoteSpeed`); silicon in the
  bench queue
- 🧭 **Target multi-bus comm owner** — per-bus channel + Rx-ISR multiplexed into
  one core's comm thread: built, and the comm thread forwards routes whose two layouts are
  identical. Open: a route that has to transcode, which generation refuses on a target
- ✅ **ISO-TP / UDS** — beyond the boot-loader's request path: the generated diagnostic
  server, on the host so far (see *Diagnostics & variant coding*)
- ✅ **ISO-TP 29-bit addressing** — normal addressing on 29-bit ids (`[isotp] ext`) and normal
  fixed addressing (`addressing = "normal_fixed"`, `sa` / `ta`, priority 6), in the server, the
  bootloader, a gateway's routes and the system model; the id format is part of the identity
  everywhere (docs/can-tp.md §3.8). Run on silicon once: h723_node (H723) on normal fixed addressing,
  application and bootloader, against the CANsub (`isotp-29bit-silicon` in
  requirements/verifications.toml). Not supported: extended and mixed addressing. Open: hardware
  acceptance filters (every controller accepts all ids today), and a committed example or bench
  suite on 29-bit ids — every one uses 11-bit ids, so the silicon run is not repeated by `make hwtest`
- ✅ **Wide cross-core signals** (`#211` — the derivation rung; **REQ-INV-006
  itself stays draft/covered**, closing only when the silicon review signs off) —
  a cross-core signal carries 1..16 u32 lanes (`xioc_n`), pair cell preserved:
  `bool`/`u8`/`u16`/`u32`/`i8`/`i16`/`i32`/`f32` one lane each, `u64`/`i64`/`f64`
  two (the #212 type decision, user, 2026-11-05; a bus-bound signal still carries
  the comm thread's `bool`…`i32`); layout REQ/ACK handshake makes a
  stale/restarting satellite read as never-fresh, never as cross-talk. Residue:
  packing several narrow fields per lane + local/remote encode unification
  (**user call**); H755 tear re-run at wide widths bench-queued
  (`wide-xioc-derivation-and-silicon`).
- ✅ **Owner → satellite signals** (built, host-tested, run on the H755 2026-11-05) — an
  owner FB's output, or a frame the owner's comm thread receives, read by a
  satellite FB rides an `xioc_n` channel in the H755's owner-written window
  (`XCORE_OW_*`), gated by an
  owner ack + retained boot nonce committed before the CM4 is released, so a new
  owner boot never shows the previous boot's value. Readers derive from FB `reads`
  (fan-out to an owner and a satellite FB from one writer); the owner's wide read of
  a satellite signal is generated the same way. Shared seams
  `boards/common/xcore_owner.c` / `xcore_sat.c`. `examples/system_full` h755_node:
  an E2E-checked `DynCmd` (status and timeouts included), a lean `HostLedLevel` read on both
  cores, and `PtState` down; `DynEcho`/`DynLed`/`DynPt` back (`test/xcore_h755_node.lua`, 7/7 on the
  bench; a CM7 -> CM4 tear stress at rate is still to run). Not yet, each refused at generation: parameters read on a satellite, faults
  owned by a satellite FB, persisted signals written there, io/eth endpoints in a
  satellite, live DIDs on satellite values (all since built, `docs/fb-placement.md`). The pool, layout handshake, load and trace
  functions the generated code calls (`xcore_pub`/`poll`/`layout_*`/`trace_*`) are in the
  shared files too, one implementation for every two-core board; an image keeps its
  satellite's release (`xcore_clocks_ready`).
- ✅ **Bulk P1 portable core** (`#213`, REQ-BULK-001..003) — `boards/common/bulk.h`
  pool + SPSC descriptor rings, fallible counted loans, host-proven cross-process
  (fork+`MAP_SHARED`); `bulk-ring-silicon` closed on the H755 (`#228`, below).
- ✅ **Bulk cross-core `ecu.toml` surface** (`#225`) — a `[[bulk]]` whose
  producer/consumer sit on different cores is placed in the shared window (each side's part in the
  half of the core that writes it, deterministic
  32 B-aligned offsets, static-checked vs the budget); each image emits the
  pools it is an endpoint of; the cross-partition guard allows cross-**core** and
  rejects same-core cross-partition (host has no backend); `[[bulk]]` schema added.
  **Bulk is an OS-thread/platform job, never an FB** (settled) — the consumer is a
  service thread; until an `osal.bulk` transport exists, bulk termination stays in a
  platform module and the app never touches the pool.
- ✅ **Bulk on-silicon** (`#228`) — `h755_threadx`'s `[[bulk]]` "xfer" (h755_node's `model` now): the M4
  produces seq-tagged 256 B blocks, the CM7 comm thread consumes + verifies. loom2v
  emits per-image service hooks (`xcore_bulk_produce/consume`, like `xcore_trace_service`);
  the platform glue owns the pool. Bench: **rx_bad = 0** over 32k+ blocks (byte-exact,
  no tearing across the AXI fabric) and rx_ok + rx_gap == tx_seq (every attempt
  consumed or a counted backpressure drop). Closes `bulk-ring-silicon` / REQ-BULK-003.
- ✅ **Bulk HSEM doorbell** (`#230`) — the CM4 rings HSEM sem 0 after each publish →
  IRQ125 on the CM7 → the ISR wakes the comm thread, so it drains on publish instead
  of polling. (A plain SW interrupt can't cross cores; HSEM is the H755's inter-core
  doorbell — no IPCC.) Bench: eliminated the backpressure drops (tx_full ~50% →
  ~0.2%). Also extended the shared vector table to the full IRQ range (was truncated
  at IRQ61 — an unexpected high IRQ jumped into `reset_handler`). Since then generated for any
  two-core board from its `BOARD_DOORBELL` (docs/xcore.md "The doorbell"), waking the service or the
  comm thread at the owner's end (run on the H755 and the S32K358, 2026-12-27).
- ✅ **Bulk capability split** (`#231`) — the generated cross-core wrappers are
  role-restricted per image (producer: init/loan/publish; consumer: valid/take/
  release), so a wrong-role call is a compile error.
- ✅ **Application ends of a pool** — a `[[service]]` holds one as `bulk.Tx` or `bulk.Rx`
  ([docs/service-threads.md](docs/service-threads.md)), each call a checked system call where the service
  runs without privileges (run on the H755, 2026-12-27).
- 🧭 **Next bulk rungs** — a generated wake between cores for a service's pool,
  cache hooks, off-chip mapping (ISO-TP / SOME/IP-TP). **The M4-independent-reset race
  is NOT recovered** — unlike a latest-value signal, a bulk pool transfers ownership,
  so there is no safe partial state to re-attach to (decided 2026-07-26). A satellite
  restart shuts the system down instead — see *Fault handling & shutdown*.
- ✅ **Bulk transport benchmark** (`#216`) — `tools/bulk_bench` in `make bench`:
  the ring moves ownership at ~5 M transfers/s (0.3 µs median publish→take,
  pinned cross-core) and ~0.9–6 GB/s payload filled+consumed, vs ~3–10 ms of
  classic-CAN bus time per ISO-TP transfer — "how big before it leaves the chip"
  is now a measured number (classic-scoped; CAN-FD ISO-TP — `[isotp] tx_dl` —
  not measured, not extrapolated).

## Network management & boot

- ✅ **NM** — sleep/wake, NM-gated COM TX, in-sleep NvM flush choreography
- ✅ **An NM member built elsewhere** — `built = false` on a `[[node]]` lets a node this repository
  does not build hold an `nm` allocation (range and uniqueness checked, `[nm]` lowered into its gen
  file): system_full's `mp257_node`, blobly_gw's Linux box, on can_net's cluster. Its remote services
  (`RemoteRequest` to h755_node, `HeadlightState` back from h723_node) are declared; h755_node acting
  on a request is blobly_gw's PLAN step 5.3
- ✅ **Bootloader** — persist + boot chain + S3 + P5 asymmetric auth (Ed25519
  signed images, TRNG-gated 0x29), bench-verified on H755
- 🧭 **Boot P4 dual-bank** · 🧭 **P6 RDP2 lock**

## Diagnostics & variant coding

[docs/diagnostics.md](docs/diagnostics.md) (#286–#288) says what is supported; its §4 records the decisions D1–D8.
The rungs below (R0–R7, and blobly_net's tester rungs N1–N4) are how it was built. The FB sees a port, and the platform does the work;
the FB never calls a service API.

- ✅ **R1 diagnostic server** (#291) — sessions + S3, ISO NRC order, per-DID session /
  security gates, multi-DID 0x22, functional addressing, 0x11, 0x28; one server per node.
  Host only
- ✅ **R1b 0x27 SecurityAccess** (#296) — key via an injected seam (reference key on the sim),
  per-level attempt limit + lockout
- ✅ **R3 receive status** (#297, #298) — `status = "RxStatus"` (never_received / ok /
  timeout / integrity) and the E2E lost count per received signal; E2E's own sender-loss
  timeout, independent of the COM deadline (REQ-E2E-002), on CAN and on the SOME/IP receive
  path (#299)
- 🧭 **R4 faults → DTCs** (#287) — `[[fault]]`, an FB fault port, debounce on the producing
  thread, fault memory + ISO 14229 status byte on the comm thread, operation cycle, 0x19
  01/02/0A, 0x14, 0x85 — on the host; tester rung N2 in blobly_net
- 🧭 **R2 UDS on the target** — the `[isotp]` connection on the ThreadX comm thread, 0x11 with the
  bounded controller drain (landed); the ISO 14229 server configured as `[uds]` with a per-service
  session/security table (#346), reachable over DoIP too (`[doip]`, #338/#345; network state
  changes need DoIP's own unlock, REQ-NET-012, #347); the programming-session handoff's app side
  generated from `[boot]` (0x10 02 answered, then the boot cell and the reset by 0x11's path).
  The bootloader is one platform program built per node from that config (`boot/boot.mk`), and
  every `system_full` CAN node (h755_node, h735_node, h723_node) runs behind its own. A `[doip]` node's
  bootloader is its DoIP entity too (ThreadX + NetX on the stay path, the application's own network
  seam; REQ-BOOT-019), so h735_node is field-updatable over DoIP as well as CAN. Left: the bench runs
  (`test/boot_bench.sh`: handoff → 0x29 → flash → new version, `h735_node-doip` included), and a
  DoIP-only bootloader for a node on Ethernet alone (`h723_someip`)
- ✅ **R5 target COM checks** (built; bench run pending) — rx deadlines, E2E and SecOC checked on the
  ThreadX comm thread by the host bridge's own templates and `com.RxMonitor` (one rule, against a
  reference model), the status and lost count reaching FBs whole through the byte IOC, 0x28 gating the
  comm thread's application frames, NM's sleep a silence (deadlines restart on wake), and
  signal-status faults on the target — `system_full`'s chassis_node → h723_node SafetyCmd, bench suite
  `test/rx_faults_h723_node.lua`
- 🧭 **R6 fault memory on the target** — *R6a landed (#350, 2026-10-02):* `[[fault]]` on a
  ThreadX node, FB-tested faults debounced on the FB thread, the fault memory on the comm thread,
  0x19 01/02/0A, 0x14, 0x85, operation cycle from NM or `cycle = "power"` — run on h723_node's bench
  (`test/faults_h723_node.lua`, 5/5). *R6b built:* the memory persisted in the NvM journal (a status
  image keyed by DTC number + TWO snapshot blocks per fault (A / B: a capture writes the one the committed
  image does not claim, so no claimed block is ever overwritten — twice the snapshot storage in the
  journal), tombstoned when released; the interrupted
  cycle ended at restore; 0x14 durable before it is answered), snapshots from the server's DIDs
  (`freeze`), extended data (occurrence / aging / failed cycles), displacement by `priority` over
  `[fault_memory] entries`, 0x19 03/04/06 on both owners; h723_node persisted (bench suite
  `test/faults_h723_node_persist.lua`, run pending); signal-status faults on the target came with R5.
  Left: faults in multi-thread / satellite partitions, a cycle signal on the target, the incremental flash
  path with 0x78 (§7)
- 🧭 **R7 parameters / variant coding** (#288) — *built:* `[[param]]` on a ThreadX target: read-only
  In fields an FB names in its `reads`, published by the comm thread; one journal record each (block
  id assigned (its DID, never a hash), the record's header stating its structure exactly and by position (count, type per position, a declared version — a same-type reorder needs a version bump), revalidated against the range at restore — out of range → the
  default, the status DID says `reverted`); coded with 0x2E on the `[[did]]` that names it (0x13 /
  0x31 before storage, durable before the answer, on a refusal 0x22 for the journal's space / 0x72 for
  the flash, a repeat writes nothing), read
  back with 0x22; `apply` = next dispatch or next start (comm/param, tools/loom2v/gen_param.v). h723_node
  codes `SteerLimit` (bench suite `test/param_h723_node.lua`, run pending). Left: the host bridge, FBs in
  a satellite partition, 0x78 for a write that waits on flash (§7)
- 🧭 **U1 / U2a routines in the application** — *built:* RoutineControl (0x31) per `[[routine]]`
  (sync or async, stop and results opt-in, fixed records, a gate like a DID's), run by the FB that
  reads its `<Name>Request` and writes its `<Name>Result` through two cells (byte IOC;
  comm/uds routine.v, tools/loom2v/gen_routine.v); responsePending
  (0x78) generic in comm/uds (pending.v): at once, every 4 s, the final answer whatever the suppress
  bit, requests dropped and S3 held meanwhile, a timeout answered 0x22, on CAN and over DoIP (pushed);
  the DoIP gateway forwards each 0x78 (REQ-DIAG-086). h723_node runs a sync and an async routine (bench
  suite `test/routine_h723_node.lua`, run pending), overspeed a sync one (`test/routine.lua`, vcan).
  blobly_net's simulated h723_node serves them too, with no FB behind them (docs/diagnostics.md §5);
  it and the simulated h755_node gave the boards' answer to each of 83 requests, refusals included (2026-12-27).
  Left: a routine's FB on a satellite core or in a multi-thread partition (REQ-PLACE-013), and start
  records over 19 bytes on a `[doip]` node (the push slot, 24)
- 🧭 **U2b input/output control in the application** — *built:* InputOutputControlByIdentifier (0x2F)
  on a live signal's `[[did]]` with a `control` (parameters 01/02/03 opt-in, 00 for every control; a
  session and level gate no weaker than the DID's read): the tester's value replaces the FB's where
  the node encodes the signal into its CAN frame, on the thread serving the server — no FB sees it
  (comm/uds io_control.v, tools/loom2v/gen_ioctl.v); returned on a session entry, a reset and a
  relock, which also stops the routines its level gated; a target's `diag_io_ok` seam may refuse
  with 0x22. h755_node controls VehicleSpeed and a CM4 signal (bench suite `test/ioctl_h755_node.lua`),
  overspeed controls WarnLamp (`test/ioctl.lua`, vcan). blobly_net's simulated h755_node serves its
  controls too. Left: a control of a multi-field signal (controlEnableMask), and the application seam
  on the host bridge

## Drivers & IO


- ✅ **CAN port ABI** — socket (host), fdcan (M_CAN bare-metal), ST-HAL, CanIf
  (AUTOSAR); format flags for FD + extended id
- ✅ **IO** — GPIO + ADC + PWM, silicon-verified; `make hwtest` on-target group
- ⏭️ **sthal / CanIf FD** — carry the FD flag through the HAL + AUTOSAR backends
  (fdcan done on this branch)

## Ethernet middleware

- ✅ **SOME/IP P1** — codec/schema + codegen, E2E on silicon (H735 NetX; with the pre-Profile-1 E2E format — the P01 wire awaits a bench run)
- ✅ **SOME/IP in the system model** (`#248`) — a `[bus.*]` declares its **carrier**:
  `can` (frames, a `dbc`) or `someip` (a service's events, a `service` + `version`).
  Membership follows the wire: CAN by shared `interface`, someip **explicit** (a node
  names the bus, and its `[someip]` endpoint is held to the system's contract).
  syscheck checks writers/reachability on a someip bus like any other.
- ✅ **A SOME/IP node as a system node** (`#245`) — its bus, `[someip]` endpoint, signals and
  events declared in `system.toml` and lowered by sysgen as a CAN node's are (`system_full`'s
  h735_node; the H723 node it was built with, `telem`, is `examples/h723_someip` now).
- ✅ **SOME/IP P2 rx** (host-proven, docs/someip.md) · 🧭 **tx-mode harness** · 🧭 **loom2v eth integration**
- ⏭️ **Ordinary networking from an application.** Today an FB can only emit a
  ≤64 B latest-value signal on an eth bus; everything else is platform glue
  owning a socket in `main.v`. That is the wrong line. **Streaming UDP, a TCP
  connection, and an app-initiated SOME/IP request/response are ordinary things
  an application does** — they should be first-class and config-declared, the way
  a signal is. Sending a **raw L2 Ethernet frame** is the genuinely special case
  and may stay special. Concretely missing: an app-facing stream/datagram
  endpoint kind, a target-side RPC *client* (we serve, we don't call), payloads
  past the 64 B PDU bound on the signal path, and dynamic peers (the peer is
  static config today). Must land without breaking the isolation rule that keeps
  FBs driver-free and testable — the endpoint is declared, the socket stays in
  the platform. See [docs/um/move-data.md](docs/um/move-data.md).

## Multi-node & platform

- ✅ **Dissolution P1/P2b** — `system.toml` composes nodes; sysgen/syscheck
  cross-node validator; multi-DBC gateway runs on two vcans
- ✅ **Multi-image (AMP)** — `[[partition]] image=` generates the satellite; cross-
  core signals as xioc slots; H755 CM4 bench-verified
- ✅ **On-silicon multi-node** (`examples/system_full`, `#224`) — h755_node (H755) +
  gateway (H735) + zone (H723), all three real ThreadX images from one `system.toml`,
  bench-verified: the H735 gateway forwards 3 layout-identical routes across two
  FDCAN buses (raw copy + id remap), closed loop observed on both buses. A new
  `boards/h723` + a `.blobnet` monitor project ride along.
- ✅ **Gateway/board hardening** (codex #224 re-review) — mostly landed: NM-gate on the
  gateway forwards (`#226`), effective destination-cadence validation + `boards/h723`
  bonded-pad map (`#229`), and the HSE-fallback path now HANGS rather than reprogramming
  SysTick (`#229`, see *Fault handling & shutdown*). Deliberately NOT done: recording
  thread switches (`-DTRACE_SWITCHES`) on the system_full nodes that don't enable `[trace]`;
  it would only waste cycles firing into an undumped ring.

## Fault handling & shutdown

**The fault model is decided — a fault resets the ECU** (2026-12-01); the paths below are being
brought in line with it. Decisions made and questions still open:

- 📝 **Lifecycle across cores** — draft requirements for startup, sleep, wake, shutdown and
  reset on any number of cores (REQ-ECU-006..030 in `requirements/ecu.toml`, under
  SYS-REQ-LIFE-004/005): one ECU manager decides, every core acknowledges each transition, and a
  board supplies only the command channel, core release and core low power. Decided 2026-12-01:
  a core other than the manager's uses only low-power modes that keep its state (REQ-ECU-030),
  and the requirements stay draft until each step lands. The steps, one PR each:
  1. ✅ `ecu.Coordinator` and `ecu.Participant` on the host (`ecu/coordinator.v`): N
     participants, the manager's own core among them, command and acknowledgement, a timeout
     naming the cores, the abort rule (`is_abort`), exactly-once by identity and seq, a new
     identity per wake; the mode rule is one function (`decide`) that `Lifecycle` shares; a
     random-interleaving model test at 1, 2, 4 and 8 cores.
  2. ✅ The link (`ecu/link.v`, `boards/common/xcore_owner.c` / `xcore_sat.c`,
     `tools/loom2v/gen_life.v`): an owner-written command cell and an acknowledgement cell per
     satellite core, as `xioc_n` channels in SRAM4 on the H755 (`ecu.MemLink` in process, which
     the host tests drive and step 3's host loop will); the
     owner nonce as the identity, carried by the clocks-ready release; the owner steps the
     coordinator on its comm thread (else its first FB thread) and every satellite serves it from its
     first thread, so startup completes and Run is commanded once both cores have acknowledged, each
     after all its FB threads have done their init — bench-verified
     on h755_node across a reset (a new nonce, the same again under it). `[lifecycle]
     transition_ms` is the transition time. The demand keeps the ECU in Run until step 3.
  3. The generated main loop driven by the coordinator: prepare-sleep, demanded once NM is in bus
     sleep and no diagnostic session is open, replaces the flush on the NM edge. Every core
     acknowledges, and the core holding the journal then writes every core's persistent data and
     acknowledges itself; the erase follows, before Sleep is commanded. FBs and outputs carry on
     until step 4; h735_node holds its SOME/IP events. Host-tested with system_full. Design decided
     2026-12-02 ([docs/lifecycle.md](docs/lifecycle.md)). Built so far: the manager on every image
     that can sleep (a one-core NM node at n = 1, no cell) and the write's rules (`write_due`,
     `unwritten`).
  4. Low power through the board seam (core low power, arm wake sources): H735/H723 Stop mode
     with CAN wake first, then the H755 (the CM4 in a state-keeping mode, the CM7 last);
     bench-measured.
  5. Reset and supervision: ECUReset and power-down through the orderly path, a failed transition
     too. (A silent core resets the ECU: the watchdog, below.)
- ✅ **Clock bring-up fault** (`#229`) — `board_clock_fault()` HANGS deterministically (SWD reads
  the PC + RCC/PWR). An ECU on the wrong clock has already violated its real-time timing, and the
  FDCAN kernel clock rides the same HSE, so "limp to stay diagnosable" doesn't hold.
- ✅ **No reset of the M4 (satellite) alone** (decided 2026-07-26: *no recovery*) — a bulk pool is an
  ownership transport with no safe partial state to re-attach to (unlike a self-healing latest-
  value signal), so whatever ends the satellite takes the whole system down: a **system reset of
  both cores**, cold-start. The mechanism (2026-12-27): it resets the chip itself when it crashes or one of its
  threads hangs, and the CM7 watches a word it moves in SRAM4 for the rest
  ([docs/watchdog.md](docs/watchdog.md#two-cores)). No option bytes.
- 🧭 **HSE-CSS** — arm the Clock Security System so a *runtime* crystal loss lands in the reset
  path instead of a silent HSI downgrade. Touches the shared NMI
  vector; not bench-verifiable without physically killing the crystal.
- ✅ **A crash is recorded and resets the ECU** — a processor fault, a V panic or an unhandled
  interrupt, on any core, writes a record that survives the reset; the next start reports it as a DTC
  and a data identifier ([docs/lifecycle.md](docs/lifecycle.md#a-crash)). Run on the simulated board;
  not yet on a real one.
- 🔨 **Memory protection** (decided 2026-12-25) — seven steps, one PR each, the record above the
  first ([docs/memory-protection.md](docs/memory-protection.md)).
- ✅ **A watchdog for hung ECUs** (decided 2026-12-27) — built in three steps
  ([docs/watchdog.md](docs/watchdog.md)): one core's threads judged in the kernel tick,
  a hang recorded like a crash, the hardware watchdog behind it; the second core, which judges its own
  threads and is itself watched by the main one; and an ECU that crashes or hangs at every start, whose boot
  manager stays after three failed starts and tries again once a minute
  ([docs/bootloader.md](docs/bootloader.md#an-application-that-cannot-start-req-boot-021)). Run on the H723,
  the H735, the H755 and the S32K358; off on h755_io_analog, which has not run with it.
- ✅ **The ECU fault model** (decided 2026-12-01) — a fault resets the ECU. A bring-up fault
  before the watchdog runs (the clock fault above) still hangs for SWD; the lifecycle
  requirements supervise only once the watchdog has started (REQ-ECU-014).

## Observability

- ✅ **Trace** — config-driven trace as a COM module; ThreadX thread/ISR capture;
  dumped over FDCAN (never semihosting in the data path)
- ✅ **Cross-core time correlation** (`#186`, REQ-TRACE-011) — a satellite core's dump
  block carries its measured clock offset + error bound, so a multi-core swimlane is
  one timeline instead of several. Measured per dump on the existing dtrace round
  trip; H755-verified at +49.7 ms, ±<1 ms
- ✅ **CAN shell** — 0x7F0 command channel + GUI panel

---

## Hardware bench

| Board | Role | Debug | CAN | Notes |
|-------|------|-------|-----|-------|
| STM32H755ZI-Q | h755_node (AMP CM7+CM4) | ✅ up | ✅ FD Click | FD payload validation target |
| STM32H735G-DK | gateway | ✅ up | ✅ on-board | 25 MHz FDCAN kclk |
| STM32H723 | zone | ✅ up | ✅ FD Click | echo silicon-validated (`#184`), 8 MHz kclk |
| PCAN-USB | host bus view | — | 🔨 `can0/can1` | passwordless bring-up via `blobly-can` |

`openocd` 0.12 segfaults with the STLINK-V3s → use `st-flash` (by `--serial`).

---

## Immediate (the away window, from 2026-07-23 — **no silicon access**)

The user is travelling: work must close on **host/sim alone** (vcan, fork/mmap AMP,
CI). Done since the last revision of this section: on-silicon driver validation
(`#184`, FD-without-BRS finding recorded above), and **CI exists now** — `#189`/`#190`
gate unit tests, `make lint`, `make check`, `make trace-check` (with the drift check)
and the example e2e tests on every PR and on pushes to `main` (the workflow's push
trigger is main-only; feature branches are gated via their PR).

**Host-only queue: CLEARED (2026-07-24).** Cross-core signal routes ✅ (now
`examples/gateway`'s), wide remote signals ✅ (`#211`), bulk P1 ✅ (`#213`) + measured
(`#216`), the full blind-merge codex backlog worked through (`#203` → 10 PRs
merged), CI hardened twice over (`#209`/`#215`). Remaining host items wait on
**user calls**: `#191` (trace raw-mode restore — also unblocks the
`trace_comm`/`trace_multicore` builds the CI gate skipped) and `#212` (its lane-type half
decided 2026-11-05; the packing / encode-unification half remains).

**Bench queue (on return):** xioc-route silicon check (H755); wide-width tear
re-run + layout REQ/ACK handshake on silicon (`wide-xioc-derivation-and-silicon`);
CM7 → CM4 down channels — `test/xcore_h755_node.lua` passed 2026-11-05; still to run: a
tear stress at rate and the latency stamps;
bulk ring on silicon (`bulk-ring-silicon`); FD data-timing harmonization; canif
FD recv-flag; target multi-bus comm owner → the **3-node silicon run**
(H755+H735+H723, all wired); REQ-TRACE-011 silicon sign-off.

Public-repo gate: **cleared** — `blobly_net` is MIT from its initial commit
(relicensed 2026-07-22, history rewritten), so the site/docs are unblocked.
