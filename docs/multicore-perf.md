# Multicore performance: lock-free signal exchange

Goal: cross-core signal read/write must be **VERY** fast and must **never degrade
to spinning on a lock**, including for **non-scalar** (multi-field) signals.

## Design principles

1. **Share almost nothing.** Each partition has its own Loom scheduler and its own
   driver channel. Intra-partition signals are plain local memory — zero
   synchronization. Only signals that genuinely cross cores touch the IOC.
2. **No locks, anywhere, in steady state.** The IOC is lock-free. There is no
   mutex in any runtime path.
3. **Single-writer per cell (SPSC).** Each cell has exactly one writing thread
   (enforced by config), and one reading thread where it is wider than a word. This
   invariant is what makes the lock-free algorithms valid.
4. **One implementation.** The PC runs the boards' cells, not a stand-in for them, so a
   host test of a signal is a test of what the board does with it.

## The signal cells: one code on the PC and on the boards

A signal between two threads is carried by a **cell**. Nothing about it is configured: its form
follows from its size, how many cells it has from its readers.

| the signal's struct | the cell | writer | reader | readers |
|---|---|---|---|---|
| up to 4 bytes | one aligned **word** | wait-free | wait-free | any number |
| wider | a **triple buffer** | wait-free | wait-free | one; the generator makes a cell per reading thread |

The code is [`boards/common/ioc.h`](../boards/common/ioc.h) and the pool of struct cells over it,
[`boards/common/iocb.c`](../boards/common/iocb.c). A board links it with a pool sized to its node; the
PC compiles the same file ([`osal/osal_cells.c`](../osal/osal_cells.c)) with one size for every
program (4096 cells, 240 KB; the generator refuses a node past it). The generated code makes the same
calls on both: `iocb_cfg` before the first thread, then `iocb_pub`, `iocb_get`, and
`iocb_get_ever`, which also says whether anything was ever published. Before the first publication
a read gives zeros. What differs between two boards, how the triple buffer's exchange is made, is
the MCU's (`MCU_EXCLUSIVES`, below); the PC uses the atomic exchange.

