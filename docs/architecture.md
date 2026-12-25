# Architecture overview

How the pieces fit: what a Function Block talks to, where COM / the Loom /
diagnostics sit, and how a signal travels from the bus to an FB and back. For the
*why* behind each piece see `application-model.md`, `communication.md`,
`multicore-perf.md`; this is the map that ties them together.

## The runtime picture — threads first

Everything runs in one of a handful of thread kinds, and **the only thing that
ever crosses between two threads is an IOC channel** — that one rule generates
the whole picture:

```mermaid
graph TB
  subgraph APPTH["app thread(s) — one Loom each, pinned to a core"]
    FB["Function Blocks (app/)<br/>pure: In ports -> Out ports + private state"]
    LOOM["Loom (loom/): static handler table<br/>fires each handler on its own period_ms<br/>(on_10ms / on_100ms are handlers here, NOT threads)<br/>snapshot In -> call FB -> publish Out"]
  end

  IOC[("IOC channels (osal/)<br/>lock-free latest-value: triple / seqlock / xioc<br/>the only cross-thread / cross-core crossing<br/>(same-thread FB -> FB: local cell, no sync)")]

  subgraph COMMTH["comm thread — one per core, owns its buses"]
    COM["COM · DBC codec · E2E/SecOC<br/>router · ISO-TP/UDS · NM frames<br/>rx: CAN Rx IRQ -> decode -> publish<br/>tx: cyclic, TX modes"]
  end

  subgraph IOTH["io thread — one, platform-owned"]
    IOSRV["samples due inputs / applies due outputs<br/>each io point at its period_ms<br/>the only pin-touching thread"]
  end

  MGMT["management plane (section below)<br/>today in the comm thread: NM · NvM journal<br/>designed: mode thread · NvM background task · watchdog pet"]

  DRV["driver/can<br/>SocketCAN (host) · ST FDCAN (target)"]
  IODRV["driver/io<br/>file mirror (host) · GPIO/ADC/PWM registers (target)"]
  BUS["CAN bus(es)"]
  PINS["physical pins"]

  FB <--> LOOM
  LOOM <--> IOC
  IOC <--> COM
  IOC <--> IOSRV
  COM <--> DRV
  DRV <--> BUS
  IOSRV <--> IODRV
  IODRV <--> PINS
  MGMT -. "mode events: quiesce / wake (designed)" .-> COMMTH
  MGMT -. "quiesce / outputs-to-init (designed)" .-> IOTH
```

All of it sits on the **OSAL** (`osal/`: cores, time, the IOC pool, pinning —
POSIX fork-per-core on host, ThreadX AMP on target).

**The threads.** A running ECU has exactly these:

- **app threads** — one per configured thread (today loom2v generates one per
  partition), each a **Loom** with a static handler table. `on_10ms`,
  `on_100ms`, … are **handler periods in that table, not threads or OS tasks**:
  one app thread happily hosts 1 ms, 10 ms and 100 ms handlers, each fired on
  its own multiple. Which periods exist is config (`period_ms` per
  `[[fb.handler]]`), not a fixed part of the design. The same table holds the
  handlers that run once per event of a queued signal (`on = "<Signal>"`).
- **comm thread(s)** — **one per core, owning that core's buses** end-to-end
  (COM, codec, E2E/SecOC, router, ISO-TP/UDS, NM frames); the only thing
  touching the CAN driver. On target a thread costs a stack, so buses share
  their core's owner rather than each spawning one; a different *transport*
  still brings its own owner (a LIN master, an Ethernet adapter — see the
  transport section). Target: a first-class thread, rx driven by the CAN Rx
  interrupt, tx cyclic. Host today: a polled loop per bridge bus
  (`comm_<bus>` in the manifest/trace) — host threads are free, and the
  per-bus lanes are an implementation detail, not the design.
- **io thread** — one, platform-owned; the only thread touching `driver/io`.
  Samples inputs and applies outputs, each io point at its own `period_ms`
  (docs/io.md).
