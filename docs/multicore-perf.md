# Multicore performance: lock-free signal exchange

Goal: cross-core signal read/write must be **VERY** fast and must **never degrade
to spinning on a lock**, including for **non-scalar** (multi-field) signals.

## Design principles

1. **Share almost nothing.** Each partition has its own Loom scheduler and its own
   driver channel. Intra-partition signals are plain local memory — zero
   synchronization. Only signals that genuinely cross cores touch the IOC.
2. **No locks, anywhere, in steady state.** The IOC is lock-free. There is no
   mutex in any runtime path.
3. **No false sharing.** Every IOC slot is cache-line aligned and padded to whole
   cache lines, so a writer on one channel never invalidates another channel's
   line. This is the difference between "lock-free" and "actually fast."
4. **Single-writer per channel (SPSC).** Each IOC channel has exactly one `from`
   partition (enforced by config). This invariant is what makes the lock-free
   algorithms valid.

## IOC is a per-channel transport, not one fixed scheme

The IOC API (`publish`/`acquire`) is uniform; each channel picks a **transport**
by its timing needs, payload size, and memory budget. App/comm code never
changes. Software shared-memory backends today:

| transport | writer | reader | non-scalar snapshot | memory | failure mode |
|-----------|--------|--------|--------------------|--------|--------------|
| `seqlock` (1×) | wait-free | may retry | yes | 1× | reader starves if writer saturates |
| `triple` (3×) | wait-free | wait-free | always | 3× | none† (bounded, constant) |

† triple's wait-free `exchange` needs a **cross-core exclusive monitor** for the
IOC region — see *What the atomics require of the memory* below. seqlock
does not.

## How each transport is implemented

Both live in [`osal/osal_native.c`](../osal/osal_native.c) and share one shape:
a **cache-line-aligned, cache-line-padded** slot holding the payload (`[64]u8` +
length) plus a small atomic index/counter. Both assume **one writer per
channel** (SPSC) — that invariant is what makes them correct without locks. The
payload copy is a `volatile` byte loop (`vcopy`) so the compiler can't hoist or
reorder the data access across the atomic that guards it.

### seqlock (1×) — one buffer + a version counter

One buffer guarded by a sequence counter: **even = stable, odd = write in
progress, 0 = never written.**

```c
// writer (blob_ioc_write)
seq++  (-> odd, "in progress");  release-fence
write len; write data
store seq+1 (RELEASE)            // -> even, "published"

// reader (blob_ioc_read), retry loop
seq0 = load(ACQUIRE)
if seq0 == 0:   return empty     // never written
if seq0 is odd: retry            // writer mid-update
copy len, data;  acquire-fence
seq1 = load(ACQUIRE)
if seq0 == seq1: done            // counter unchanged across the copy -> consistent
else:            retry           // a write landed mid-copy -> torn, try again
```

The reader never blocks the writer but **may retry** if a write lands during its
copy — under a saturating writer that retry loop is the 4.6 µs worst case above.
Cheapest memory (1×) and the only valid scheme for **single-writer / many-readers**
fan-out (the `load_bench` fan-out reads use it).

**It's optimistic retry, not a spinlock.** No one takes a lock and no one owns
anything. The writer is **wait-free and oblivious to readers** — it bumps the
counter, copies, bumps again, never testing reader state (five readers or zero, it
does identical work). The reader doesn't *lock* either; it reads, then checks
whether the writer moved underneath it (`seq0 != seq1`, or `seq0` odd) and redoes
the copy if so. Consistency is **reader-detected, not writer-enforced**: the writer
may stomp the buffer mid-copy and the reader simply notices and copies again, so it
never returns torn data (the only undetectable tear would need 2³¹ writes during one
copy — never). One reader retrying never affects the writer or the other readers.

