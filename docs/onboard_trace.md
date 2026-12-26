# On-board trace — capture, gather, dump

How the runtime trace is captured per core, gathered to the bus owner, and streamed off the board.
The short version: **each core keeps its own flight-recorder ring in its own memory; the owner asks
the satellite to copy its ring into one shared buffer, aligns the two clocks, and the owner's comm
thread is the only thing that ever puts trace on the bus.** (Today the gather path is owner + **one**
satellite core — one remote buffer, one `XCORE_TRC_BUF_ADDR`; a second satellite's ring is not yet
requested or streamed.) For the
capture *mechanism* (the ThreadX hooks + the Loom hook) see the first section; for the cross-core
region this rides in see [xcore.md](xcore.md).

## What gets captured, and how (not special — existing seams)

Records captured into the ring are 8 bytes in one wire format, from two sources:

- **Thread swaps** — ThreadX's built-in **execution-change hooks**. Built with
  `TX_ENABLE_EXECUTION_CHANGE_NOTIFY`, as every board image is (`boards/common/tx_user.h`), the M7/M4 port calls `_tx_execution_thread_enter/exit` on
  *every* context switch (and the port brackets the SysTick tick). `boards/common/trace_hooks.c`
  just **implements those callbacks** — no scheduler instrumentation of our own.
- **ISRs** — *not* automatic for every interrupt. The port gives you the SysTick, but an
  application ISR is captured only if it **brackets itself** in `_tx_execution_isr_enter/exit` —
  which the CAN Rx handlers in a board's CAN glue (`boards/common/comm_glue_fdcan.c`,
  `boards/s32k358frdm/comm_glue_flexcan.c`) and the interrupt one core raises on the other
  (`boards/h755zi/doorbell.c`, `boards/s32k358frdm/xcore_release.c`) do. A new ISR wired straight into the
  vector table without those calls (or a wrapper that adds them) will **not** appear in the trace.
- **FB dispatch** — the Loom's own hook. The generated run loop calls `sched.run_profiled(clock)`
  and sets `trace_fb_hook_<thread>`, so each due handler is bracketed (`t0`, `dt`) and pushed as a
  record. A clean seam on the existing dispatch loop.