- **the management plane** — no thread of its own today: NM's state machine and
  the NvM journal run on the comm thread, the ECU manager (on an image that owns
  a generated satellite) on the owner's comm thread, else its first FB thread,
  and no watchdog runs. A mode thread (NM / ECU state / watchdog supervision),
  an NvM background task and a watchdog pet are the recommended design, not yet
  generated — its own section below.
- **ISRs** — the CAN Rx interrupt (wakes the comm thread) and the tick.
  Interrupt-triggered FB handlers (`irq`) are a reserved seam, not yet
  generated.

**How an IO (pin) signal travels — never through COM.** COM is the *bus*
endpoint; the io thread is the *pin* endpoint. They are symmetric peers, and
both talk to the app only through IOC:

- **in**: pin → io thread samples it at the point's `period_ms` →
  `ioc_publish` → the Loom snapshots it into the FB's In port.
- **out**: the FB writes its Out port → the Loom publishes → the io thread
  acquires and applies it to the pin (freshness-gated: the configured `init`
  until the FB has published once).

A bus signal takes the same shape through the comm thread instead — only the
far endpoint differs. An FB cannot tell (and never needs to know) whether
`inp.speed` came from a frame, a pin, or another FB.

## Signal transports — the crossing ladder

"Everything that crosses between two threads is an IOC channel" is the rule; the *mechanism* of
that channel, and where it keeps its buffers, depends on how far the value has to travel. Cheapest
to widest:

| Crossing | Mechanism | Where the buffers live |
|---|---|---|
| same thread, FB→FB | a **local cell** — a plain struct field | nowhere; it *is* a field, no sync |
| same core, cross-thread | **IOC** — wait-free, latest-value: one aligned word where the signal fits in it, else a multi-buffer (`boards/common/ioc.h`) | this node's own pools: `boards/common/ioc_pool.c` for the scalar cells, `boards/common/iocb.c` for the struct cells, both sized by `gen/ioc_cells.h` |
| cross-core | **xioc** — plain, sequence-stamped slots (`boards/common/xioc.h`) | the shared **xcore** SRAM region (`XCORE_IOC_ADDR`; **wide** signals at `XCORE_XW_ADDR`) |

