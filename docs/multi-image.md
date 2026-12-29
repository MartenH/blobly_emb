# Multi-image generation — one ecu.toml, an image per core

> **Successor:** [multi-node.md](multi-node.md) lifts this one-config-many-images idea to a system of ECUs on a shared bus — the same transport-derivation, one rung lower (cross-node = a bus frame).

> Design + phase log for the multi-image emitter (2026-07-13). Prereqs all shipped and
> bench-proven: xioc (the cross-core SPSC channel, boards/common/xioc.h), external
> partitions (identity without code), the generated xcore contract header, the two-core
> trace, and `h755_m4_app` — the hand-written satellite image this emitter
> absorbs, exactly as a hand-written ThreadX image was absorbed by the generated `h735_threadx`.
> The examples this page was written around (`h755_threadx`, `h755_m4_app`, `h735_threadx`) are
> gone: [system_full](../examples/system_full/)'s h755_node and h755_node_m4 are the pair to read, and
> `h755_threadx`'s configuration is loom2v's test data (`tools/loom2v/testdata/two_core`).

## Directives (user, recorded in the plan)

1. **N-core, core-kind-agnostic.** Cores are model entries; any core can own a bus; the
   M7+M4 H755 is the first instantiation, not the shape. No Cortex-M assumptions in
   emission — arch flags live in the boards layer.
2. **SMP-open.** ecu.toml speaks ONLY partitions/cores/signal routing — never transports.
   The generator derives topology: heterogeneous AMP = N images + xioc; a future
   coherent/homogeneous target = one image + an SMP kernel + ordinary atomics. Image
   count and text sharing are EMISSION STRATEGIES, not configuration.

## The model (what dissolves, what stays)

**A satellite is an ordinary partition** whose image the generator emits elsewhere:

```toml
[[partition]]
name  = "m4"
core  = 1
image = "../h755_node_m4"     # emit this partition's image files into <dir>/gen etc.
```