That is what makes seqlock the **fan-out** transport (one writer, *N* readers): all
readers share the one buffer (1× memory), and because they only *read* the shared
counter and payload they coexist freely and cannot starve the writer. Triple can't
do this — its reader *writes* the index via `exchange`, so it is strictly
single-reader; seqlock's read-only readers scale to any number. Example: a CAN
**Speed** signal written by the bus bridge and read by 5 FBs on 5 cores → one
seqlock slot, each reader independent. At an interval rate (Speed every 10–20 ms)
the writer is idle almost always, so the retry path is essentially never taken — the
4.6 µs cost only appears under a saturating writer. Across the *N* cores the readers
share one cache line, so each write invalidates it in every reader's cache and they
re-fetch: inherent to fan-out, and cheap.

There is no double buffer. It was the third choice and once the default: two buffers and an
active index, with nothing to stop the writer coming round to the buffer a preempted reader was
still copying. That reader got a mix of two values and no sign of it (612,686 torn reads below), so
it was removed; both remaining transports always hand over one whole value.

### triple buffer (3×) — three buffers, ownership rotated by one exchange

Three buffers and three indices — `{wb writer-back, shared published|DIRTY,
rf reader-front}` — that are **always a permutation of {0,1,2}**. Each side owns a
private buffer the other never touches; a single atomic exchange rotates ownership.
The low 2 bits of `shared` are the index; bit 2 is a **DIRTY** flag ("published
since the reader last took it").

```c
// writer (blob_ioc_pub)
write buf[wb]                              // fill our private back-buffer
old = exchange(shared, wb | DIRTY) (ACQ_REL)
wb  = old & IDX                            // old published buffer becomes our back-buffer

// reader (blob_ioc_acq)
cur = load shared (ACQUIRE)
if cur & DIRTY:                            // new data since last time
    old = exchange(shared, rf) (ACQ_REL)   // swap our front in, take the published one
    rf  = old & IDX
copy buf[rf]                               // always a private buffer -> never torn
```

Writer and reader each keep their own buffer and only ever swap the *third* one
through `shared`, so neither waits and there is no shared payload to tear on —
**wait-free for a payload of any size or shape.** The DIRTY bit lets a reader
polling faster than the writer skip the exchange and just re-read its current
front, so a fast poller costs a single atomic load. Costs 3× memory; reserve it
for the few channels with a saturating writer that still need wait-free, tear-free
reads. Indices start at the permutation `{wb=0, shared=1, rf=2}` (`init_db_indices`).

The `ACQ_REL` on each exchange is the publish/observe barrier: **release** so the
payload write is visible before the index that publishes it, **acquire** so the
peer sees the payload of the buffer it just took.

### one word (1×) — no buffers, for a value the core stores in one step

An aligned 32-bit store is a single step on every core we build for: a reader sees the old value
or the new one, never half of each. All three schemes above exist for payloads wider than that. So
on target a cell of 4 bytes or less between threads of one core is the word itself
(`boards/common/ioc.h`, `IOC_WORD`):

```c
// writer
store word = value (RELEASE)
store published = 1 (RELEASE)              // sticky: never cleared

// reader
if load published (ACQUIRE):  value = load word (ACQUIRE), ever = true
else:                         value = 0,                   ever = false
```

What the triple buffer's DIRTY bit also gave was "has this ever been published", and it was
cleared by the read that took the value. Here that is a flag of its own, stored after the value and
never cleared, so no read can use up the only publication. There is no exchange, so no
`LDREX`/`STREX` and no interrupt mask either.

It says nothing about two signals together: values that must be seen as one belong in one struct
signal, which is wider than a word and takes the triple buffer. On host the variants above are
still picked by `transport`.

### What a signal costs in RAM (target)

Between threads of one core, a signal pays for its own size and a few bytes of bookkeeping:

| the signal | its cell | bytes |
|---|---|---|
| a scalar of one word (`bool` … `u32`, `f32`) | the word and a published flag (`ioc_pool.c`) | **5** |
| two words published together (a `u64` a DID reads, a two-field parameter) | three slots of 8 and 4 control bytes (`ioc_pool.c`) | **28** |
| a struct of up to 4 bytes (a checked received signal, an eth signal, a signal between two FBs) | the word and 4 bytes of bookkeeping (`iocb.c`) | **8** |
| a struct of *n* bytes, *n* > 4 (*n* rounded up to a word) | three slots and 8 bytes of bookkeeping (`iocb.c`) | **3*n* + 8** |

So a node with 1,000 one-word signals between its threads pays 5 KB in scalar cells, or 8 KB in
struct cells (`tools/loom2v/many_signals_test.v` generates such a node). The generator puts no limit
on the count. A signal between two FBs on one thread has no cell at all: it is a field.

Between two FBs on *different* threads of one core the cell is `iocb.c`'s
(`tools/loom2v/gen_xthread.v`). A signal of up to 4 bytes needs one, however many threads read it,
because a load of the word takes nothing from another reader. A wider one is a triple buffer, which
has one reader, so it needs one **per reader thread**: a 12-byte signal two other threads read is
2 × 44 bytes. The writer's thread keeps a copy of its own only when an FB there reads the signal, or
a reset restores it.

The threads' stacks are sized to the signals too (`tools/loom2v/gen_stack.v`), because their frames
hold them, measured with `-fstack-usage`:

| the thread | holds, per signal | its stack |
|---|---|---|
| an FB thread | about 16 bytes for each `u32` one handler reads, 4 for each it writes | 4 KB, more when a handler's ports need it |
| the comm thread | 8 bytes for each signal it sends (the last time) | 4, 8 or 16 KB by its modules, plus that past 64 signals |
| the eth thread | about 240 bytes for each event (its `com.TxState` and two 64-byte payloads) | by the events; 5.25 KB with `telem`'s five |

A node that receives over Ethernet also holds the datagram it is reading, `someip.max_datagram` =
1472 bytes, once and outside the eth thread's stack.

An FB thread pays for its largest handler only, since handlers run one after another. So a thousand
signals read by one handler cost it 16 KB of stack, and read by twenty handlers of fifty, under 1 KB.

Two things keep it there:

- **The pools are the node's own.** `loom2v` counts the cells and writes `gen/ioc_cells.h`;
  `ioc_pool.c` and `iocb.c` allocate exactly that. The one-word cells are numbered first, so the
  words and their flags are two plain arrays with no padding.
- **Nothing is rounded to a cache line.** Padding to a line stops two *cores* from fighting over it.
  These cells are shared by threads of one core, which see one cache, so neighbours in a line cost
  nothing. A cell that two cores share is another matter and lives elsewhere (`xioc.h`, the shared
  window).

The payload is copied a word at a time, not a byte at a time, which is why a slot is whole words.
The host's channels are not packed this way: `osal/osal_native.c` pads each to a line, because there
the partitions do run on different cores.

### What the atomics require of the memory (local vs global monitor)

The two schemes don't make the same hardware demand. On Cortex-M7 the atomics
compile to:

```
load  (relaxed/acquire)  ->  LDR        (+ DMB ish on acquire)      // seqlock
store (release)          ->  DMB ish + STR                          // seqlock
exchange (acq_rel)       ->  DMB + LDREX/STREX retry loop + DMB      // triple, MCU_EXCLUSIVES 1
                             or LDRB + STRB between DMBs, interrupts masked  // MCU_EXCLUSIVES 0
```

**seqlock uses only plain load/store.** The memory just has to give
single-copy atomicity for an aligned 32-bit access — architectural on any Normal
memory — and honour the `DMB` barrier. No exclusive-access signalling at all. On a
**cache-coherent** multicore that is everything you need; on a **non-coherent** one
the region must additionally be **non-cacheable or explicitly cache-maintained** so
the barrier's *ordering* turns into cross-core *visibility* (the coherency axis —
see *Cache coherency & placement* below). That is a separate concern from the
monitor.