Between two *cores* of a board the cells are not used: see
[What the atomics require of the memory](#what-the-atomics-require-of-the-memory-local-vs-global-monitor).
The PC's cores are cache-coherent, so its partitions share the one pool wherever they are pinned.

Until December 2026 the PC had cells of its own (a sequence-stamped buffer with retrying readers, a
triple buffer and a double buffer, chosen by `[[signal]] transport`), each padded to a cache line. A
test on the PC then ran an algorithm no board ran, so they and the key are gone.

### triple buffer (3×) — three buffers, ownership rotated by one exchange

Three buffers and three indices — `{wb writer-back, shared published|DIRTY,
rf reader-front}` — that are **always a permutation of {0,1,2}**. Each side owns a
private buffer the other never touches; a single atomic exchange rotates ownership.
The low 2 bits of `shared` are the index; bit 2 is a **DIRTY** flag ("published
since the reader last took it").

```c
// writer
write buf[wb]                              // fill our private back-buffer
old = exchange(shared, wb | DIRTY) (ACQ_REL)
wb  = old & IDX                            // old published buffer becomes our back-buffer

// reader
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
front, so a fast poller costs a single atomic load. The reader *writes* `shared`, which is why there
is one reader per cell. Indices start at the permutation `{wb=0, shared=1, rf=2}`.

The `ACQ_REL` on each exchange is the publish/observe barrier: **release** so the
payload write is visible before the index that publishes it, **acquire** so the
peer sees the payload of the buffer it just took.

### one word (1×) — no buffers, for a value the core stores in one step

An aligned 32-bit store is a single step on every core we build for: a reader sees the old value
or the new one, never half of each. The triple buffer exists for payloads wider than that. So
a cell of 4 bytes or less is the word itself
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
signal, which is one word when it fits and takes the triple buffer when it does not.

### What a signal costs in RAM (target)

Between threads of one core, a signal pays for its own size and a few bytes of bookkeeping:

| the signal | its cell | bytes |
|---|---|---|
| a scalar of one word (`bool` … `u32`, `f32`) | the word and a published flag (`ioc_pool.c`) | **5** |
| two words published together (a `u64` a DID reads, a two-field parameter) | three slots of 8 and 4 control bytes (`ioc_pool.c`) | **28** |
| a struct of up to 4 bytes (a checked received signal, an eth signal, a signal between two FBs) | the word and 4 bytes of bookkeeping (`iocb.c`) | **8** |
| a struct of *n* bytes, *n* > 4 (*n* rounded up to a word) | three slots and 8 bytes of bookkeeping (`iocb.c`) | **3*n* + 8** |
| the signals of one received frame that a thread reads, two or more (`tools/loom2v/gen_frame.v`) | one struct with every value, one status and one lost count, in a cell as above | **3*n* + 8** for the frame |

**A received frame is one value.** Its signals arrive together, one thread decodes them and one check
covers them all, so a thread that reads two or more of them gets them from one cell, in one read:
they are always of one reception, and the status and the lost count are there once. Eight checked
16-bit signals are 20 bytes and so a 68-byte cell, where a cell each was 8 × 32. A frame without a
check has nothing to share, and there this costs RAM: four `u16` are 32 bytes in one cell and 20 in
four words. It is the price of never seeing half of one frame beside half of the next. A signal read
alone, a queued one and one received over SOME/IP keep their own.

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
| an FB thread | 12 bytes for each `u32` one handler reads (the copy the FB is handed, and the two words it is read into), nothing for one it writes. On a second core with an image of its own, 16 for each `u32` from the main core's image and 4 for each it sends there | 4 KB, more when a handler reads that much |
| the comm thread | 8 bytes for each signal it sends (the last time) | 4, 8 or 16 KB by its modules, plus that past 64 signals |
| the eth thread | nothing: its events are packed and unpacked in shared buffers outside it | 4 KB |

A node on Ethernet also holds, once and outside the eth thread's stack, the datagram it is reading
(`someip.max_datagram` = 1472 bytes), the one it is sending (16 bytes and its largest event) and the
signals of the event it is working on (the largest event's).

An FB thread pays for its largest handler only, since handlers run one after another. So a thousand
signals read by one handler cost it 12 KB of stack, and read by twenty handlers of fifty, 600 bytes.

The ports themselves, a handler's inputs and outputs, are not on the stack: they lie in the thread's
application memory ([memory-protection.md](memory-protection.md#application-memory)), one place that all
its handlers share, as large as the largest of them. The FBs' own state is beside them. The whole is
padded to what one region of the memory protection unit covers: an eighth more at most, or up to 256
bytes for a small one. It also starts at a multiple of a power of two, so a gap may be left in front of
it.

#### What a large event costs

A SOME/IP event may carry 1,400 bytes ([someip.md](someip.md)), and its price is a multiple of its size,
which `loom2v` prints for every event over 64 bytes. For a payload of *n* bytes in one signal:

| where | bytes | *n* = 200 | *n* = 1,400 |
|---|---|---|---|
| its cell between the FB's thread and the eth thread | 3*n* + 8 | 608 | 4,208 |
| the payload last sent, only where a change sends it (`event`, `mixed`) | *n* | 200 | 1,400 |
| the thread's application memory, for a handler that reads or writes it; only the handler with the largest ports counts | *n* | 200 | 1,400 |
| the stack of the FB's thread, for a handler that reads it | *n* | 200 | 1,400 |

`h723_someip` (then system_full's `telem`) with one 1,400-byte event received and one sent on change (a trial build, not a committed
one) grew by 608 bytes of code and 16,632 of RAM: 2,800 of it application memory, for one handler that
reads one and writes the other. gcc reports 1,456 bytes for the frames of the handler and the FB
function under it, and the generator reserves 5,120 for that thread. The eth
thread's own frame stayed at 2,360 bytes. All of this is calculated or read from the build, nothing
is timed on a board. A large event costs copies too: each publish and each read copies the whole
struct, so it belongs on a handler that runs when there is something to send, not on the fastest one.

Two things keep the rest small:

- **The pools are the node's own.** `loom2v` counts the cells and writes `gen/ioc_cells.h`;
  `ioc_pool.c` and `iocb.c` allocate exactly that. The one-word cells are numbered first, so the
  words and their flags are two plain arrays with no padding.
- **Nothing is rounded to a cache line.** Padding to a line stops two *cores* from fighting over it.
  These cells are shared by threads of one core, which see one cache, so neighbours in a line cost
  nothing. A cell that two cores share is another matter and lives elsewhere (`xioc.h`, the shared
  window).

The payload is copied a word at a time, not a byte at a time, which is why a slot is whole words.
The PC's cells are packed the same way, so there two cores may write into one cache line; it costs
some speed (the table below) and no correctness.

### What the atomics require of the memory (local vs global monitor)

The word and the triple buffer don't make the same hardware demand. On Cortex-M7 the atomics
compile to:

```
load  (relaxed/acquire)  ->  LDR        (+ DMB ish on acquire)      // word, xioc
store (release)          ->  DMB ish + STR                          // word, xioc
exchange (acq_rel)       ->  DMB + LDREX/STREX retry loop + DMB      // triple, MCU_EXCLUSIVES 1
                             or LDRB + STRB between DMBs, interrupts masked  // MCU_EXCLUSIVES 0
```

**The word, and `xioc` between cores, use only plain load/store.** The memory just has to give
single-copy atomicity for an aligned 32-bit access — architectural on any Normal
memory — and honour the `DMB` barrier. No exclusive-access signalling at all. On a
**cache-coherent** multicore that is everything you need; on a **non-coherent** one
the region must additionally be **non-cacheable or explicitly cache-maintained** so
the barrier's *ordering* turns into cross-core *visibility* (the coherency axis —
see *Cache coherency & placement* below). That is a separate concern from the
monitor.

**The triple buffer's exchange follows the MCU.** The board's `board.mk` states `MCU_EXCLUSIVES`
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
| word, `xioc` | aligned word + `DMB`; on non-coherent multicore, non-cacheable / cache-maintained for visibility |
| triple buffer | the above **+ a cross-core global exclusive monitor** for the region |

**Rule of thumb:** on a multicore target whose shared SRAM has no global monitor,
keep cross-core channels off the triple buffer. The H755's cores do not arbitrate
`LDREX`/`STREX` against each other (162 torn reads in 200k), so its cross-core signals
ride **`xioc`** ([`boards/common/xioc.h`](../boards/common/xioc.h)): sequence-stamped
slots written with plain stores, no exclusive access, derived from where the FBs sit
rather than configured ([`xcore.md`](xcore.md)).

## Measured (PC, 2 pinned cores, 1 s/side)

```
 saturated writer (worst case):
  word, 4 B   :      4793562 reads  (208.61 ns/op)  torn=0
  triple, 64 B:      3072853 reads  (325.43 ns/op)  torn=0
 paced writer @100us (realistic "signals at intervals"):
  word, 4 B   :     34360457 reads  (  29.1 ns/op)  torn=0
  triple, 64 B:     24775016 reads  ( 40.36 ns/op)  torn=0
```

Most of a paced read is the benchmark reading its clock. **Takeaway:** a word is the cheaper of the
two, neither ever retries, and neither tears.

For the record, what the PC ran before, with a 64-byte record and a saturated writer: the sequence-stamped buffer
made its reader retry (216,200 reads, 4625 ns each), and the double buffer handed over 612,686 torn
values in 6.4 million reads, two buffers having nothing to stop the writer coming round to the one a
preempted reader is still copying. That is why a wide cell has three.

## Running the benchmarks

`make bench` runs these:

- **`ioc_bench`** — the signal cells cross-**thread** (2 pinned cores): the table above.
- **`ioc_bench_mp`** — the signal cells cross-**process** (fork-per-core + `MAP_SHARED`):
  the AMP model a per-core ThreadX instance sits on (see `threadx-amp.md`). Proves
  the lock-free IOC works across processes, not just threads (~200 ns/op, tear-free).
- **`loom_bench`** — the **Loom scheduler**'s dispatch tax: a static-table scan +
  indirect call, ~**0.7–0.95 ns per handler dispatch** (32-handler tick ≈ 22 ns).
  Negligible next to the IOC transfer — scheduling is not the cost, the data hop is.
- **`load_bench`** — a whole-system load *micro-model*: 4 cores (fork-per-core,
  shared IOC), **8 CAN buses on core0**, **50 FBs per core**, each FB reading 10 +
  writing 10 signals (CAN-bridged + cross-core internal) every 10 ms. Each
  signal has a cell per reading core, as the generator makes for a wide signal. Reports
  per-core CPU load (measured before the PC ran the boards' cells):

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

Real automotive MCUs provide dedicated IPC hardware that could carry a signal
between cores **without** the software memory cost:

| HW mechanism | maps to | why / when |
|--------------|---------|------------|
| **HW semaphore** (NXP SEMA42, ST HSEM, AURIX) | guards a **1× single buffer** | hardware-arbitrated mutual exclusion, a few cycles, bounded — no software spin, no 2×/3× SRAM. Best for memory-tight channels with low contention. |
| **Inter-core DMA** | fills the writer's back buffer, then publishes it | the DMA engine moves the payload; cores spend ~0 cycles copying. Wins for **large** records and frees CPU. |
| **HW mailbox / messaging unit** (NXP MU, ST IPCC, TI IPC) | small fixed message + **doorbell IRQ** | best for **events/commands** and as the *notify* half: replace a polling `acquire` with an interrupt when new data lands. |

None of these is built. If one is, it follows from the board and where the FBs sit, as the cells do;
it is not a key on the signal.

## Cache coherency & placement (target reality)

Many multicore automotive parts are **not** fully cache-coherent across cores.
IOC shared memory must therefore live in a non-cached shared SRAM region (or be
explicitly cache-maintained). HW mailbox/DMA transports would sidestep this because the
peripheral, not a shared cache line, carries the data. The OSAL backend owns this
placement; app/comm code is unaffected.
