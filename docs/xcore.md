# xcore — the cross-core coordination layer

> **Naming note.** This subsystem was called `duo` (a cute "two cores" tag). It is being renamed
> to **`xcore`** — cross-core, matching `xioc` (the cross-core IOC channel, which lives *under*
> xcore). Where this doc says `xcore_*` / `XCORE_*` / `xcore.h`, the tree may still say `duo_*` /
> `DUO_*` / `duo.h` until the mechanical rename lands; the design is what's described here.

xcore is everything two cores need to cooperate on an **AMP** part (one chip, independent kernels
per core — e.g. the STM32H755's Cortex-M7 "owner" + Cortex-M4 "satellite"). It is *not* a message
bus: it is a fixed shared-memory map plus three boot handshakes, and on top of those a small set of
single-writer/single-reader primitives (signals, bulk, trace, load). One generator run
(`ecu.toml` → loom2v) emits **both** images, so the two sides are matched by construction.

The whole layer lives in one reachable-by-both, **uncached** region: the H755's D3 **SRAM4**
(`0x38000000`, 64 KB). D-caches are off by policy, so plain `volatile` accesses are coherent with
no cache maintenance — see [multicore-perf.md](multicore-perf.md) for why (and why it costs the
bulk path nothing: the payload must be non-cacheable regardless).

## The shared window

`boards/common/xcore_map.h` is the one source of the layout, for every two-core board: a board's `xcore.h`
says where the memory is and includes it. Both images compile it, and neither core's linker claims a byte.

The window is **two halves of 32 KB, one per writing core**. The owner writes the first and the satellite
reads it; the satellite writes the second. So no word has two writers, and one region of a memory map is
enough to close the other core's half for writing, as the H755's CM4 and the S32K358's CM7_2 have it
([memory-protection.md](memory-protection.md#between-two-cores)).

What the owner writes:

| offset | region | purpose |
|-------:|--------|---------|
| `+0x0008` | clocks-ready (`CLKR`), and `+0x000C` its identity (the releasing boot's owner nonce) | release the parked satellite (handshake #1), and the boot it takes part in the lifecycle under |
| `+0x0010` | layout **REQ** (owner boot nonce) | matched-images handshake #2 |
| `+0x0200` | the two-core **trace**'s request | arm, or freeze and snapshot |
| `+0x0C00` | a board's bench-only control cells | bulkperf's trigger |
| `+0x0F00` | a board's crash records and boot cells, where it keeps them here (`bootmap.h`) | [lifecycle.md](lifecycle.md#a-crash) |
| `+0x1000` | owner **ACK** (`ack(nonce ^ LAYOUT_ID)`, 0 = retracted) | matched-images handshake #3 |
| `+0x1004` | owner boot **nonce** (retained, odd, new per boot) | " |
| `+0x1020` | lifecycle **command** (an `xioc_n` channel, 4 lanes) | the ECU manager's command to every core |
| `+0x10A0` | owner window channels (`OW`, to `+0x2000`) | **down** signals and queues (owner → satellite) |
| `+0x2000` | the owner's parts of the **bulk** pools (24 KB) | the blocks it fills, and how far it has taken the others |

What the satellite writes:

| offset | region | purpose |
|-------:|--------|---------|
| `+0x8000` | the identity of the clock release it took | a release is taken once |
| `+0x8004` | its sign of life: one more at every tick that finds its threads well | the [watchdog](watchdog.md#two-cores) |
| `+0x8014` | layout **ACK** (`req ^ LAYOUT_ID`) | handshake #2 |
| `+0x8018` | its boot **epoch** (retained, ++ per boot) | restart-unique sequence seeds |
| `+0x8020` | IOC pool `xioc_t[N]` | cross-core **signals** (`{u32, u32}`, the pair cell) |
| `+0x8200` | the two-core **trace**'s answer, its records from `+0x8220` | |
| `+0x8C10` | **load** slots (`u16[8]`) | per-core **CpuLoad** |
| `+0x8C20` | **busy** slots (`u32[8]`: share, publish count) | each core's total load, for `ps` |
| `+0x8C40` | lifecycle **acknowledgements** (an `xioc_n` channel per satellite core 1..7, 3 lanes) | each core's acknowledgement of the ECU manager's command |
| `+0x9000` | wide-signal window (`XW`, 4 KB) | every other signal and queue: a **word** for one lane, an `xioc_n` ring above |
| `+0xA000` | the satellite's parts of the **bulk** pools (24 KB) | the blocks it fills, and how far it has taken the others |

One thing is in the first half whichever core writes it: the record a core leaves when it crashes. It is
written with the memory map off.

The two images go together: flash both when this map changes. An owner and a satellite of different
builds find each other's half where the other build had something else, and the handshakes below keep
every cell shut.

### The doorbell

A satellite interrupts the owner when it has moved a buffer of a pool the two share, or a frame of the
bus it drives ([multi-image.md](multi-image.md) "A bus on the second core"), so what waits at the
owner's end runs at once and not at its next look. The board supplies the interrupt and the
generator the rest:

- **The board** names one file, `BOARD_DOORBELL` in its `board.mk`, with three functions
  (`boards/common/xcore_api.h`): `xcore_doorbell_open` (it can be rung), `xcore_doorbell_arm` (a ring
  interrupts the owner) and `xcore_doorbell_ring`. Each part uses the interrupt it has: the H755
  releases HSEM semaphore 0, which is IRQ125 on the CM7 (`boards/h755zi/doorbell.c`); the S32K358 raises
  message unit 2's general-purpose request, which is IRQ204 on CM7_0 (`boards/s32k358frdm/doorbell.c`); on the PC's
  board it is a line of core 0 (`boards/linux/doorbell.c`). A board that names none gets
  `boards/common/doorbell_none.c`, which does nothing: the owner then finds a block at its next look.
- **The generator** calls them where a node has such a pool or such a frame: open before the satellite is released, arm
  once the kernel has the services' wake cells, and a ring after each `bulk_<pool>_publish` or
  `_release` on the satellite, and after a `_take` that gave a buffer back for its length; for frames, one ring for all a pass moved. A satellite's C that works on the pool itself rings itself
  (`examples/system_full/nodes/h755_node_m4/m4_glue.c`).
- **The handler** calls the generated `xcore_doorbell_rung`, which wakes every service that holds an end
  of a shared pool, and the comm thread where the owner's end is platform code or a frame crosses. The ring says nothing
  about which pool moved: a service whose pool did not looks once and waits again.

The ring carries no data and may be lost or merged with another; the pool is the only truth, and the
owner still looks by itself (a service every 100 ms). There is no doorbell the other way: a
satellite's end is its platform code's, which runs each pass. `g_doorbell_rung` on the satellite and
`g_doorbell_taken` on the owner count them, for a look over SWD.

### On the S32K358

The map is the same one, `boards/common/xcore_map.h`, in the first 64 KB of that part's
window: **SRAM_2** (`0x20480000`, 256 KB), which neither core's linker claims. The owner is CM7_0
(the lockstep pair), the satellite CM7_2. What differs is underneath:

- The satellite is not parked on the clock release as the H755's CM4 is: it does not run at all
  until the owner starts it (`board_core2_start`, MC_ME), and the owner writes the release first.
- The doorbell is the general-purpose request of message unit 2 (`boards/s32k358frdm/mu2.h`), not an HSEM
  semaphore. The unit has two sides, each a block of registers of its own: CM7_2 raises the request on side B,
  CM7_0 takes and clears it on side A, and neither reaches the other's ([memory-protection.md](memory-protection.md#the-second-core-of-the-s32k358)).
  The unit has one such request, so what CM7_2 asks besides, CM7_0's restart of the chip
  ([lifecycle.md](lifecycle.md#a-crash)), goes through a transmit register and interrupts on another line, 203,
  which CM7_0 has in every image that starts CM7_2. On the bench since 2026-12-27, both. The bring-up used MSCM's core-to-core interrupts ([s32k358.md](s32k358.md#pr-3-bench-results)), whose block
  also routes every interrupt of the chip, which is why CM7_2 no longer has it.
- The D-cache is off on both cores, as on the H755, so the cells need no cache maintenance.
- The part has no load/store-exclusive instructions. xioc is plain stores, so the channels are
  unchanged; `scripts/check_exclusives.sh` holds both images to it.

The map's user is `examples/s32k358_threadx` (the owner, CM7_0) with
`examples/s32k358_cm7_2_app` (the satellite, CM7_2), both generated from one `ecu.toml` and
linking `boards/common/xcore_owner.c` and `xcore_sat.c` as the H755 pair does. The board adds one
file, `xcore_release.c`: the owner's `xcore_clocks_ready`, which writes the layout request and
the clock release and then starts CM7_2. The three handshakes below run on it unchanged; the
bench reads them, and each core's check of what the other publishes, over SWD
([s32k358.md](s32k358.md)).

`boards/linux/xcore.h` is the same map once more, at `0x40000000`, where the board maps one piece of shared
memory into each core's process ([threadx-linux-port.md](threadx-linux-port.md)). Its users are
`examples/linux_two_core` and, for its bench tests, the H755's `h755_node`.

## Three handshakes

All three exist because **SRAM4 is retained across resets** — a naive shared cell can carry a previous
boot's value into the next one.

**#1 Clocks-ready — releasing the satellite.** On the H755 only the owner brings up the PLL. The
satellite parks in `xcore_wait_clocks()` until the owner writes `CLKR` (after `board_clock_init`),
so the satellite's SysTick is set against the *final* HCLK, never the 64 MHz boot clock. The owner
emits this from its generated `boot()` whenever it owns a satellite — so a shared `main.v` (a
system_full node) releases its satellite without hand-written glue.
The release is **taken once** and carries the owner nonce (`xcore_clk_release` /
`_take` in `boards/common/xcore_map.h`): the satellite notes the identity of the one it took in its own half
and waits for another after that, and it binds that identity only while the owner window's gate is open for
exactly that boot, else 0 (`xcore_sat_boot`). A new owner boot retracts what stands at its start
(`xcore_owner_begin`), so no release of an earlier boot is taken after that point.
*Known limit:* SRAM4 survives a reset, so a reset between the owner's release and the satellite's
take leaves `CLKR` behind. A `[boot]` node's boot manager retracts it as its first act, and any other
owner in `xcore_owner_begin`; in the moments before that the satellite can leave the wait before the
owner re-runs `board_clock_init`. It then binds the earlier boot's identity, so its startup fails naming
it. That is the warm-reset problem (see Boundaries, and [lifecycle.md](lifecycle.md)).

**#2 Layout REQ/ACK — matched images.** Two SPSC cells, one writer each (a single shared cell had
both cores writing it — a real bug). The owner bumps a **retained boot nonce** (REQ) at boot,
invalidating every prior acknowledgement. The satellite, after initializing its channels, writes
`ACK = REQ ^ XCORE_LAYOUT_ID`, where `LAYOUT_ID` is an FNV-1a hash of the *whole* slot/offset/schema
map (generated into `xcore_gen.h`). The owner trusts no cross-core read until `ACK` matches. A
stale or differently-built satellite therefore reads as **never-fresh**, never as slot cross-talk
(signal A's bytes surfacing as signal B). The satellite zeroes ACK first thing at boot, so polling
stops while it re-inits.

**#3 Owner ACK — the down direction.** The same gate, mirrored, for what the owner writes. The
owner's generated `boot()` retracts its ACK, bumps its own **retained odd nonce**, initialises every
owner → satellite channel with a sequence seed derived from that nonce, and only then commits
`ACK = ack(nonce ^ XCORE_LAYOUT_ID)` — all before it releases the satellite's clocks, which it does
last, once every restore (a parameter's among them) has published (`boards/common/xcore_owner.c`). The satellite's reader checks the ACK on **every read**: a
retracted or mismatched ACK reads as the port default, and a changed owner nonce resets the
reader to the default, so a new owner boot never shows the previous boot's value. A boot manager
that stays for programming retracts this ACK too (`boot_park_satellite`).

**A match says which build, not that the core is well.** A core that has gone wrong can write anything
into the memory the two share, and the other core's MPU does not see it (the H755's CM4 is held to its own
half by [its fence](memory-protection.md#the-helper-core), and can still fill that with anything). So a number read from there is never an address, a count or a size until it has been checked:

| read from the window | what the reading side does with it |
|---|---|
| a channel's width | compares it with its own, from its build; the writer never reads it |
| a queue's head and tail | uses them only where a push and a take could have left them. Otherwise what was waiting is given up, each side puts right the one it writes, and the next event says that something was lost |
| a pool's buffer number and length | passes over one that is not the pool's, and counts it ([service-threads.md](service-threads.md#where-a-pool-can-sit)) |
| a CAN frame that crosses whole | asks for the id, the format and the exact length (the owner), or sends none that is longer than its data (the satellite) |
| `bool`, a receive status | anything but 0 is true; a status that is none reads as never received |

And no thread takes more from a queue in one pass than the queue holds, so the other core cannot keep it
there. A wrong word that names a build or a boot (the handshakes above, and the boot in a queue) is not
put right: what it guards stays shut until the core that writes it starts again. Wrong content that
looks right is not found: where a value matters, it needs a check of its own, as end-to-end protection
is for a frame (REQ-EVQ-009, REQ-MPU-017, REQ-BULK-004).

## The primitives

- **Signals (`xioc`).** Plain-store, sequence-stamped slots (`boards/common/xioc.h`): the writer
  stamps a sequence, writes the payload, re-stamps; a torn read keeps the last good value. `ioc.h`'s
  exchange-based triple buffer is **not** cross-core safe on this fabric (LDREX/STREX doesn't
  arbitrate across cores here — 162/200k torn reads measured before this design). The direction
  comes from where the FBs sit, never from config: a signal **produced on a satellite** derives an
  up channel — a `{u32, u32}` one a pair slot (`xcore_pub` / `xcore_poll`; the pool holds
  `XCORE_IOC_N` = 4, and a fifth rides the window), any other one in the `XW` window; a signal
  **produced on the owner** (an owner FB's output, or a frame the comm thread receives) that a
  satellite FB **reads** derives a down channel in the `OW` window. Readers come from the FBs'
  `reads`, not the signal's `to`, so an owner FB and a satellite FB may read one signal — its one
  writer feeds both.
- **Small signals (one word).** A signal of one lane (up to 4 bytes) is one aligned word plus a
  byte that says it was ever published, in either window: a 32-bit load or store cannot tear, so it
  needs no slots and no sequence. 5 bytes, where a ring of one lane takes 64.
- **Wide signals (`xioc_n`).** The rest ride size-proportional rings behind the words in the same
  window; per-signal offsets are generated and
  static-checked against the budget. Same plain-store discipline; a mismatched writer reads as
  never-fresh (the layout handshake again).
  A field takes one u32 **lane** (`bool`/`u8`/`u16`/`u32`/`i8`/`i16`/`i32`/`f32`; signed as two's
  complement, `f32` by its bits) or two (`u64`/`i64`/`f64`, low word first); a channel carries
  1..16 lanes and is copied whole under its sequence stamp, so a 64-bit field never tears. The
  reader state lives in the reading thread's own state struct, so any number of reader threads is
  safe (the owner reads a wide up signal the same way).
- **Event queues (`xevq`).** A queued signal (`queue = N`, [communication.md](communication.md)) between
  the cores is `boards/common/evq.h`'s ring in two pieces (`boards/common/xevq.h`), because each window
  has one writing core: the **ring** in the sender's window, and the reader's **end**, 16 bytes with how
  far it has taken, in the reader's. They lie behind the window's other channels; the offsets, the depth
  and the event's fields are part of the layout id, and neither side reads a ring whose window's gate is
  shut. A queue costs 16 bytes plus, for each event it can hold, the event and 4 bytes, rounded up to 64,
  and the end: eight events of 4 bytes are 128 + 16 bytes. **Restarts:** a sender that boots makes an empty ring
  under a new boot identity, and an end that names another boot counts as nothing taken, so no old
  position is held against a new ring; a reader that boots goes on where it was, and what was sent
  meanwhile waits for it up to the depth. The other core is not woken: a handler runs at its thread's
  next tick. One thread sends and one handler reads, as in every queue. `tools/xioc/xcore_queue_test.v`
  runs both boards' own C, and `examples/linux_two_core`'s test two images that queue events both ways on the
  PC; no board has run it yet. A frame between a satellite's bus and the owner
  crosses in the same rings, a comm thread at each end. The owner asks before it builds one
  (`xcore_oq_room`), as it asks a controller: the satellite says each pass, in the end's fourth word,
  whether its bus takes a frame now (`xcore_oq_taking`), so none is built for a bus that is off.
- **Down writers.** A received signal is written by the comm thread, as every field with its
  `RxStatus` included, on receipt and, for a frame with a deadline, on timeout. An owner FB's output is written by that FB's thread. The owner allocates its IOC and
  byte-IOC cells only for owner readers.
- **Bulk.** A `[[bulk]]` whose producer and consumer sit on different cores places its SPSC pool
  (`boards/common/bulk.h`) in the shared window instead of the image's own arena, so both images address
  the same bytes. A pool is two parts, one per writing side, and each lies in the half of the core
  that writes it (`xcore_bulk_own()`, `xcore_bulk_sat()` in `xcore_owner.c` and `xcore_sat.c`). Ownership transfer, fallible counted loans, a doorbell (above). ~33 MB/s cross-core on the
  H755 at 256 B blocks (the CM4's uncached D2→D3 store bandwidth is the wall, not the ring). See
  [bulk-transport.md](bulk-transport.md).
- **Trace.** A two-core dump handshake: the owner posts arm/snapshot requests in the trace cell,
  the satellite's loop services them and acks with a mid-exchange `svc_us` stamp so the two cores'
  independently-clocked records land on one timeline (the measured offset + error bound). See
  [trace-multicore.md](trace-multicore.md).
- **The lifecycle** (the whole start, sleep and reset sequence on one core and on several:
  [lifecycle.md](lifecycle.md); a one-core NM node runs the same manager with no cell). The ECU
  manager (`ecu.Coordinator`, on the owner) commands each transition —
  startup, Run, and in later steps prepare-sleep, sleep and shutdown — to every core and completes
  it once each has acknowledged (REQ-ECU-009/010); `ecu/link.v` encodes a command as 4 lanes
  {boot, wake, seq, mode} and an acknowledgement as 3 {boot, wake, seq}. The command channel sits in
  the owner-written window behind its gate, initialised by `xcore_owner_begin` (so a retained
  command never reads); each satellite writes its own acknowledgement channel (`xcore_life_ack_pub`),
  read by the owner's comm thread (`xcore_life_ack_read`). The **identity** of a startup is the owner
  nonce: the manager's boot is `xcore_owner_nonce()`, and the clocks-ready release carries it — the
  owner writes it beside the magic (`xcore_clk_release(id)`), retracts it at its next boot's start, and
  a satellite binds its participant to the identity of the release it took (`xcore_sat_boot`, right
  after `xcore_clk_take`; none for a release it has not taken or one a later owner boot retracted, and
  only while the window's gate is open for that boot). So clocks-ready is the general release, and an
  acknowledgement of an earlier boot, still in a retained cell, is ignored (REQ-ECU-016). The owner
  publishes startup just before the release and times it from the manager's thread (its comm
  thread, else its first FB thread), once that thread's own init is done, stepping at once: the
  ThreadX low-level init clears the cycle counter `board_now_us` reads, so a time taken in `boot()` is
  on another timeline. While a transition is live (`Coordinator.waiting`: pending, not failed) the
  comm thread wakes every tick. Each core acknowledges startup only once every FB thread on it has
  done its init and reached its loop (one flag per thread, `g_life_up_<thread>`), so Run follows every
  core's init (REQ-ECU-017); the io, eth and display threads are not counted. The owner's own
  core is a participant too, taking the command directly (`ecu.MemLink` is the in-process link for
  cores that share an address space; the host tests drive the coordinator over it). Generated by
  loom2v (`tools/loom2v/gen_life.v`); `[lifecycle] transition_ms` is the time a transition may take.
  An owner of a generated satellite has its partitions on core 0 and its generated satellites on
  cores 1..n (a participant's index is its core); an owner whose satellite is hand-written
  (`external = true`) runs no manager, and that core takes part in no transition. The fixed cells are part of the layout id, so an
  image built against another map is never trusted. What a failed transition does — a reset — is
  ROADMAP step 5; until then it is latched in `g_life.failed`, read over SWD. Bench-verified on 
  h755_node (its `bench_test.sh`, step 6).
- **CpuLoad.** Each satellite publishes its per-mille scheduler load into its load slot every tick;
  the owner reads the satellite slots into the CpuLoad frame, so telemetry reports **every core**,
  not just the owner's. The satellite zeroes its slots before it notes this boot's release as taken, and the
  owner reads one only after that (`xcore_load_get`), so an absent core reads 0 rather than retained garbage.
- **Busy share.** CpuLoad counts the scheduler's handlers; the busy share is the whole core —
  every thread and every ISR that calls the hooks (SysTick, the CAN receive interrupts, the
  doorbell), added up by ThreadX's execution-change hooks
  (`boards/common/trace_hooks.c`) in cycles over a 1 s window, as basis points (0.01 %).
  The owner's comm thread closes its window each pass, a satellite's first thread each tick and
  publishes its share into its busy slot with a publish count (`xcore_busy_pub`). The owner notes
  every slot's count before releasing the satellite and, each time its own window closes,
  takes a core whose count did not move as not reporting, so a core that never reports or stops
  prints as not measured rather than as its last share. The shell's `ps` prints this core's busy
  and ISR shares over the window it measured, each reporting satellite's busy share, and per thread
  its share (a thread past the recorder's 8 ids is in the total, not broken out). An ISR that does
  not call the hooks is charged to the thread it interrupted.

## How the generator wires it

`has_satellite(m)` (any `[[partition]]` with `image = <dir>`) drives everything: loom2v emits the
satellite image, the owner's `boot()` release call (preceded, when there is a down channel, by
the owner-window bring-up of handshake #3), and the `xcore_gen.h` contract (`LAYOUT_ID` + the slot
map, the down channels' `XCORE_OW_*` offsets included) — the last is written for **every** satellite owner, even a bulk/CpuLoad-only node
with no cross-core signal, because the boot handshake needs `LAYOUT_ID`. Generated code never
includes the board header: it calls the functions of `boards/common/xcore_api.h`, which have one
implementation for every two-core board — `boards/common/xcore_owner.c` (the owner's half: its
window, the layout request, the pair and wide readers, the load slots, the trace handoff) and
`xcore_sat.c` (a satellite's), the board's `BOARD_XCORE_OWNER` / `BOARD_XCORE_SAT`, linked
through the image's `gen/loom_build.mk` (`LOOM_GLUE_SRCS`) when its generated code declares
them. `boards/common/xcore_map.h` is the map they work on. What stays outside them is the release itself
(`xcore_clocks_ready`: the layout request, whatever the satellite needs first, then the release),
which on the H755 is the examples' own C. See
[multi-image.md](multi-image.md).

## Boundaries and known limits

- **Matched images only.** Both images come from one generator run; the REQ/ACK handshake is
  defense-in-depth, not a cross-build compatibility layer. Cross-build skew is *out of contract*.
- **Warm reset is not (yet) safe.** Because SRAM4 is retained, a satellite-only reset (or a
  both-core reset where the satellite boots ahead of the owner) leaves stale state — the pool
  cursors, the `CLKR` flag — that a naive restart would trust. The **decided policy** is that a
  satellite reset takes the whole system down (a system reset of *both* cores), not in-place
  recovery. The clock release now carries the owner nonce, so a satellite binds only the boot that
  released it (#1). The system reset a satellite restart should cause (its mechanism is open) is
  tracked under ROADMAP *Fault handling & shutdown*, not built; bulk is not recovered in place, by
  decision. Until then, do not rely on a lone core restarting cleanly beside a live one. The
  owner-written window is the exception: its reader is gated on the owner ACK and resets on a new
  owner nonce (handshake #3), so a down signal reads as the default across an owner reboot, never
  as the previous boot's value.
- **Platform telemetry uses raw slots, not IOC channels.** The clocks-ready release, epoch,
  trace `svc_us`, and CpuLoad are single-writer/single-reader `volatile` cells, deliberately *not*
  routed through an `xioc`/OSAL channel. They are platform plumbing, not application signal data
  crossing a partition boundary — the same call as "bulk is not routed through IOC"
  ([memory-protection.md](memory-protection.md) draws the line). Application data crossing cores
  goes through `xioc`/bulk; platform state uses the map.
- **One owner, N satellites.** The map assumes a single owner core arbitrating. No channel runs
  satellite to satellite: a value reaches another satellite only through an owner FB that reads it
  and writes a signal of its own, which goes down.