**triple's exchange follows the MCU.** The board's `board.mk` states `MCU_EXCLUSIVES`
([`boards/common/mcu_features.h`](../boards/common/mcu_features.h)) and `ioc_swap`
(`boards/common/ioc.h`) is built by it:

| | exclusives (the STM32H7s) | masked (the S32K358) |
|---|---|---|
| the exchange | `LDREXB`/`STREXB` | a byte load and store with PRIMASK set |
| interrupts | never held off | held off for those few instructions |
| repeats | only when an exception lands between the two | never |
| privilege | none needed | privileged code only (`CPSID` does nothing otherwise) |
| between two cores | not atomic on the H755 | not atomic |

The S32K358 masks because NXP's manual says the S32K3 does not support the exclusive
instructions; `scripts/check_exclusives.sh` refuses an image for it that holds one.

**`LDREX`/`STREX`**, the load-/store-exclusive pair, depend on the ARM **exclusive monitor**:

- the **local monitor** is per-CPU — it tags an address range on a `LDREX` and
  clears it on any intervening write, so `STREX` can tell whether the read-modify-
  write stayed exclusive. This alone is enough on a **single-core** part (the H735):
  the one core both sets and checks the tag.
- **cross-core** exclusivity needs a **global monitor** implemented in the
  interconnect/memory for that region — the bus-level exclusive-access channel (AXI
  `*LOCK`/exclusive transactions) that lets one core's `STREX` fail when another core
  wrote the line in between. Without it — non-cacheable SRAM on many parts, Device
  memory, or an interconnect with no exclusive support — `STREX` is *unpredictable*:
  it typically livelocks (always fails) or silently isn't atomic.