**Same-core IOC** is a set of buffers exchanged through one atomic index byte: the writer fills a
private buffer, the reader gets the latest COMPLETE value — no lock. The size is
**backend-specific**: on target a cell takes what its own signal needs
([what a signal costs](multicore-perf.md#what-a-signal-costs-in-ram-target)); on host it's a fixed
`IOC_MAX` slab per channel. Two variants, picked per signal by `transport =`; neither hands a reader
a torn value:
- `transport = "seqlock"` → one buffer, sequence-stamped → `osal.ioc_write` / `osal.ioc_read`
  (the lightest; a reader that catches a write in flight simply retries). Its readers write
  nothing, so there may be several: a signal that states no transport and is read on more than one
  host thread takes it.
- `transport = "triple"` (**the default**, and what a target uses) → three buffers, wait-free → `osal.ioc_publish` / `osal.ioc_acquire`
  (plus `osal.ioc_acquire_fresh`, which returns true only on a *new* publication — the
  route-staleness gate — **not** the io-output init gate (io "out" above), which is
  `ioc_get_ever` on target / an ordinary acquire on host).

> **Target caveat:** `transport =` selects the buffer count on **host** today. On target the
> signal's size decides, whatever the setting (`C.ioc_pub/get`, `boards/common/ioc_pool.c`).
> A value that fits in one aligned word (4 bytes: a `bool`, a `u16`, an `f32`) is stored and loaded
> as that word, with no buffers, no index exchange and no interrupt mask. The core already does an
> aligned word in one step, so there is nothing to tear. Beside it sits a **published** flag, set
> after the first value and never cleared, which is what `ioc_get_ever` reports: a consumer that
> sees it set also sees the value. A wider signal (a `u64`, a struct, an NM demand with `keep`)
> goes through the wait-free **triple** buffer. So don't count on seqlock retry semantics on
> target. loom2v works out which cells carry two words, sizes the pools to the node's own signals
> and refuses to generate a publish that a one-word cell would cut.
> `ecucheck` warns about a `transport =` stated on a `[target]` node.

**Why cross-core is different.** The triple buffer is **not** cross-core safe on the H7
fabric — its index exchange uses LDREX/STREX, which don't arbitrate across cores (162/200k torn
reads measured), or on the S32K358 masks interrupts, which stops only its own core. So a signal whose two endpoints sit on **different cores** rides **xioc** instead:
plain sequence-stamped stores; on a torn/not-yet-fresh stamp the reader **keeps its last-good
value** (it does not spin). xioc slots live in the shared, uncached **xcore** region, not a per-core
arena — that region, and everything else two cores share (bulk, trace, the boot handshakes), is the
subject of the next section.

## Who talks to what

| Part | Talks to | How / via | Purpose |
|---|---|---|---|
| **Function Block** | its `ports` In/Out only | typed fields | pure transform; knows nothing of buses, cores, or other FBs |
| **Loom** | FB handlers; IOC / local cells | snapshot In → call handler → publish Out | dispatch on a period; coherent input snapshot |
| **IOC / xioc** | the Loom (app side), the COM/io bridge | `ioc_acquire/publish` same-core, or `xcore_poll/pub` cross-core | lock-free latest-value signal transport — see "the crossing ladder" |
| **local cell** | the Loom only | direct struct field | same-core FB→FB, no sync |
| **COM** | IOC (signals), DBC codec, E2E/SecOC, driver | encode/decode + send/recv | signal⇄PDU, TX modes, RX deadline |
| **DBC codec** | COM | generated `*_phys` / `*_set` over `[64]u8` | raw↔physical bit packing |
| **E2E / SecOC** | COM (the frame bytes) | `protect` on tx, `check`/`verify` on rx | integrity (CRC) / authenticity (MAC) |
| **Router** | the driver of another bus | forward the raw frame | gateway, no decode |
| **ISO-TP / UDS** | IOC (read live signals), driver (the diag frames) | reassemble → dispatch → segment | diagnostics request/response |
| **driver** | the COM bridge; the bus | `open/send/recv` C shim | the only bus-hardware layer |
| **io thread** | IOC (signals); `driver/io` (pins) | sample-and-publish / acquire-and-apply per point | physical IO as signal endpoints (docs/io.md); the only pin-touching thread |
| **OSAL** | Loom, bridge, IOC | cores, time, the shared IOC region, pinning | the platform line: POSIX or ThreadX AMP |

The hard boundaries: an **FB never reaches past its ports** (no driver, no IOC,
no other FB); only the **bridge + `main.v`** touch the **bus driver**; and only
the generated **io thread** touches `driver/io` — application partitions have no
peripheral access (docs/io.md, docs/memory-protection.md). Everything
else is platform-independent V above the OSAL/driver line.

## Runtime topology (who runs where)

The picture above shows the threads; this section is where they land. Each **partition** is the unit of **MPU isolation**, pinned to a core; inside it runs one
or more **threads** — the OS scheduling unit (a spawned loop on host, a ThreadX thread on
target) — each a **Loom** dispatching the FBs mapped to it. An **fb names a thread** (thread
names are globally unique, so the partition is *derived* — a thread belongs to one
partition); a handler's trigger is a **period** (dispatched on its thread) or an **interrupt**
(`irq`, ISR context). *(Today loom2v generates one thread per partition; multiple threads and
`irq` handlers are the target, not yet generated. No MPU is configured on any target: the boundary
is a generator rule on every target (an FB reaches only its ports, and partitions meet only through
IOC channels), and its MPU enforcement is design — see `memory-protection.md`.)*

On the **host** the **bus bridge** runs as a **polled** per-bus loop on the IO core — it drains
`recv`, DBC-decodes rx into IOC, encodes tx from IOC, and serves ISO-TP/UDS + routing; it does not run
NM. On a **ThreadX target** it is a **comm thread**, owning its core's buses (woken by the CAN
**Rx interrupt**, tx periodic), and `[nm]` runs in it. Either way *every* thread — app **and** platform — appears in the
runtime trace **by name**, so the platform is never hidden (bridge / ISO-TP overhead is often
where the time goes; see `telemetry.md`). Cross-core traffic crosses one
shared region and nowhere else (the basis for MPU isolation) — but the **mechanism differs by
backend**: on target it is the **xcore** SRAM4 map (`XCORE_*_ADDR`, uncached); on host the cores are
processes sharing a POSIX segment (`ioc_shared_t` / `blob_ioc_shared_init`, `mmap MAP_SHARED`). The
`XCORE_*` map is a **target-only** construct; the host sim reproduces the *semantics*, not the
addresses.