- `image = <dir>`: generated satellite. One partition per image dir.
- `external = true` (kept): declared-but-hand-written — identity only, as shipped. With the watchdog on it also says
  `watched`: whether that image shows the main core it is alive ([watchdog.md](watchdog.md#two-cores)).
- Neither: the bus-owning image (exactly one such partition, as today).

**A cross-core signal is an ordinary signal.** `[duo]` dissolves:

```toml
[[signal]]
name   = "M4Sig"
fields = { n = "u32", acc = "u32" }   # 1..2 u32 fields ride one xioc {a,b} cell
from   = "m4"                          # a satellite partition...
to     = "can0"                        # ...to a bus the owner core drives
[[frame]]
name = "M4LoadFrame"                   # DBC-resolved, cyclic tx by the owner, as any tx signal
```

The generator sees which core produces a signal and which cores' FBs read it, and derives the
transport:

| crossing                       | transport (derived)                          |
|--------------------------------|----------------------------------------------|
| same thread                    | local cell in the thread state (today)       |
| threads on one core            | intra-core IOC cell (today)                  |
| satellite -> owner (bus or FB) | one lane (up to 4 bytes): **a word**; `{u32, u32}`: a pair slot; wider: an `xioc_n` ring; in the board's shared window |
| owner (FB or rx bus) -> satellite FB | one lane: **a word**; wider: an `xioc_n` ring; in the owner-written window |
| rx bus -> FB (owner core)      | comm decode -> IOC cell (today)              |

The producer's core is where its `from` sits (an owner partition, a bus the owner's comm thread
receives, or a satellite partition); the readers are the FBs that list the signal in `reads`, never
the signal's single `to`. So an owner FB and a satellite FB may read one signal, its one writer
feeding both.

- Satellite side: the generated handler wrapper publishes with `C.xcore_pub_n(offset, lanes, &lane[0])` (a pair slot:
  `C.xcore_pub(slot, a, b)`), and reads an owner signal with `C.xcore_down_read`, gated on the owner's ack.
- Owner side: the EXISTING cyclic tx producer, reading `C.xcore_poll_n` (a pair slot: `C.xcore_poll`) instead of
  `C.ioc_get(cell)` — same pacing, same encode, same frame path. An owner FB reads a pair slot
  through `C.xcore_poll` (one owner reader thread: its last-good state is one static per slot) and
  any other through `C.xcore_poll_n`: a ring into reader state in its own thread's state struct, a
  word into a local, since it is read whole every time.
  A down channel is written with `C.xcore_opub_n` by the comm thread (a received signal) or by the
  thread of the owner FB that writes it.
- A satellite signal no owner FB reads still gets its slot — platform C (a node's shell command, say) is a
  legitimate reader via the contract header.
- Slot numbers and window offsets appear ONLY in the generated `gen/xcore_gen.h` (both images +
  glue C compile against it), exactly as shipped — now derived from signals instead of
  `[[duo.signal]]`.

## The satellite image (what gets emitted)

Into `<image>/`: `sig/signals_gen.v`, `ports/ports_gen.v`, `gen/loom_gen.v` containing:
per-thread `__global` tcb/stack/scheduler (all the stack-discipline lessons baked in),
state structs, handler wrappers (cross-core writes -> xcore_pub_n / xcore_pub, reads of owner signals ->
xcore_down_read), `run_<thr>` loops,
`tx_application_define` with deterministic `trace_bind_thread` order, trace FB hooks with
WALK-ASSIGNED global handler ids, the dtrace service poll (highest-priority thread's
loop), and `boot()` = clocks-ready park -> timebase -> xcore pool init -> trace arm ->
kernel enter. The example keeps: a thin `main.v` (calls `gen.boot()`), its `app/` FBs
(ports-style handlers, same convention as every FB), its glue C (this core's timebase and
vector stubs — the `target_ext.c` equivalent; the cross-core functions are shared,
`boards/common/xcore_sat.c`), and its Makefile. Generation runs ONCE from the owner
example's config; the satellite's gen step is "make gen in the owner dir".

## Explicitly out of scope (this phase)

- Generating satellite Makefiles/glue C (examples own them, as everywhere).
- >2-field or non-u32 cross-core signals (xioc cell = {a,b}; widen the cell later).
  *Superseded 2026-07-23: the wide rung below shipped exactly this — the bullet stays
  as phase history only.*
- Satellite-owned buses (any core CAN own one per the directive; emission for it comes
  with a real use case). *Superseded 2026-12-25: "A bus on the second core" below.*
- SMP emission (recorded strategy; needs silicon that earns it).

## Retired with this phase

- `[[duo.signal]]` config (replaced by real signals; generation errors with a pointer).
- The rung-3 heartbeat + `cm4` shell command (scaffolding; m4sig/iocx/stat/trace are the
  observability). The iocx stress source becomes an ordinary generated FB.

## Status (2026-07-13): SHIPPED + bench-verified

One `make gen` in the owner's directory (then `h755_threadx`) emits BOTH images. The satellite's
main.v is a `gen.boot()` shim; its FBs (M4Load, M4Churn) are ports-convention app code; the generated
wrappers publish `C.xcore_pub(slot, ...)`; the owner's comm loop transmits M4LoadFrame from
the same signal declaration. Bench (NUCLEO-H755ZI-Q): M4Count +10 per 100 ms frame exactly;
`iocx` 200k reads / 0 tears / 0 regressions through the generated 500 Hz M4Stress channel;
two-core trace dump streams core-1 blocks with the walk-assigned handler ids (4 = M4Load
1689 µs @10 ms, 5 = M4Churn 659 µs @2 ms → the M4 sits at ~50%); h735_threadx and the host
examples regenerate byte-identical. blobly_net needed zero changes.

## Wide remote signals (2026-07-23, the xioc_n rung)

> Design + increment log. Mechanism shipped first (`boards/common/xioc.h` `xioc_n_*`,
> host-tear-tested); this section is the loom2v derivation on top. Motivation, verbatim
> from review: signals over 8 B are NOT rare — moving a partition must change cost,
> never the communication contract.

**The lane model.** A remote signal's fields ride u32 **lanes** in a wide xioc channel
(`words = lanes`, ≤ `XIOC_MAX_WORDS` 16 = one PDU). Fields are packed, widest first:
`u64`/`i64`/`f64` take two lanes (low word first), `u32`/`i32`/`f32` one, two of `u16`/`i16` share
one, and so do four of `bool`/`u8`/`i8` (signed as two's complement, `f32` by its bits) — the same
rule in both directions, for every image (`tools/loom2v/gen_xdown.v` `lane_layout`). Packed that way
nothing is padded but the last lane, so a signal of 64 bytes, the most a signal may have, always
fits, whatever its fields: moving an FB to another core never makes its signal too large.
The channel is copied whole under its sequence stamp, so a 64-bit field never tears
across its two lanes. A signal sent on a CAN bus still carries only what the comm thread's
encode takes (`bool`/`u8`/`u16`/`u32`/`i8`/`i16`/`i32`, `lane_field_types`), the same rule
as on one core. `valid` is now an ordinary lane (the old ban traded location
transparency for purity: a same-core signal with `valid` must survive its producer
moving cores — transport freshness is still the slot stamp, `valid` is app data).
Deterministic by construction: no V-struct layout mirroring in the generator, no
packing drift — the same rule the {a,b} pair already followed, generalized.

**One lane is a word.** A signal of one lane (up to 4 bytes) is one aligned 32-bit word, written by
one core and loaded by the other: such a load or store cannot tear on ARMv7-M, so it needs no slots
and no sequence (`xioc.h` `xioc_word_*`). Beside the word is one byte that says a value was ever
published, stored once per boot of the writer, so a reader keeps its default, and a sent frame its
initial payload, until the first value. That is 5 bytes a signal where a one-lane ring takes 64: a
thousand small signals would be 5 KB instead of 64.

**Placement.** The pair pool (`XCORE_IOC_ADDR`, bench-verified) carries `{u32, u32}` signals, four
of them. Every other signal gets an offset in a **window** the board reserves (`XCORE_XW_ADDR` /
`XCORE_XW_MAX` in `xcore.h`, 4 KB), laid out by the generator in `xcore_gen.h`
(`XCORE_XW_<SIG>_OFF`, with a budget static-assert): the word cells first (`XCORE_XW_CELLS` of them,
their words and then their published bytes), then the rings, `XIOC_N_BYTES` each. The owner-written
window is laid out by the same rule (`XCORE_OW_CELLS`). The offset says which of the two a channel
is, so `xcore_pub_n` / `xcore_poll_n` / `xcore_opub_n` / `xcore_down_read` serve both.

**Destinations.** Satellite → bus: the comm drain polls the wide channel (`xcore_poll_n`,
per-signal seq + lane buffer in the comm loop; the reader passes its OWN lane count, so
a stale satellite image with different geometry reads as never-fresh instead of
overrunning the buffer) and encodes each field into its DBC signal, one per 4 bytes of a frame of DLC ≥ `4 × fields`,
sent every period from boot like an owner FB's frame (its initial payload until the first value).
**Reachable today up to 2 fields** (classic DLC 8 — e.g. a `{u16, u16}` or `{u32, valid}`
signal): 3+ fields need an FD frame, and the ThreadX comm thread still rejects both FD
buses and DLC > 8, so that emitter path is exercised by the generator tests only until
the FD comm owner lands (ROADMAP "target multi-bus comm owner"). Satellite → owner FB:
the wrapper unpacks the lanes into the FB's `In` struct (`xcore_poll_n`), its reader state
in the reading thread's state struct, so several owner reader threads are safe; until the
first value it keeps the port default.

**The matched-images contract (user decision, 2026-07-24).** Cross-build image skew is
**out of contract**: one generator run owns every image of a node, and deploying images
from different runs is a deployment error, exactly as two ECUs sharing a bus must share
the DBC — if a signal touches two cores, they must speak the same language. The
layout-id handshake (XCORE_LAYOUT_ID, schema-hashed, satellite-republished, owner-retracted
at boot) is **defense-in-depth for the accident** — a mismatched pair goes silent instead
of cross-talking — not a supported operating mode, and no further skew scenarios are in
scope here; enforcing matched images at update time is the boot chain's job when
multi-image update lands. This line was drawn deliberately after review rounds kept
finding ever-deeper skew hypotheticals: the mechanism hardening they surfaced was kept,
the protocol arms race was stopped.

**Verification honesty.** Host: generator-level tests + the committed example regen;
the xioc_n mechanism itself is host-tear-tested (tools/xioc), the word cells run in the host tests
and, since 2026-12-27, on the H755 (`xcore_h755_node.lua`), and the down direction's
seams are host-tested over a fake SRAM4 (`tools/xioc/xcore_down_test.v`; the derivation in
`tools/loom2v/xcore_down_test.v`). The down direction ran on the H755 on 2026-11-05
(`examples/system_full` `test/xcore_h755_node.lua`, 7/7: the checked, lean fan-out and FB → FB
shapes, the deadline and a corrupt frame seen on the CM4, a reset; not a tear stress). Runtime on silicon —
the H755 re-run of the tear harness at real widths — is a bench-queue item; until
then the wide path is compile-verified only and no in-tree config enables it on
the bench demo.

## Owner → satellite signals (the down direction)

What an FB can and cannot do on each core, as a matrix of requirements: [fb-placement.md](fb-placement.md).

A signal produced on the owner image — an owner FB's output, or a frame the owner's comm
thread receives — that a satellite FB reads gets a **down channel** (a word for one lane, an `xioc_n` ring above) in
the owner-written window (`xcore.h` `XCORE_OW_*`, offsets in `xcore_gen.h`), 1..16 lanes by
the lane model above. Nothing is configured; moving the reading FB between cores moves the
channel.

- **Writers.** The comm thread writes a received signal as every field, its `RxStatus`
  included, on receipt and, for a frame with a deadline, on timeout. An owner FB's output is written by that FB's thread, an io input by the io thread; a down channel has one
  writer thread (SPSC). The owner allocates IOC / byte-IOC cells only for owner readers.
- **A received frame is one channel.** Two or more signals of one frame read on the satellite share
  one channel, with one status and one lost count (`Rx_<bus>_<frame>_down`, `tools/loom2v/gen_frame.v`),
  so a handler sees them all of one reception. Eight checked 16-bit signals are 5 lanes, 128 bytes,
  where a channel each took 768; two unchecked `u16` are one word.
- **A queued signal is a ring, not a channel** (`queue = N`, `tools/loom2v/gen_xqueue.v`), in either
  direction, with a frame's events pushed by the comm thread: [xcore.md](xcore.md) "Event queues". One
  between two threads of the satellite stays in that image, in its own `comm/evq` arena.
- **Boot.** Before the satellite is released, the owner's `boot()` retracts its ack, takes a
  new retained odd nonce, initialises each down channel seeded from it, and commits
  `ack(nonce ^ XCORE_LAYOUT_ID)` (`boards/common/xcore_owner.c`).
- **Reader.** `xcore_down_read` (`boards/common/xcore_sat.c`) checks the ack on every read and
  resets to the port default when the owner nonce changes, so a new owner boot never shows the
  previous boot's value. Its state is in the reading thread's state struct.
- **A parameter read on a satellite** rides a down channel of its own, packed like any signal,
  written by `param_pub` at the restore and on every 0x2E; the owner releases the satellite only
  after the restore (REQ-PLACE-007).
- **A persisted signal written on a satellite** goes up a channel the owner's journal service
  reads (its one owner reader), and its restored value comes down a channel the owner writes
  before it releases the satellite; the writer's thread seeds its cell from it before the first
  dispatch (REQ-PLACE-006, [nvm.md](nvm.md)).
- **What the comm thread itself goes by**, `[nm] demand` and `[uds] ready`, goes up a channel it
  reads every pass (REQ-PLACE-016, [nm.md](nm.md)).
- **A SOME/IP signal** crosses as one on CAN does: the eth thread reads the up channel of one a satellite FB
  writes, and writes the down channel of one it reads (REQ-PLACE-011, [someip.md](someip.md) "An FB on the second
  core").
- **Not generated yet**, refused at generation ([fb-placement.md](fb-placement.md)): a routine in a
  satellite; a hand-written satellite (`external = true`) reads nothing down.

## A bus on the second core

A CAN bus is driven by the core its `core` names. On a ThreadX node that may be a generated
satellite's (REQ-PLACE-012, `tools/loom2v/gen_satcomm.v`):

```toml
[bus.can1]
interface = "vcan1"
core      = 1        # the core of the partition with image = "..."
```

Nothing else in the file changes: a signal names its bus and its partition as before, and either end
may be on either core. The satellite's image then has a comm thread of its own, one priority above
its FB threads, which opens the controller and takes its receive interrupt. The node stays **one ECU**
on the network: one diagnostic server, one network management, one fault memory, all on the owner.

| what | where | why |
|---|---|---|
| a received frame | decoded, checked and timed on **each core whose FBs read it** | an FB's value never waits for the other core, and each core judges a protection by its own code and its own clock |
| a received frame the other core reads | crosses **whole**, in a queue of 32, and goes through the owner's receive path | the owner trusts nothing the satellite concluded: it asks for the id, the format and the exact length, then checks E2E or SecOC itself ([what neither side trusts](xcore.md#three-handshakes)) |
| a plain frame whose signals are all written on the satellite | built and sent there | nothing of it is the owner's |
| any other sent frame: a signal of the owner's, E2E, SecOC, a value a DID reads or controls | built on the owner, crosses whole in a queue of 16, put on the wire by the satellite | one counter and one freshness a frame, and the diagnostic server sees what is sent |
| 0x28 and the network's sleep | one word the owner publishes every pass; the satellite sends nothing before the first | both buses fall silent and come back together ([diagnostics.md](diagnostics.md) "CommunicationControl") |

A frame that crosses costs a pass of each comm thread. Received, it rings the doorbell where the
board has one ([xcore.md](xcore.md) "The doorbell"), so the owner takes it at once; to be sent, it
waits for the satellite's next tick. The owner builds a frame only when it can go out, as on a bus of
its own: the satellite says each pass whether its controller has room and the bus is not silenced
(`xcore_oq_taking`), and until then the change, the period and the counters of a frame wait on the owner.
So nothing old piles up behind a bus that is off. A received frame that finds its queue full is lost and
counted (`g_raw_<bus>_up_lost`, read over SWD); a frame the satellite had and could not send, refused by
the controller or left from before that core alone restarted, is in `g_raw_<bus>_down_unsent`.

**What stays on the owner's buses**, refused by name elsewhere: `[telemetry]`, `[trace]`, `[shell]`,
`[isotp]`, `[nm]` and `[[nm_bus]]`, a `[[route]]` and a `[[doip.route]]`. So a node's diagnostics and
its network management run on a bus of the owner's core, and that network's sleep is both buses'.
Refused too: an Ethernet bus on a satellite, a bus on a hand-written satellite (`external = true`),
buses on two satellites, a second satellite that sends anything to the owner beside one whose frames
cross, a frame from one satellite to another, and a satellite's bus not named `can0`, `can1`, ... for
its controller, or on a controller another bus of the node has. A node of a `system.toml` has
every bus on core 0 so far: sysgen writes it.

**The board** says whether its second core has a CAN controller, `BOARD_SAT_CAN = 1` in its
`board.mk` ([porting.md](porting.md)); without it the satellite's build stops, naming the bus. The
owner core still clocks every controller, sets its pins and routes its interrupt before it releases the
satellite. Which controllers are the satellite's is in both images' `gen/loom_build.mk` (`LOOM_SAT_CANS`), and
each image has the driver for its own only: the owner's cannot open one of the satellite's by mistake.

**What protects the cores from each other.** On the S32K358, CM7_2's memory map closes CM7_0's memory and
CAN controllers to CM7_2's whole image
([memory-protection.md](memory-protection.md#the-second-core-of-the-s32k358)). That map is CM7_2's own, which
its code could switch off, and nothing holds DMA to it. The chip's own controller
([XRDC](memory-protection.md#outside-the-cores)) does both. A bus on CM7_2 needs it: `[target]
core_protection = false` beside one is refused. (The H755's CM4 has a [fence](memory-protection.md#the-helper-core) with no bus inside.)

`examples/linux_two_core` runs one on the PC: its test answers a frame on core 1 and one on core 0, breaks a CRC
that core 0 has to find, and silences both buses with 0x28 and with the network's sleep. `examples/s32k358_threadx` runs one on the board,
FlexCAN1 on CM7_2: each core sends a frame on it that the other needs, with E2E on one of them
([s32k358.md](s32k358.md#a-can-bus-on-cm7_2)). The board wires that controller to nothing, so it hears its own frames
inside the chip: a real wire is still to be tried. Every kind of frame is generated
(`tools/loom2v/satcomm_gen_test.v`), and this pair is cross-built (`scripts/glue_link_check.sh`).