So the requirement ladder:

| scheme | what the IOC memory must provide |
|---|---|
| seqlock | aligned word + `DMB`; on non-coherent multicore, non-cacheable / cache-maintained for visibility |
| triple | the above **+ a cross-core global exclusive monitor** for the region |

**Rule of thumb:** on a multicore target whose shared SRAM has no global monitor,
keep cross-core channels off the triple buffer. The H755's cores do not arbitrate
`LDREX`/`STREX` against each other (162 torn reads in 200k), so its cross-core signals
ride **`xioc`** ([`boards/common/xioc.h`](../boards/common/xioc.h)): sequence-stamped
slots written with plain stores, no exclusive access, derived from where the FBs sit
rather than configured ([`xcore.md`](xcore.md)). seqlock stays valid because
it never takes an exclusive lock.

## Measured (host, 2 pinned cores, 64-byte non-scalar record, 1 s/side)

```
 saturated writer (worst case):
  seqlock 1x  :   216200 reads  (4625.35 ns/op)  torn=0        <- reader spins on retries
  double 2x   :  6404140 reads  ( 156.15 ns/op)  torn=612686   <- why it was removed
  triple 3x   :  6701371 reads  ( 149.22 ns/op)  torn=0        <- wait-free, tear-free on this host†
 paced writer @100us (realistic "signals at intervals"):
  seqlock 1x  : 30073529 reads  (  33.25 ns/op)  torn=0
  double 2x   : 28127863 reads  (  35.55 ns/op)  torn=0
  triple 3x   : 29659307 reads  (  33.72 ns/op)  torn=0
```

**Takeaway:** at an interval rate the two are equally fast. `triple` is the default because it
never retries and is what a board runs between threads; `seqlock` serves a signal with several
readers, or one where 3× the memory is too much.

## Running the benchmarks

`make bench` runs all three:

- **`ioc_bench`** — IOC transport cross-**thread** (2 pinned cores): the table above.
- **`ioc_bench_mp`** — IOC transport cross-**process** (fork-per-core + `MAP_SHARED`):
  the AMP model a per-core ThreadX instance sits on (see `threadx-amp.md`). Proves
  the lock-free IOC works across processes, not just threads (~200 ns/op, tear-free).
- **`loom_bench`** — the **Loom scheduler**'s dispatch tax: a static-table scan +
  indirect call, ~**0.7–0.95 ns per handler dispatch** (32-handler tick ≈ 22 ns).
  Negligible next to the IOC transfer — scheduling is not the cost, the data hop is.
- **`load_bench`** — a whole-system load *micro-model*: 4 cores (fork-per-core,
  shared IOC), **8 CAN buses on core0**, **50 FBs per core**, each FB reading 10 +
  writing 10 signals (CAN-bridged + cross-core internal) every 10 ms. Fan-out reads
  use the **seqlock** transport (single-writer / multi-reader — the valid transport
  when many FBs read one signal). Reports per-core CPU load:

  ```
  core  role              load    work/cycle
   0    8 buses + 50 FBs  1.89%   192 us     <- carries the 8 bridges' codec + IOC
   1    50 FBs            1.32%   134 us
   2    50 FBs            1.22%   124 us
   3    50 FBs            1.23%   125 us
  ```

  **Takeaway:** a busy ECU (8 buses, 200 FBs, ~4k signal ops/cycle) sits at **~2%**
  per core at the 10 ms rate — the IO core (core0) ~40 % heavier from CAN codec, and
  ~50× headroom before saturation. This is a hand-written model of the *work*; for
  the same load through the real generated stack on real vcans, see below. The
  constants at the top of the bench are tunable.