## Multicore (AMP) & the xcore region

More than one core means **AMP** — an independent kernel per core, coordinated through that one
shared, uncached region for *data/state* plus an **HSEM** doorbell for *wake* (a bulk publish
releases semaphore 0 → owner IRQ125, so the consumer needn't poll). That region and its protocols
are the **xcore** layer;
[xcore.md](xcore.md) is its full design (the SRAM4 map, the handshakes, the primitives). The
essentials:

**One owner, one satellite — laid out for N.** One core (the H755's CM7) is the **owner**: it brings
up the clocks, owns the buses, and arbitrates. The other is a **satellite** — an ordinary
`[[partition]]` with `image = <dir>`, which the generator emits as a separate image flashed to its
own bank. The SRAM4 *map* anticipates more (the CpuLoad array is indexed by core; the naming is
"N satellites"), but **today it is exactly one**: the layout-ack and IOC cells are singular
(`XCORE_LAYOUT_ACK_ADDR`, `XCORE_IOC_ADDR`), and the model validator rejects a second satellite
producer. Cross-core signals flow **both ways**, derived from where the FBs sit: a satellite's
output goes up to an owner bus or an owner FB (xioc slots / wide channels the satellite writes),
and an owner FB's output or a frame the owner receives goes down to a satellite FB that reads it
(`xioc_n` channels in an owner-written window, behind an owner-side ack). No channel runs
satellite to satellite: a value reaches another satellite only through an owner FB.

**Boot — there is no boot thread.** Bring-up runs in bare `main()` / the generated `gen.boot()`,
before any kernel:
1. The **owner** boots from flash bank 1: `board_clock_init` (the PLL), then `gen.boot()`. When it
   owns a satellite, its first act is the owner-written window (retracted, every channel
   initialised, its ack committed — [xcore.md](xcore.md), handshake #3); then the IOC cells, the
   NvM mount and every restore, a parameter published down its channel among them; and its last
   act is `xcore_clocks_ready`: it enables the inter-core HSEM and writes the clocks-ready marker,
   **releasing** the parked satellites, so a satellite FB's first dispatch reads the restored value
   as an owner FB's does. Then `tx_kernel_enter`.
2. Each **satellite** auto-boots from its own bank and parks in `xcore_wait_clocks()` until that
   marker appears (so its SysTick is set against the *final* HCLK, not the reset clock), then starts
   its timebase, inits its xioc channels, and enters its own kernel. It **publishes a layout ack
   only if it produces a cross-core signal** — a bulk-only / CpuLoad-only satellite (like
   `system_full`'s domain CM4) skips the layout handshake and relies on the bulk attach instead.
   (Warm-reset caveat: SRAM4 is retained, so a lone-core restart is not yet safe — see xcore.md.)

**Bulk buffers, and sizing them.** Yes, the xcore region holds the cross-core **bulk** pools, in a
dedicated window (`XCORE_BULK_ADDR`, budget `XCORE_BULK_MAX` — 52 KB, up to the owner-written window
at the top of SRAM4). A pool's
footprint is *more* than `bufsz × nbuf`: each pool adds a 96-B header + a `12 × nbuf` descriptor
area, then rounds to 32 B (`bulk_bytes()` in `gen_bulk.v`) — so size against that `BULK_BYTES`, not
payload alone, or a pool that looks like it fits can fail generation. The generator packs all pools
32-B-aligned and **static-checks the total against the budget** (overflow is a build error, not a
silent stomp). To make a pool bigger, raise `bufsz`/`nbuf` in `ecu.toml`. Growing the *window* is more than one knob:
`XCORE_BULK_MAX` (`0xD000`) is defined in the board's `xcore.h`, but the generator's `emit_bulk_glue`
currently **hard-codes the same `0xD000`**, so both must change together — and the owner-written
window sits above it (`XCORE_OW_BASE`, the last 4 KB; `xcore.h` refuses an overlap at compile time),
so the window can only extend *down* over the wide-signal region (if unused) or take from the owner
window. An application reaches a pool only through a `[[service]]`, which holds an
end of it (docs/service-threads.md); an FB never does.

## Data-flow paths

**Bus → FB (rx).** `driver.recv` a frame → COM matches the id → (E2E/SecOC verify)
→ DBC-decode each signal → `ioc_publish` to the channel → next cycle the **Loom**
snapshots it into the consumer FB's In port → the FB reads it in physical units.

**FB → bus (tx).** The FB writes its Out port → the **Loom** `ioc_publish`es it →
the bridge `ioc_acquire`s it → DBC-encode into the frame → (E2E/SecOC stamp) → the
PDU's **TX mode** decides whether to send → `driver.send`.

**FB → FB.** Same thread → a **local cell** (direct copy, no sync). Same core, **different
partition** → an **IOC channel** (the Loom publishes/acquires). Different cores → **xioc** in the
shared region (see "the crossing ladder"). Two FBs on different threads of the **same** partition cross
through an **IOC cell** too, on a ThreadX image (`tools/loom2v/gen_xthread.v`); the host runs one
thread per partition and refuses more.

**Diagnostics.** Frames on the diag id → **ISO-TP** reassembles a request → **UDS**
dispatches it; a ReadDataByIdentifier mapped to a live signal `ioc_acquire`s it from
the same IOC the FBs use → the response is re-segmented and sent. So a tester reads
an FB's output straight off the IOC.

**Gateway.** A frame on bus A whose id matches a `[[route]]` is handed straight to
bus B's channel and re-sent — never decoded to signals.

```mermaid
sequenceDiagram
  participant Bus
  participant Drv as driver
  participant Br as COM bridge (IO core)
  participant IOC
  participant Loom as Loom (app core)
  participant FB
  Bus->>Drv: frame
  Drv->>Br: recv()
  Br->>Br: (E2E/SecOC check) + DBC decode
  Br->>IOC: ioc_publish(signal)
  Loom->>IOC: ioc_acquire(signal)
  Loom->>FB: on_10ms(In snapshot)
  FB-->>Loom: Out
  Loom->>IOC: ioc_publish(Out)
  IOC->>Br: ioc_acquire(Out)
  Br->>Br: DBC encode + (E2E/SecOC stamp) + TX mode
  Br->>Drv: send()
  Drv->>Bus: frame
```

## The management plane — platform services & scheduling

Everything above is the **data plane**: the high-rate signal path, FB → IOC → COM → bus,
cyclic and latest-value (a queued signal, which delivers every event, is the exception). Beside it runs the **management plane** — the services that decide
**mode** (NM, ECU state), guard **health** (Watchdog), and hold **state across power cycles**
(NvM). They run slower, are **event- and mode-driven**, and coordinate through **mode events
and requests, not signals**. The data plane asks "what is the value now?"; the management
plane asks "what should the ECU be *doing* now, and is it still healthy?".

**Built today**, the management plane has no thread of its own: NM's state machine runs in its
`NmModule` on the comm thread (`comm/nm_can/module.v`), the comm thread appends the NvM journal
([nvm.md](nvm.md)), and the ECU manager, on an image that owns a generated satellite, steps on the
owner's comm thread, or on its first FB thread where there is none (`tools/loom2v/gen_life.v`); no
watchdog runs ([lifecycle.md](lifecycle.md)). The mode tick, the background task and the watchdog
in the table, and the mode thread and the sleep sequence below, are the recommended design, not yet
generated.

| Service | Owns | Scheduled | Talks to |
|---|---|---|---|
| **COM / codec** | signal⇄PDU packing | in the comm thread (rx decode, tx encode) | IOC (signals), driver (PDUs) |
| **Router** | PDU destination (the rx demux) | in the comm thread, per received PDU | COM, other buses' comm threads, diag, NM |
| **NM** (`comm/nm` + `nm_can`) | per-network sleep/wake coordination | frames in the comm thread; **state machine on the mode tick** | NM frames (comm), keep-awake requests, ECU state |
| **ECU state** (mode manager) | ECU lifecycle: start → run → prep-sleep → sleep → shutdown | the mode tick + events | NM (sleep ind.), NvM (write-all), comm (quiesce), Watchdog |
| **Watchdog** (supervisor + HW) | liveness: checkpoint supervision → HW pet | supervision on the mode tick; **HW pet at highest priority** | every thread's checkpoints; the HW watchdog |
| **NvM** (persistent store) | blocks of persistent data + the async job queue | a **low-priority background task** | the memory driver (flash/EEPROM), ECU state |

### Where each runs — the recommended thread model

Extending "one comm thread per core owns that core's buses", the recommendation is a
**dedicated mode thread**, so each concern has a single owner and appears in the trace by name:

```mermaid
graph TB
  subgraph core["a core"]
    FBT["app FB thread(s)<br/>compute · IOC signals · never touch CAN"]
    COMMT["comm thread<br/>owns the bus: COM · router · NM frames · diag<br/>Rx-ISR driven + cyclic tx"]
  end
  MODET["mode thread (per ECU)<br/>NM state machines · ECU state · Watchdog supervision<br/>~10 ms mode tick + events"]
  BGT["background task (low prio)<br/>NvM job queue → memory driver"]
  WDG["Watchdog HW pet<br/>highest-priority tick, GATED by supervision"]

  FBT -- "IOC (latest-value)" --> COMMT
  COMMT -- "NM frame ind / keep-awake" --> MODET
  MODET -- "quiesce / wake" --> COMMT
  MODET -- "write-all / read job" --> BGT
  MODET -- "supervision verdict" --> WDG
  MODET -- "checkpoints" --> WDG
```

- **app FB thread(s)** — data plane, per partition/core (as today).
- **comm thread** — per core, owns that core's buses. Runs the *data-plane* comm work **and
  the NM frame tx/rx** (NM frames are just special PDUs). Rx-ISR driven + cyclic tx.
- **mode thread** — one per ECU. The *state machines*: NM (per network), ECU state, and
  Watchdog supervision, on a ~10 ms mode tick plus events.
- **background task** — low priority, drains the NvM job queue to the memory driver so flash
  latency never perturbs the data plane.
- **Watchdog HW pet** — highest-priority tick (or the timer ISR), **gated by** the supervisor's
  verdict: it only pets while every supervised thread is hitting its checkpoints.

**Why a dedicated mode thread** (over folding it into the comm thread): each plane keeps a
single owner — the comm thread owns the *bus*, the mode thread owns the *ECU state* — matching
the lock-free single-owner-per-core rule; the management plane stays **visible by name in the
trace** (the "platform is never hidden" principle); and it generalises to multi-core /
multi-network without entangling I/O with mode logic. The cost is one more thread. Folding the
mode tick into the primary core's comm thread is the valid
smaller-footprint alternative for a single-core ECU, at the price of that separation.

### One primitive, two planes

- **IOC** (`osal/`) — the **data-plane** primitive: lock-free, **latest-value** (seqlock /
  seqlock / triple buffer). "What is signal X now?"
- **a cell carrying an identity** — what the **management plane**'s commands ride across
  threads: the same single-writer, latest-value cell, its value stamped with a sequence number
  the reader takes once. Nothing is queued: the ECU manager's command `{boot, wake, seq, mode}`
  and each core's acknowledgement are such cells (`ecu/coordinator.v`; on the H755 `xioc_n`
  channels in SRAM4, `ecu.MemLink` the in-process link, `ecu/link.v`), and only an abort
  replaces a command not yet acknowledged, so a sleep request cannot overwrite a shutdown.

### The canonical interaction — going to sleep

The services are loosely coupled, but the **shutdown/sleep** path shows how they chain:

1. All app keep-awake requests drop → **NM** reaches *ready-sleep* on every network → emits a
   **sleep indication**.
2. **ECU state** takes it, transitions *run → prep-sleep*, and orchestrates: ask **NvM** to
   **write-all**, tell the **comm threads** to quiesce (stop cyclic tx), **arm the wakeup
   sources** (CAN wake, pin), then *prep-sleep → sleep* and halt the core.
3. **Watchdog** supervises the whole sequence — if any thread misses its checkpoints (a stuck
   NvM write, a comm thread that won't quiesce), the supervisor stops petting and the HW
   watchdog resets the ECU rather than hanging half-asleep.

Wake is the reverse: a wakeup source fires → ECU state *sleep → run* → comm threads resume →
NM *repeat-message → normal*.

### Interrupts and the generic ↔ target boundary

The comm thread is woken by a hardware interrupt (the CAN Rx-FIFO "new message" IRQ). *Which*
interrupt, at what *priority*, and on which *core* it fires is ECU configuration — a bus
declares it:

```toml
[bus.can0]
core        = 0            # the interrupt routes HERE — the comm thread on core 0 services it
rx          = "interrupt"  # "interrupt" | "polled"
rx_priority = 0x40         # NVIC priority; default = SysTick's, so it can't nest with the tick
```

"Which interrupt to enable" is `rx = "interrupt"`; "which core" is `[bus].core` — a bus's Rx
IRQ can only sensibly fire on the core that owns the bus. Non-bus interrupts (a timer, a pin)
would take a general `[[interrupt]]` table with an explicit core + priority.

**The one hard rule — no silicon in the generic layers.** The generic stack (the `ecu.toml`
schema, `ecumodel`, the loom2v core) carries **no** Cortex-M / NVIC / vector-table /
IRQ-number / peripheral-register knowledge. It expresses only *intent*. Everything
silicon-specific — FDCAN1 → IRQ 19 → vector slot 35 → enable `IE.RF0NE | ILE.EINT0`, the
NVIC, the vector table — lives **below** that line, and only there.

Below the line there are **two acceptable ways** to satisfy the intent; the choice is a bloat
trade-off, not an architectural one:

1. **A target-specific generator** (a ThreadX/Cortex-M backend + a small per-MCU descriptor)
   emits `vectors_*.S`, the NVIC enable, and the peripheral `IE`/`ILE` poke from the intent —
   fully config-driven, at the cost of the MCU-descriptor machinery.
2. **Handcrafted target board glue** — exactly what a board's CAN glue (`BOARD_CAN_GLUE`:
   `boards/common/comm_glue_fdcan.c`, `boards/s32k358frdm/comm_glue_flexcan.c`) +
   `vectors_*.S` are today: a few lines of hand-written, per-target C/asm. **If generating them
   is more machinery than it earns, they stay hand-written, and that's fine** — they are
   already isolated to the target layer and never leak a Cortex-M detail upward.

So the invariant is the *layering*, not that every line is generated: the generic stack stays
MCU-agnostic either way, and MCU specifics live **only** in a target-specific generator or in
handcrafted target glue. Only when a second MCU/peripheral makes the hand-written glue
repetitive does option 1 earn its place.

Status: not built — today the Rx IRQ is enabled by the board's handcrafted CAN glue (`BOARD_CAN_GLUE`) and routed by a
handcrafted `vectors_*.S`, one per part family and checked against the part's CMSIS `IRQn_Type` by
`tools/vectab/vectab_test.v` (option 2). This note fixes the boundary so that stays a deliberate,
isolated choice rather than an assumption that creeps into the generic stack.

## Where each piece lives

| Layer | Directory | Hand / generated |
|---|---|---|
| Application | `app/` (per example) | hand (one file per FB) |
| Signal types / ports | `sig/`, `ports/` | generated (`loom2v`) |
| Codec / bridge / glue / tables | `gen/` | generated (`dbc2cfg`, `cfg2v`, `loom2v`) |
| Scheduler | `loom/` | framework |
| Comms | `comm/com`, `comm/e2e`, `comm/secoc`, `comm/isotp`, `comm/uds`, `comm/nm` (+ `comm/nm_can` binding) | framework |
| Observability | `comm/telem` (processor load), `comm/trace` (thread/handler trace) | framework |
| Platform line | `osal/` (cores/time/IOC), `driver/` (CAN) | framework + C shims (see `porting.md`) |
| Entry | `main.v` | hand (tiny: open channels, `gen.run`) |

The build-time tools in `tools/` turn the config + DBC into the `sig/ports/gen` code.
**`ecucheck`** validates `ecu.toml` — unknown keys with "did you mean", types, and the
cross-field rules (via the shared **`ecumodel`**, the one place those rules live so the
validator and the generator can't drift) — **before the generators that consume the config**
(`cfg2v`, `loom2v`, `sigmap`), so no config error reaches codegen. (`dbc2cfg` reads the *DBC*,
not `ecu.toml`, and runs independently.) `loom2v` also emits the trace **manifest** mapping
thread/handler ids → names. See `ways-of-working.md` for how teams operate around that, and
`configuration.md` for what each config section generates.

## Transport scope — CAN today, LIN / Ethernet later

blobly is **CAN / CAN-FD first**, but most of the stack is transport-agnostic by
construction — only a few layers actually know about CAN:

| layer | CAN-coupled? |
|---|---|
| FBs, signals, ports | no — pure transforms |
| Loom, IOC, local cells | no — dispatch + cross-core signal transport |
| COM (signal⇄PDU, TX modes, RX deadline) | no above the PDU — a PDU is just bytes |
| **driver port** (`driver/can`, `can_port.h`) | **yes** — id + dlc + data framing |
| **codec** (`gen/`, from DBC) | **yes** — DBC is a CAN/LIN description |
| **diagnostics** (`comm/isotp` + `comm/uds`) | **yes** — ISO-TP is CAN transport |
| **NM** (`comm/nm` + `comm/nm_can`) | the state machine is **not**; the binding is |

Adding **automotive Ethernet** later is therefore not a rewrite — it slots in
**below the COM/PDU line** as a second transport:

- a generic **PDU transport** port beside `can_port.h` (CAN one backend, UDP another) —
  the role AUTOSAR splits into PduR/SoAd;
- **SOME/IP** for data — designed (docs/someip.md, REQ-NET-013..017): a wire-format
  subset over the eth-bus frame model, config from ecu.toml (the earlier
  ARXML/FIBEX assumption is superseded — ARXML import would be host tooling, if ever);
- **DoIP** for diagnostics (the Ethernet counterpart to ISO-TP/UDS);
- a sibling **`comm/nm_udp`** (UDP-NM) over the same NM state machine, if NM applies
  on that link at all.

The Ethernet side is now partially built (docs/net.md): the H735 ETH driver +
NetX Duo carry link/ICMP/UDP/TCP on silicon (REQ-NET-001..006), and **DoIP is
implemented** — `comm/doip` is the networked binding of the same `comm/uds`
server the bus transport uses (REQ-NET-007, `[doip]` on system_full's sysnode). **SOME/IP**
carries events both ways and the shell's request/response (docs/someip.md, system_full's
telem). UDP-NM remains unbuilt; this section still marks that
**seam** so new code doesn't deepen the CAN assumptions needlessly. The module
naming already reflects it: `comm/nm` (transport-agnostic state machine) vs
`comm/nm_can` (the CAN binding).

### One COM, one router, a bus owner per transport

A second transport is **not a second COM**. COM (signal⇄PDU packing) and the router (PDU
destination) are transport-agnostic — a PDU is just bytes — so they are shared across CAN,
LIN, and Ethernet. What each transport brings is its own **bus-owner (comm) thread + driver**,
because their *timing models* differ:

| transport | bus owner (comm thread) | driven by |
|---|---|---|
| **CAN / CAN-FD** | FDCAN owner | **Rx interrupt** + cyclic tx (what we have) |
| **LIN** | LIN master | a **schedule table** — the master clocks frame slots; not Rx-ISR |
| **Ethernet** | socket / SoAd adapter | **packet/stream** events, higher throughput |

So the picture generalises cleanly: **COM + router + the NM state machine sit once, above the
PDU line**; below it there is **one bus-owner thread per network**, each with a transport-shaped
driver, and NM gets a per-network binding (`nm_can`, `nm_udp`, …). Buses group by core (one comm
thread per core owns that core's buses); a mixed-transport ECU is just several bus owners —
some CAN, one LIN master, maybe an Ethernet adapter — fed by the same COM and router. LIN's
schedule-table master and Ethernet's SoAd are the two new driver shapes to add; everything
above the PDU line is reused, not duplicated.