- **IO point service** — the same `trace_fb` seam, from the io thread. With `[trace] level =
  "all"` the generated io loop brackets **each point** it services and pushes a record carrying
  that point's own duration, so a slow ADC conversion or a pin that has begun misbehaving is
  visible in the trace it delays rather than folded into the thread's aggregate. Point ids
  continue the handler numbering and the manifest carries a row per point (#263, REQ-IO-025).
  The whole-pass sum the FB threads subtract as preemption (`io_exec_add`) is unchanged.

These push into the *same* ring on the *same* timebase (`trace_now_us()`), so a dump reads
`thread A → FB X enter → FB X exit → ISR (comm rx) → … → swap to thread B` as one interleaved
timeline. (Host caveat: the ThreadX **Linux** port doesn't call the execution-change hooks — they
exist for the real M7/M4 ports only — so real context-switch capture is a *target* feature; the
host relies on the FB hook + its polled model.)

Two record *classes* reach the host: the **THREAD / ISR / FB** records above, captured live in the
rings, and **CONTROL** records (`ctl_block`, `ctl_epoch`, and — for an imported satellite window —
`ctl_coreoffset`) that the packager *prepends* to each streamed chunk at dump time. A decoder must
treat CONTROL records as metadata (block framing, the epoch base, the core offset), not as workload
events.

## Where the buffers live

| Buffer | Where | What |
|---|---|---|
| the **ring** (per core) | `g_ring[256][8]` — a `static` in that image's `trace_hooks.c`, in **that core's own** bss/SRAM | the flight recorder each core fills; overwrites oldest |
| the **handoff cells** | in the shared window, one a core: `XCORE_TRC_REQ_ADDR`, `XCORE_TRC_ANS_ADDR` | the owner's `{req_seq, op}` and the satellite's `{ack_seq, count, svc_us}` |
| the **shared record buffer** | `XCORE_TRC_BUF_ADDR` (256×8), in the satellite's half of the window | where a satellite copies a *snapshot* of its ring for the owner to read |

So the rings themselves are **private** — the only cross-core trace memory is the two small handoff
cells and the one shared snapshot buffer. A satellite's ring is never mapped into the owner; it is
*copied* into the shared buffer on demand.

## Who sends it

**The bus owner's comm thread — and only it.** A satellite never touches the bus for trace: it
merely copies its own ring into the shared buffer when asked (in its normal app loop, via
`xcore_trace_service`, ~one poll per tick). The owner freezes its own ring, imports each
satellite's snapshot over the handoff, aligns the clocks, and streams every record out on the
trace `record` id.

## The dump sequence

Three **distinct** host commands drive it — `ARM`, `STOP`, `DUMP` (opcodes in
`comm/trace/control.v`). They are separate presses, not one: capture runs live between ARM and
STOP, the **freeze + both-core snapshot happens at STOP**, and DUMP only *streams* an
already-frozen buffer — a DUMP sent before a STOP returns `NOT_READY` (`handle_cmd` only dumps a
`.full`/`.frozen` buffer).

```mermaid
sequenceDiagram
    participant Host as blobly_net
    participant Comm as Owner comm thread<br/>(trace module, CM7)
    participant OwnRing as CM7 ring
    participant Cell as handoff cell +<br/>shared buf (SRAM4)
    participant Sat as Satellite loop<br/>(xcore_trace_service, CM4)
    participant SatRing as CM4 ring

    Host->>Comm: cmd ARM (cmd id)
    Comm->>OwnRing: start() — clear, capture live
    Comm->>Cell: xcore_trace_req(1) — satellite arm
    Sat-->>Cell: poll: new req
    Sat->>SatRing: start() — clear, capture live
    Note over OwnRing,SatRing: both cores capturing until STOP

    Host->>Comm: cmd STOP (cmd id)
    Comm->>OwnRing: stop() — freeze at current fill
    Comm->>OwnRing: trace_snapshot() → owner scratch (load_snapshot)
    Comm->>Cell: xcore_trace_req(2) — freeze+snapshot  (stamp t1)
    Sat-->>Cell: poll: new req
    Sat->>SatRing: stop() — freeze
    Sat->>Cell: copy ≤256 recs → shared buf,<br/>write count + svc_us, ack
    Comm-->>Cell: poll: ack seen (stamp t3) → offset = svc_us − (t1+t3)/2, bound = rtt/2

    Host->>Comm: cmd DUMP (cmd id)
    Comm->>Comm: import satellite snapshot (load_remote,<br/>prepends the offset record)
    Comm->>Host: stream CM7 scratch + CM4 snapshot on record id<br/>(ISO-TP multi-block, carrying the offset)
    Note over Host: reassemble → both cores on one timeline<br/>(owner_time = CM4_time − offset)
```

## Does the dump block the bus? No — it interleaves

Each trace `produce()` call emits **one frame** and advances a **cursor** that persists across passes
(`dump_pos` for the raw stream; `local_from` / `remote_from` for the ISO-TP block dump). But the comm
thread doesn't call it just once per pass — the generated `trace_produce_drain` is a
`for ch.tx_ready() && g_tm.produce(...)` loop, so a pass enqueues frames **until the CAN TX FIFO
pushes back** (`tx_ready()` goes false). So it's a *bounded burst per pass*, not one-frame-per-pass —
but the bound is real: the moment the FIFO is full the loop yields, and on the next pass the comm
thread still drains rx, sends telemetry, sends cyclic signals, and runs NM — all at their normal
cadence; on a multi-bus owner the other buses keep forwarding too, because the loop **never blocks**
inside the dump. Two further brakes: the ISO-TP dump only advances on the host's **flow-control**
frames (`dump_fc`), so the host paces it, and the burst is **`tx_ready`-gated**, so real traffic
that arrives between passes gets the tx slot first.
The deliberate trade-off is that a dump takes *longer* (spread thin) rather than *freezing* the bus
— the ECU keeps running its real traffic while it hands out a diagnostic capture.

## The clock correlation (why the two cores line up)

Each core counts `trace_now_us()` from its *own* first tick, so their zeros differ. The snapshot
round trip measures the gap: the owner stamps **t1** as it releases the request, the satellite
stamps **svc_us** as it services (the middle of the exchange), the owner stamps **t3** when it
first sees the ack. Then

    offset = svc_us − (t1 + rtt/2)     bound = rtt/2       (rtt = t3 − t1)

is the satellite-minus-owner skew, so the host maps a satellite stamp onto the owner's clock by
**subtracting** it — `owner_time = satellite_time − offset` (`comm/trace/trace.v::new_core_offset`)
— with a residual uncertainty the host *shows* rather than rounds away. If no round trip has closed — or the modular u32 math admits an implausible >60 s skew (a
restart aliasing across the ~71-min wrap) — the owner emits **no** correlation, so the host shows
"not measured" instead of a confident lie. (A 64-bit svc stamp is the real close-out, bench-queued.)

## Config

The `[trace]` block names the four CAN ids and the depth:

```toml
[trace]
enabled        = true
bus            = "can0"
level          = "all"     # "all" uses run_profiled (per-FB brackets) on top of the swap hooks
buffer_records = 256       # = the ring depth (trace_hooks.c RING_CAP)
mode           = "ring"    # flight recorder: overwrite oldest
cmd            = 0x7E8     # host -> owner: arm / stop / dump (+ a core_mask, see below)
rsp            = 0x7E9     # owner -> host: why capture stopped, counts
record         = 0x7EA     # owner -> host: the record stream (ISO-TP, multi-block)
dump_fc        = 0x7EB     # host -> owner: ISO-TP flow control for the stream
```

**`core_mask` caveat.** Bit *i* of the mask (cmd `data[6..7]`; `0` defaults to core 0) selects which
cores act. It gates the per-core *module* buffers (`Cmd.targets` in `control.v`) and which
satellite is forwarded to (`data[6] & 0x02`). It does **not** gate the owner's exec-hook C ring:
the generated owner (`trace_rx_arms`) arms/freezes/snapshots that ring on *any* trace cmd, *before*
the masked `on_cmd` runs. Two consequences of that ordering: an ARM addressed at the satellite alone
still clears the owner's live capture, and a satellite-only STOP (`core_mask = 0x2`) still freezes
the owner's C ring **and** `load_snapshot`s it into the owner's module buffer — so tooling that
targets only the satellite unexpectedly replaces the owner's snapshot too.

Nothing here is semihosting or a debug probe — the board dumps its own trace over CAN and runs
standalone (see [xcore.md](xcore.md) for the region, [telemetry.md](telemetry.md) for the live
CpuLoad path that shares the comm thread).