## Real-stack scale benchmark (`examples/scale` + `make bench-scale`)

The same shape, but through the **actual generated stack** on real SocketCAN: a
4-core / 8-bus / **200-FB** example whose config *and* FB handlers are generated
(`tools/scale_gen`), built by the normal generators, run on `vcan0..7` with
`cangen` traffic. Each partition is a core-pinned thread (core0 also hosts the 8
bus-bridge threads); CPU is sampled per-thread from `/proc` and summed by core:

```
core  role              load
 0    8 buses + 50 FBs  ~3.8%   <- 8 real bridge threads (recv + codec) + 50 FBs
 1    50 FBs            ~1.5%
 2    50 FBs            ~1.4%
 3    50 FBs            ~1.5%
RAM:  ~2.1 MB VmRSS  (~0.7 MB Pss), 13 threads
```

The IO core is ~2.5× the app cores here (vs ~1.4× in the micro-model) because core0
runs **eight real bridge threads** polling SocketCAN, not inline codec.

**Footprint** (built `-gc none` — the runtime doesn't allocate, so no collector):
448 KB binary (`.text` 378 KB, `.bss` 149 KB — most of it the IOC channel pool),
~2.1 MB RSS / **~0.7 MB Pss** for 200 FBs across 8 buses. (The default Boehm GC
would add ~180 KB code, ~255 KB `.bss`, ~1.6 MB Pss, and ~15 marker threads — none
of which a no-alloc runtime needs.) `make cfile` keeps the generated C the compiler
used (`bin/app.c`, ~32k lines / 1.4 MB) for inspection.

## Hardware transports (not built)

Real automotive MCUs provide dedicated IPC hardware that maps onto the same
per-channel transport slot — so you get isolation/throughput **without** the
software memory cost:

| HW mechanism | maps to | why / when |
|--------------|---------|------------|
| **HW semaphore** (NXP SEMA42, ST HSEM, AURIX) | guards a **1× single buffer** | hardware-arbitrated mutual exclusion, a few cycles, bounded — no software spin, no 2×/3× SRAM. Best for memory-tight channels with low contention. |
| **Inter-core DMA** | fills the writer's back buffer, then publishes it | the DMA engine moves the payload; cores spend ~0 cycles copying. Wins for **large** records and frees CPU. |
| **HW mailbox / messaging unit** (NXP MU, ST IPCC, TI IPC) | small fixed message + **doorbell IRQ** | best for **events/commands** and as the *notify* half: replace a polling `acquire` with an interrupt when new data lands. |

None of these is built, so `[[signal]] transport` takes `triple` and `seqlock`
only: the build refuses any other name rather than build something else under it.

## Cache coherency & placement (target reality)

Many multicore automotive parts are **not** fully cache-coherent across cores.
IOC shared memory must therefore live in a non-cached shared SRAM region (or be
explicitly cache-maintained). HW mailbox/DMA transports would sidestep this because the
peripheral, not a shared cache line, carries the data. The OSAL backend owns this
placement; app/comm code is unaffected.

## Notes

The seqlock and triple algorithms above are the **host/sim** backends; the
per-channel transport choice is config (`[[signal]] transport = …` in
`config/ecu.toml`) and the generators pick the OSAL call for it,
so app/comm code never sees which scheme a channel uses. On a `[target]` node the setting has
no effect — the generator picks the mechanism from where the FBs sit — and `ecucheck` warns
when a config states it there. On a non-cache-coherent
target the shared slots must live in non-cached shared SRAM (see *Cache coherency*
above); the math (permutation of buffers, single atomic index) is unchanged.
