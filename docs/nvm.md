# Persistence (non-volatile storage) — design

> Status (2026-12-18): **the S32K358 has a journal**, in the C40 data flash: four 8 KB sectors a
> half, behind `boards/s32k358frdm/flash_c40.c` (`examples/s32k358_threadx`; the bench results,
> a cut record and an unreadable segment among them, are in [s32k358.md](s32k358.md)).
>
> Status (2026-11-17): **the 0x27 failed-key state is a journal writer** — each level's wrong keys
> since its last correct key, saturating at `security_attempts`, one 10-byte record at the fixed
> block 0x044E, so neither a reset nor a power cycle between guesses buys fresh attempts
> ([diagnostics.md](diagnostics.md) §3.1). A ThreadX node that performs 0x27 — or unlocks by 0x29 Authentication, whose failed proofs
> are counted in the same record — must declare `[nvm]`;
> the RAM keep cell that carried the state across the server's own reset is gone. It is written only
> when it changes — a wrong key below the limit, a correct key clearing a count — so at most
> `security_attempts` times per level until a correct key, plus once by it, and a tester sending
> wrong keys can neither fill the journal for its other writers nor wear it past the wear check —
> no budget is needed. "The 0x27 failed-key state" below.
>
> Earlier (2026-10-07, #371): **the wear check covers every journal writer** — the persisted
> signals, the clean markers, the fault memory and the parameters — in one computation, the
> vehicle's rates declared in `[nvm.assume]` (see "Wear, proven per configuration" below).
>
> Earlier (2026-10-04, R7): **P4 is built** as the parameters' write path — a `[[param]]` is one
> record in this journal, coded with 0x2E on the `[[did]]` that names it, durable before the answer
> ([diagnostics.md](diagnostics.md) §3.4). The persisted signals still have no DID binding.
>
> Earlier (2026-10-04): the fault memory (diagnostics.md §3.3) persists in this journal — a
> status image and per-fault snapshot blocks, the journal's sectors now the board's (`bootmap.h`
> NVM_*, linked by the generator through `boards/common/nvm_map.c`).
>
> Earlier status (2026-09-27): **P1 and P2 are built** — the journal engine (`nvm/`, with the
> power-cut fuzz) incl. chained values, and the `persist` codegen — and **P3 is in use** on the
> ThreadX target (`examples/h755_threadx`, `system_full/nodes/domain`), its power-pull bench
> loop not yet recorded. **P4
> (writable DIDs backed by blocks) is not built** — it is the first step of parameters in
> [diagnostics.md](diagnostics.md) §3.4. Requirements: `requirements/nvm.toml` (draft,
> deriving from SYS-REQ-NVM-001). This page began as the design (2026-07-14); the phasing
> below records what landed. Fault-memory storage (freeze frames) is now designed in
> [diagnostics.md](diagnostics.md) §3.3 — chained values in this journal — which supersedes
> the "second wide-record journal" sketch in §"Diagnostics / fault memory" below.
> Companion decisions it leans on: the bootloader's flash driver
> ([bootloader.md](bootloader.md) — same `FlashOps`/`flash.c`), NM's coordinated
> sleep ([nm.md](nm.md) — the flush point), the signal model
> ([configuration.md](configuration.md)).

## The one idea: FBs get persistence through SIGNALS, not an API

A signal marked persistent is restored before the application's first activation and
journaled by the platform afterwards. The FB that owns it cannot tell it is
persistent — it reads and writes ports, period:

```toml
[[signal]]
name    = "OdoMeters"
fields  = { m = "u32" }
from    = "app"
to      = "app"
persist = "now"        # or "shutdown" — INTENT, not a tuning number
```

Two policies, declared as intent:

- `persist = "shutdown"` — survives orderly shutdowns: flushed at the NM sleep
  edges only. Settings, learned trims. Near-zero wear. After a CRASH (unclean
  mount) shutdown signals restore their declared DEFAULTS — a partial final
  flush must never masquerade as an orderly one, and marker-relative lookup
  (restore the value from the last COMPLETE epoch) is an engine vNext if a
  deployment needs crash-surviving shutdown values. That is the declared
  meaning, not a defect.
- `persist = "now"` — journaled on write, as fast as the system allows: staged
  wait-free by the wrapper, appended on the comm thread's next idle pass, FLOORED
  by the one global `[nvm] min_write_ms` (the system wear floor). Position,
  counters — anything that must survive a crash. The honest loss window is
  `floor + one comm pass` (milliseconds), and correctness never depends on a
  clean shutdown.

There is no per-signal interval knob: intent + one system floor. The generator
KNOWS each writing handler's period, so every `now` signal enters the generation-time
worst-case wear check (records/hour vs the sector budget, beside every other journal
writer — "Wear, proven per configuration" below) — binding `now` to an absurd writer
fails generation with the math in the error message. Wear is a
config-review fact, not a field surprise.

There is deliberately NO `nvm_read`/`nvm_write` in application code. An API would
break the pure In→Out handler contract and reproduce AUTOSAR's NvM surface
(ReadBlock/WriteBlock/job callbacks/result polling — the same pattern-zoo we refuse
at the port layer, [autosar-comparison.md](autosar-comparison.md)). One pattern:
declare it persistent, use it as a signal.

Explicit "save now" flows (end-of-line calibration, configuration writes) are NOT
FB work — they are the diagnostic path: a writable DID bound to the same storage
(the `[[did]]` machinery exists; binding lands in a later phase).

### Kept across a reset only: `retain`

A signal marked `retain = true` is kept across a reset and lost at power-on: restored before its
writer's first activation, as a persistent one is, from RAM that a system reset leaves alone, never
from flash. For state that must ride through a reset but must not outlive the car being switched
off, such as the power master's mode (docs/vehicle-power.md, Q15):

```toml
[[signal]]
name   = "PowerKept"
fields = { word = "u32" }
retain = true
```

The board's keep cell holds it (`boards/common/keep.c`, the board's `bootmap.h` `KEEP_ADDR` and
`KEEP_WORDS`: 16 words in D3 SRAM4 on the H735). Each retained signal takes a slot of its fields and
three words: a magic, an id naming the signal and its fields, and a check. A power-on leaves garbage
there, which they refuse (a supply dip that leaves the RAM intact counts as a reset), and a slot an image of another layout left is not read; then the signal
starts at its default. A slot is written after each activation of its writer, only when the value
changes. The generator refuses a retained signal that is also persistent, one that is not
node-internal or that no FB writes, one on a satellite partition, a field that is not `u32`, and
signals that do not fit the cell. On a host target nothing is kept: a process start is a power-on.

## Lifecycle

- **Restore**: at boot, the generated thread init seeds each persistent signal's
  cell from storage BEFORE the first dispatch — readers see the stored value from
  activation one. Missing/corrupt record → the signal's declared default (a fresh
  ECU behaves exactly like a config-default ECU).
- **Journal**: on change, rate-limited (`[nvm] min_write_ms`, generous default).
  A 32-byte record append costs microseconds — schedulable on the comm thread's
  idle path without disturbing the bus.
- **Flush**: NM's prepare-to-sleep is the natural quiet point — dirty values are
  written while the system is already quiescing. (Power loss between journal
  points loses AT MOST the newest values, never the store — see the format.)

## Storage format: an append journal over a flash sector pair

```
record (one 32-byte flash word — the program granularity, atomic by construction):
  [block_id u16 | len u16 | seq u32 | data ...20 | crc32 u32]
```

- **Append-only**: a new value is a new record; the mount scan takes the
  highest-seq record with a VALID CRC per block. A power cut mid-append leaves a
  torn record whose CRC fails — it is simply ignored: the previous value wins.
  Power-loss safety falls out of the format, exactly like the boot header's
  valid-mark-last rule.
- **Compaction (= the garbage collection)**: a superseded record is garbage the
  moment a newer seq lands — nothing marks it (flash bits are one-way; tombstones
  buy nothing), mount simply ignores it, and its only cost is sector space. When
  the cursor hits the sector end (or opportunistically at sleep-entry past a fill
  threshold), the latest value of every live block is copied into the partner
  sector with BUMPED seq — the copies strictly outrank the originals — and the old
  sector is erased. Crash mid-copy: mount unions both sectors, highest seq wins,
  consistent. Crash before the erase: full duplicates, copies win, the stale
  sector is detected (full + everywhere-outranked) and erased LAZILY at the next
  quiet point — never at mount, where a seconds-long erase would stall boot.
  Repeated crashes converge (idempotent). No sector headers, no state machine in
  flash: which sector is active is DERIVED from content (erased space + freshest
  records). Wear levels perfectly by construction (alternating erase); a wider
  ring is the linear-life upgrade. Whether the live set fits after compaction is
  a GENERATION-TIME check (the generator knows N) — never a runtime failure.
  Values > 20 bytes span CHAINED records (built — see "Chained values" below), up
  to `nvm.chain_data_max` = 634 B; larger values are refused by put() at runtime.
  (The persisted-SIGNAL codegen still takes only 1..2 unsigned fields — its own gate.)
- **Wear math** (H7: 128 KB sectors, 10k cycles): 4096 records/sector. Even one
  record per second sustained = one erase per ~68 min ≈ 1.3 years of CONTINUOUS
  max-rate writing per pair — and `min_write_ms` plus on-change gating keeps real
  traffic orders below that. More sectors in the ring = linear life extension.

## Dynamic data without a clean shutdown (position, odometer, hours)

One persistent signal = one block, and a multi-field signal ({x, y, angle}) is ONE
block — its fields restore coherently from one atomic record. Group values that
must survive together into one signal.

For a value that changes continuously on an ECU that may lose power at ANY moment,
declare `persist = "now"` — the sleep-entry flush is irrelevant to it; the floored
on-change journal is the mechanism, and the loss window is the global floor plus
one comm pass. The escalation ladder when that window must shrink further:

1. **Deadband in the FB** — quantize before writing, so "changed" means
   meaningfully changed (app logic, where it belongs).
2. **Last-gasp write** — the brown-out/PVD interrupt fires while bulk capacitance
   still holds milliseconds; one 32-byte record append costs tens of µs. One ISR,
   one append: exact at every power loss. Fits the format unchanged (a later
   phase, needs board support).
3. **Backend swap** — the engine sees only FlashOps: FRAM/EEPROM (byte-write, no
   wear limit) is a board-level backend for signals that write fast forever, not
   a redesign.
4. **Re-reference on unclean start** — the sleep flush writes a clean-shutdown
   marker record; a mount without one means the last session crashed, and the
   platform can expose that so an FB re-homes instead of trusting a stale value.
   Detection, not prevention — sometimes the correct system answer.

Wear reality check at 5 records/s continuous: ~190 days of NONSTOP writing per
sector pair (duty-cycled to 2 h/day ≈ 6 years); deadbands and the system floor
keep real traffic far below that, the generation-time wear check (REQ-NVM-010, every
journal writer — below) proves it per config, and rungs 2/3 exist for the outliers.

## Wear, proven per configuration (REQ-NVM-010)

Every record the journal is ever asked to write comes from a writer the generator wired, so the
generator bounds them all in ONE computation (`tools/loom2v/gen_wear.v`, after every block is
derived) and refuses a configuration that cannot last `[nvm] min_years`. The error names each
writer's share; a configuration that passes prints the same report at generation, so the numbers
are in every build log and in review.

**The writers, each at what the generated code does:**

| writer | records/hour |
|---|---|
| a `now` signal | its floored puts (writer period vs `min_write_ms`) plus a flush by every choreography run below — never more than its writer's activation rate (a write needs a change) |
| a `shutdown` signal | a flush by every choreography run, capped the same way |
| the clean markers | one per choreography run: every ECUReset; on an NM node both sleep edges of every cycle and every write that can land in bus sleep (a `now` put, a coding, any fault-memory write — REQ-NVM-014 re-runs the choreography after each) |
| the fault memory's status image | its writes × its records (2 + 10 B per fault, chained): per operation cycle `comm/fault` `cycle_images` = start + end + per DTC its first test and first failure + per snapshot DTC its claim; per 0x14 `clear_images` (its own write and the requalification it reopens); per 0x85 change one; for the crash fault (`on = "crash"`), which has one result a start and none a 0x14 reopens, `start_images` instead: one per cycle, any of which may be a start's first, and its snapshot's claim per crash; one more per flush that can carry deferred occurrence counters (the NM sleep edges and the `now` puts inside the cycle-end barrier's grace, every ECUReset, a tester's or the memory's own write in bus sleep) |
| the fault memory's snapshots | one capture per snapshot DTC per cycle and per 0x14 (`captures_per_cycle`), the crash fault's one per crash, its block's records, and one tombstone record per capture |
| the parameters | one record per accepted 0x2E coding |
| the 0x27 failed-key state | `security_attempts` records per served level once over `min_years` (the counts a tester without the key may leave, which nothing but a correct key clears), plus `security_attempts` + 1 per correct-key unlock, `unlocks_per_day` of them — however many wrong keys a tester sends (`comm/uds` `sa_store_test.v` holds the server to it); on an NM node each write is also a choreography run |

The **debounce counters are never written**; the aging and failed-cycle counters ride in the status
image (its cycle-end write). The fault memory's bounds are not the generator's guess: they are
`comm/fault` functions and constants, and `persist_test.v` drives the memory with random results,
cycle boundaries, power cycles, clears, 0x85 changes and flushes (displacement included), holds its
writes to them, and shows a cycle reaching them but for the one claim per snapshot DTC, which rides
with its failure in practice and is kept as the margin for a claim that commits a pass later.

**What only the vehicle knows** is declared, per day, and printed beside the result, marked
`(default)` where the configuration did not state it:

```toml
[nvm.assume]
cycles_per_day          = 144  # operation cycles: NM wake -> sleep, or power-ups (one every 10 min)
resets_per_day          = 24   # ECUResets (0x11) — each also ends a cycle
crashes_per_day         = 24   # starts that follow a crash (only with a fault that has on = "crash") — each also ends a cycle
clears_per_day          = 24   # 0x14 (counted only with a persisted fault memory)
setting_changes_per_day = 24   # 0x85 changes (likewise)
codings_per_day         = 24   # accepted 0x2E codings (only with [[param]]s)
unlocks_per_day         = 24   # correct-key unlocks (0x27 keys or 0x29 proofs), all levels (only where the node unlocks a level)
```

The defaults are deliberately pessimistic — an operation cycle every ten minutes and a tester
action every hour, around the clock for `min_years` — so a configuration that does not state its
vehicle is checked against one harder on the flash than any real one. State the real rates when
the defaults refuse a sound configuration; the report says which numbers were assumed.

**Lifetime.** Each compaction erases one sector of the pair and the pair alternates, so each
sector sees half of them. On an NM node the records written between two compactions are at least
the sector less the live set (which every compaction copies) and less the parts a chain that does
not fit at the end leaves unused; a node without NM also compacts at every boot that finds less
than half a sector free (its only erase point), so there it is half the sector less the live set.
`years = endurance / (records/h ÷ that interval × 8760 / 2)`. A failed program (a burned slot) is
outside the model: a fault, not traffic.

system_full at the default assumptions (`tools/loom2v/wear_test.v` prints and pins these):

- **domain** — DriveMode (written on the CM7) and DynKept (written on the CM4) floored at 2 minutes
  on an NM node, one parameter, the fault memory of two DTCs with snapshots (one tested on the CM4,
  and the crash fault) and the 0x27 state: 212 records/h each of puts and choreography flushes (a
  coding, a 0x27 state write or a fault-memory write in bus sleep is one more run) plus 212 clean
  markers, the status image (22 B = 2 records, 110 writes/h) 220, snapshots 22, the 0x27 state 4 and
  the parameter 1 = 883 records/h, 10.5 years. At the 10 s floor DriveMode alone had, the second
  signal took it to 4.2 years; at 30 s the first DTC took the pair to 7.9; at 60 s the crash fault,
  which makes the image two records, took them to 8.8.
- **zone_a** — an NM node, 5 DTCs (two with a snapshot, one of them the crash fault), one parameter,
  the 0x27 state: the status image (52 B = 3 records, 148 writes/h) 444 records/h, 190 clean markers,
  snapshots 22, the 0x27 state 4, the parameter 1 = 661 records/h, 14.1 years.
- **sysnode** — the 0x27 state and the memory of the crash fault alone, on an NM node: 71 clean
  markers (the resets, both sleep edges of every cycle, every write in bus sleep), the status image
  48, snapshots 4 and the 0x27 state 4 (3 + 1 per unlock, one an hour) = 127 records/h, live set 9,
  73.4 years.

## Shutdown choreography (and why GC can't collide with it)

The classic journal deadlock — the flush needing space exactly when there is no
time to make space — is closed structurally, not handled:

- **Reserved headroom, generation-sized.** The worst-case shutdown write-out is a
  KNOWN constant: N_live records + the clean marker (the generator knows N — the
  same fact behind the capacity gate). The journal keeps that reserve untouchable,
  and the compaction WATERMARK sits above it: free space below `reserve + margin`
  makes compaction due during NORMAL runtime, on the comm thread's schedule, long
  before shutdown needs the room. The sleep flush therefore never erases — it is
  N microsecond-scale appends into space guaranteed to exist. GC-at-shutdown is
  not a case to handle; it is a state that cannot be reached. Generation refuses a
  sector that cannot hold the live set twice plus, on a node that performs 0x27 (or 0x29),
  every write a tester without the key can make (`security_attempts` per served
  level), so wrong keys alone never fill a sector.
- **Quiesce ordering, storage holds the door.** Dispatch stops → flush dirty →
  clean marker → (compact now if the watermark says so — on same-bank boards this
  IS the designated erase window; other-bank boards already compacted at runtime)
  → storage-done → only then power down. NM coordinates the BUS sleep on its own
  timeline; the LOCAL power-down waits on storage-done. A power cut anywhere in the
  sequence converges by the format rules above.
- **Writes are never forbidden — including during shutdown.** Appends are legal
  whenever cursor space exists, and headroom guarantees it does. The wake-up race
  (bus activity aborts the sleep after the flush) is benign: new records land
  after the marker and life continues. Which gives crash detection its cleanest
  form: **a session was clean iff the newest record is a marker.** A marker with
  records after it means "slept, then woke" — the next sleep writes a new one.
  No flags, no state machine; the journal's tail IS the shutdown state.

**Writes DURING a compaction** are equally unremarkable, by construction:

- All flash work is ONE thread (FBs stage to RAM; the comm thread appends and
  compacts) — "concurrent" never means racing writers, only interleaved work.
- Compaction is incremental, not a critical section: the copy phase reads **the
  RAM mount table, never old flash** — a write landing mid-GC either updates the
  table before its block is copied (the copy takes the fresh value) or appends
  after it with a newer seq. Both orders are correct; a stale copy can never
  outrank a fresh write, because copies never see stale data.
- From GC start, appends target the NEW sector; the old one is read-only and
  merely awaits erase.
- The erase itself is hardware-autonomous (start it, poll completion each comm
  pass) — the CPU services the bus and new appends throughout; the seconds are
  the flash controller's, not the thread's.
- The new sector cannot overflow mid-GC: it starts empty and absorbs live set +
  margin — the same generation-time arithmetic as the headroom.

One invariant, stated once: the journal accepts appends at ANY moment the ECU is
alive — during compaction, during shutdown, during the wake race — because
ordering is seq, sourcing is the RAM table, and the only slow operation runs in
hardware.

## Flash portability (what the 32-byte record does and does not assume)

The record size is NOT an H7-ism. The engine's real requirements of a flash:

1. **The program unit must DIVIDE 32** (1/2/4/8/16/32) — a record programmed as
   several smaller units is still power-cut safe, because ANY missing unit fails
   the record CRC. That covers AURIX TriCore (PFLASH 32 B pages, DFLASH 8 B —
   and DFLASH, built for EEPROM emulation at ~125k endurance, is the journal's
   natural home there), NXP S32K (8 B phrases), RH850 data flash, classic STM32
   (word program), external NOR (byte program), FRAM (byte, no erase at all —
   the erase hook degenerates to a fill and wear stops being a topic).
2. **Append-only satisfies ECC no-overwrite** (H7/AURIX/S32K3/RH850 forbid
   re-programming inside a word even with identical bits — we never do).
3. **Blankness is the DRIVER's question.** "Erased reads as 0xFF" is ST/NOR
   folklore, not physics — Infineon DFLASH blankness is a hardware blank-check,
   not a readable pattern. FlashOps carries an optional `blank(addr, len)` hook;
   the engine prefers it and falls back to the FF pattern test.
4. **Reads must be fault-tolerant on ECC parts**: a power-cut-torn word can
   raise an ECC double-error ON READ (H7) — the driver absorbs it and returns
   garbage; the CRC layer rejects it. On the H7 bench checklist, explicitly.

A flash whose program unit EXCEEDS 32 bytes would need a larger record — the
size becomes a board profile constant at that point; no such internal flash is
on the roadmap.

## Chained values (v2 — BUILT 2026-07-15, ISO-TP-shaped)

The 20-byte cell is right for signals and wrong as a hard wall. v2 chains
records the way ISO-TP frames a message (no FC — storage has no flow to
control):

- one logical write = ONE seq shared by all its parts (block_id identical);
- part index in len's high 5 bits, part length in the low bits →
  up to 32 parts: 32 × 20 B − 2 (total prefix) − 4 (CRC) = 634 B per value
  (`nvm.chain_data_max`);
- part 0 (the FF) carries total_len in its first payload bytes;
- the LAST part's final 4 bytes = CRC32 over the ASSEMBLED value — written
  last, the valid-mark-last rule one level up. Mount groups by (block, seq)
  and takes the highest seq with ALL parts present and the whole-CRC valid;
  a power cut mid-chain leaves an incomplete group and the previous complete
  chain wins — the v1 fallback rule, unchanged in spirit.

Built with the keyed table in the v2 engine slice (fuzzed: cuts at and inside
every part; corrupt-part fallback; chains through compaction/re-homing;
representation flips plain<->chained). Engine consequences: the RAM table stores
a REFERENCE (sector + offset + len) for chained blocks instead of inlining
(no-alloc; get() assembles from flash — append-only flash is immutable, so
the copy-from-table rule is not violated: it guarded against STALE flash, and
a chain reference is by definition the newest). Compaction/re-homing copy
part-by-part under one new seq; live/free/reserve math counts parts; the
power-cut fuzz gains a dimension (cuts at and inside every part). Lands
together with the keyed table (schema-identity hashes) — same Entry/mount
rework, one review loop.

Consequence for diagnostics: 634 B chains dissolve the second wider-record
journal — freeze frames chain in the same engine (decided in
[diagnostics.md](diagnostics.md) §3.3); a separate SectorCfg region remains
available purely for wear isolation.

## v2 mount: sector epoch headers (designed, not built)

v1's mount FULL-SCANS both sectors — the only evidence a half-finished erase
cannot forge (a partial erase wipes randomly, not front-to-back, so any single
slot can lie). Cost: milliseconds of sequential reads at boot on a memory-mapped
part; but per-slot hardware blank-checks (DFLASH) or external SPI flash would
pay 4096 operations per sector, per boot.

The upgrade (user-proposed, 2026-07-15): a SECTOR HEADER record at slot 0,
written ONLY after its erase completes, carrying an erase EPOCH. Valid header =
everything behind it is post-erase append-only territory = first-blank IS the
frontier. The stale-survivor hole closes by protocol: only the PENDING (older-
epoch) sector is ever erased, so a partial-erase survivor header is always the
older one — classified pending, never appended into, re-erased at the quiet
point. A torn header write = "unformatted" = one redundant erase, nothing lost.
Strays stay consistent: erase runs only after re-homing (v1 rule), so a
headerless sector holds nothing worth recovering. Costs: one slot per sector,
one program per erase cycle, an epoch compare at mount. Motivated when a
blank-check-per-slot or external-flash target lands — v1's full scan stays
until then (it is the fuzz-proven code).

## Where it lives in flash (the honest part)

Erasing a sector STALLS same-bank execution (seconds for 128 KB) — the flash map
must be drawn per board, next to the bootloader's:

- **Single-bank parts (H723, H735)**: one bank of 8 × 128 KB sectors, so the journal is
  sectors 6 + 7 (`bootmap.h` NVM_*) and the application slot sectors 1..5 (640 KB). An erase
  stalls every instruction fetch for the sector's erase time (1–2 s): it runs only at a quiet
  point — boot without NM, the sleep edges with NM, the flush after an ECUReset's answer —
  never at run time for a write (REQ-DIAG-062, REQ-NVM-015).
- **S32K358**: the journal is in data flash, the code in code flash, and the cores keep fetching
  while data flash is programmed or erased (measured, [s32k358.md](s32k358.md)). A half is four
  8 KB sectors, 4.5 ms each to erase. The erase still runs only at the quiet points.
- **Dual-bank parts (H755)**: journal in the OTHER bank — H7 read-while-write
  across banks makes the erase invisible to the CM7.
- **H755 with the M4 image in bank 2**: bank 2's tail sectors collide with a live
  M4 fetching from that bank. Options, decided at the board level: compact only at
  NM sleep-entry, or run the M4 from RAM (its image is ~30 KB — a boot-time copy
  kills the constraint entirely). Today the erase runs at the sleep edges and the
  M4 keeps running from bank 2, so a pending erase stalls its fetches for the
  erase time; nothing quiesces it. Lifecycle step 4 may move the erase after the
  M4's sleep acknowledgement, once it is in low power ([lifecycle.md](lifecycle.md)). Record appends
  (µs-scale) are a non-issue either way; only ERASE needs the quiet point.
- The boards layer owns the sector map (`bootmap.h` precedent); the journal engine
  sees `FlashOps` — the SAME hooks the bootloader defined, and on target the SAME
  `boards/<b>/flash.c` driver. One flash driver, two customers, one bench
  validation.

## Diagnostics / fault memory (freeze frames) — the other customer

A freeze frame is a bundle of values captured at fault time — realistically
30..150 bytes per fault-memory entry (snapshot DIDs + DTC + status + counters),
times tens of faults. It does NOT fit the 20-byte signal cell, and it was never
meant to: fault memory is a PLATFORM module (the `[[nvm.block]]` customer), not
a persistent signal.

Storage shape — SUPERSEDED. This section first proposed a SECOND journal
instance with wider records (`rec_size` per instance) so one freeze frame is one
atomic record, preferring it over chains. Chains have since been built, with the
all-parts-or-previous mount rule that proposal worried about, so the decided shape
is ONE status image for every DTC plus two snapshot blocks (A and B) per DTC with
`freeze`, each one value in this journal (chained where it outgrows a record),
atomic per value; no block the committed image claims is ever written or tombstoned,
so every block it claims is whole — in [diagnostics.md](diagnostics.md) §3.3. The write
pattern fits the engine as-is: event-driven appends at fault occurrence (the
fault CAUSING the power loss is exactly what the append-CRC format survives),
small counter updates, no cyclic traffic.

## Under the hood: blocks, and the signal ↔ journal mechanics

Persistent signals compile down to numbered blocks (generator-assigned ids in a
`nvm_gen.h`-style contract — the xcore/io pattern again). `[[nvm.block]]` stays for
NON-signal platform data (diagnostic records later, bootloader metadata if it ever
wants the journal) — owned by platform modules, still never by FBs.

The full path for one signal:

1. **Identity**: the generator walks persistent signals (`persist = "now"`/`"shutdown"`) in declaration order
   → block_id 1..N + packed size into the contract table (0/0xFFFF reserved;
   all-0xFF can never parse as a record, so erased flash is self-marking).
2. **Packing**: fields little-endian in declaration order — the wire-encode
   convention, deliberately NOT raw struct memory (stable across compilers and
   firmware updates).
3. **Schema identity (2026-07-15 design fix)**: block_id is NOT declaration
   order — inserting a persistent signal would shift every later id and
   cross-restore old values into the wrong signals, and a same-length field
   mutation would silently misinterpret old bytes. Identity = a 16-bit hash of
   the signal's NAME + field names + field types: ANY layout change produces a
   new identity → the old record never matches → the declared default, never a
   lie. Reordering/inserting signals is safe by construction. Hash collisions
   fail generation with an explicit pin (`nvm_id = 7`, the way frames pin CAN
   ids). There is NO migration, ever: a value that must survive a schema change
   is migrated by the APPLICATION (declare old + new signals for one release,
   copy in a handler). Engine consequence (P2): records carry the full 16-bit
   identity, so the RAM table keys by id (a linear scan over N <= 63 entries)
   instead of v1's direct index — a contained journal change that rides the
   persist-codegen slice.
4. **Mount** (boot): scan both sectors; per block keep the highest-seq record with
   a valid CRC into a fixed-size RAM table (generator-dimensioned); the write
   cursor is the first erased word. Mount is strictly READ-ONLY (hardened in the
   P1 review round): it never programs and never erases — strays from an
   interrupted compaction stay where they are, served from the union table, and
   `erase_pending()` re-homes them via a compact at the quiet point. A failed
   program BURNS its slot (the driver may have pulsed the word — re-programming
   a touched ECC word is illegal), and `put()` rolls the table back so a failed
   value is neither served nor re-persisted. Clean is judged honestly: an
   all-torn journal is unclean, and a torn write after the marker (the ECU woke,
   then died mid-put) is unclean — old-sector debris doesn't poison it.
5. **Restore**: generated thread init unpacks the table entry into the signal's
   cell BEFORE the first dispatch — a restored value is indistinguishable from a
   computed one.
6. **Write**: the generated wrapper (which already routes every signal write)
   additionally publishes the new value into the signal's staging IOC cell — wait-free
   (`ioc_pub` over `boards/common/ioc.h`: one word, or the triple buffer for two fields), because it is the
   same problem (single writer thread, single journal reader, never block, latest
   wins). A signal a satellite core's FB writes has no such cell: the comm thread
   reads it from that core's xioc up channel, and only once the satellite's layout
   matches, so until its first value the last journalled one stands (REQ-PLACE-006).
   The COMM THREAD reads a `"now"` signal's cell every pass and appends a
   record when the value differs from the last one journalled, rate-limited (a
   `"shutdown"` one waits for the flush); the FB thread never touches flash.
7. **Flush/compact**: NM prepare-to-sleep journals all dirty blocks and is the
   designated compaction window where erase would otherwise stall a live core.

## Sim story

The journal engine is pure V over `FlashOps` — unit-tested against RAM (mount,
append, compact, torn-record power-cut fuzz: cut the "flash" at every byte offset
and re-mount), and host examples back it with a file (the boot_sim precedent).
The entire layer develops dry.

## Phasing

1. **P1 — the journal engine** (`nvm/` module): BUILT — format, mount, append,
   compact over FlashOps, chained values; power-cut fuzz tests. Pure host work.
2. **P2 — `persist` codegen**: BUILT 2026-07-15 ("the toml part"): [nvm] block +
   `persist = "now"/"shutdown"` on signals; schema-identity hashes (+ `nvm_id`
   pin), the generation-time WEAR CHECK (it fired on its first real config:
   LoadCmd at a 1 s floor = 1.3 years — the error showed the math), capacity/
   headroom gates; emitted wiring = pre-kernel mount+prune+restore (the
   single-threaded window), per-thread cell restore, wrapper staging through
   ioc cells (seeded with restored values — no phantom first put), comm-thread
   change+floor-gated puts, NM prepare-bus-sleep edge flush + mark_clean +
   deferred erase. P2 cut: local signals, 1..2 unsigned fields. Host sim
   example (file-backed) = the next slice.
   **On a satellite core** (REQ-PLACE-006): a persisted signal an FB on a generated satellite
   (`image =`) writes is journalled by the owner's comm thread like any other. The FB's thread
   keeps the cell; each dispatch also publishes it on an up channel, which the comm thread reads
   in place of the staging cell (behind the layout gate, the last journalled value until the
   satellite's first one). The restore goes down an owner → satellite channel in the pre-kernel
   window, before the satellite is released, and the satellite's thread seeds the cell from it
   before the first dispatch. The comm thread must be the up channel's one owner reader: an owner
   FB reading the same signal is refused. system_full's DynKept is one (`test/xcore_domain.lua`).
3. **P3 — target**: IN USE — the ThreadX target generates it, and
   `examples/h755_threadx` and `system_full/nodes/domain` persist signals on the
   H755. NOT yet recorded: the bench loop that pulls power mid-append and counts
   survivors has no entry in `requirements/verifications.toml`.
4. **P4 — DID binding**: writable DIDs backed by blocks (the explicit-write path). BUILT for
   parameters (R7, `comm/param`): a `[[param]]` block per parameter, written by 0x2E through a
   bound DID (`uds.DidWrite`), validated and durable before the answer. Not for persisted signals,
   and no `[nvm]` policy knobs (per-signal write-through for the rare value that earns it).

## Non-goals (v1)

- Large blobs / file semantics (records are signal-sized; chaining exists but is
  not the design center).
- Redundant dual-copy storage per block (the journal's previous-record fallback
  covers the power-cut case; true redundancy arrives with an ASIL owner).

## Sleep writes and the clean claim (REQ-NVM-014)

"Writes accepted at all times" (REQ-NVM-012) used to cost the clean claim: any
put during `bus_sleep` appended after the marker, so a power-off then mounted
unclean and shutdown-gated signals restored defaults even though the shutdown
WAS orderly. Since REQ-NVM-014 the generated service pairs every in-sleep put
with an immediate `mark_clean()` in the same pass — the tail is a marker again
before the loop sleeps, so a power-off at ANY point during bus sleep mounts
clean with the newest values. Costs and edges: an in-sleep write consumes two
records (value + marker); a FAILED in-sleep put leaves the claim broken on
purpose (the value is not durable — conservative wins); the prepare/entry
edges were already covered by the flush choreography. Bench-verified on the
H755: release → silence → puts land for 30 s → reset at an arbitrary moment →
`clean = 1`, newest value restored.

**No erase in bus sleep (REQ-NVM-015).** The choreography an in-sleep write
re-runs is the edges' minus its erases: one pass, no recovery erase, no
trailing `erase_pending()`. Such a write can be a tester's — a DoIP 0x14 in the
default session holds no network, so it lands in `bus_sleep` — and its answer
waits in the DoIP mailbox for the network threads, which run below the comm
thread: `bflash_erase` busy-waits there for the sector's erase time (1–2 s on
the H7, either bank), which would hold the answer past P2. Nothing is lost by
waiting. A sector only needs erasing after a compaction, and the `bus_sleep`
entry edge erases whatever the run left, so in sleep the partner is clean
unless a sleep's writes fill a whole sector. If one does, the next sleep edge
erases it, and until then a put or marker the journal refuses stays refused:
0x22 to a tester, an unclean claim for a value (the 0x27 state is held in RAM and retried, below).

**Why a put was refused.** `put` keeps its bool; beside it `Journal.last_refusal`
(`nvm.PutRefusal`, `.none` after an accepted put) says why: `invalid` (not
mounted, a reserved id or length), `capacity` (the live set after the write would
not fit one sector with rewrite headroom), `full_until_erase` (the active sector
is full and its partner waits for `erase_pending()`), `seq_ceiling` (frozen for
good), `pool` (no RAM-table row), `flash` (a program, or an inline compaction's
copy, that read-back could not confirm — or the active sector full while freeing
its partner has failed: an erase, a compaction's or a re-homing's copy, until an
erase succeeds, `free_failed`, so a failing erase is never read as a journal
that only waits). `for_space()` is true for `capacity` and `full_until_erase`:
nothing failed. Only `full_until_erase` is recovered by an erase point; a
`capacity` refusal is the live set itself, which a compaction keeps. The generated seam hands it to the fault memory and the
parameters (`nvm_store_full`, the stores' `full`), which answer a refused 0x14 or
0x2E by `uds.store_refusal_nrc`: 0x22 for space, 0x72 otherwise
(docs/diagnostics.md, "Stored before the answer"). The 0x27 state answers no NRC
and does not ask.

## The 0x27 failed-key state

The diagnostic server's SecurityAccess state — each level's wrong keys since its last correct key —
is one journal value, so a power cycle between guesses buys nothing (REQ-DIAG-065). On a node that
unlocks by Authentication (0x29) a failed proof is a wrong key of its level: counted, written and
bounded here exactly as below, the wear check's `unlocks_per_day` then counting verified proofs. `comm/uds`
`sa_store.v` owns the record and reaches the journal through an injected seam (`SecurityStore`), as
the fault memory and the parameters do; the comm thread wires it to the journal and restores it
before the loop, so before the first request.

- **Block**: FIXED, `nvm_hash16("uds:security")` = **0x044E** — never a schema hash, because the
  record states its own layout; no firmware update moves it, and it is in the boot's prune keep-set.
  A `[[param]]` on DID 0x044E or a signal pinned to it is refused at generation and needs a pin of
  its own.
- **Record** (10 B, one journal record): `[format 1 | level count 8 | the wrong keys of levels 1..8
  since each one's last correct key]`, each count rising to `security_attempts` and no further. A
  count at the limit IS the lockout: no lockout byte, no clock. Exact header, never a hash
  (`comm/param`'s rule): another length, format or level count — the earlier 11-byte layout with
  its lockout byte included — restores nothing, a clean start, rather than being misread.
- **Writes** (REQ-DIAG-067): only when the record changes, which the record makes one rule — a
  wrong key below the limit raises its level's count, a correct key clears a non-zero count — in
  the pass's persist step, after the pass's requests and before the CAN answer is pumped, so a count
  is in the journal before the 0x35 / 0x36 reporting it leaves; every flush choreography flushes it
  too. Nothing else changes a byte, so nothing else writes: not a correct key with nothing counted
  (a clean unlock writes nothing), a wrong key at the limit, the lockout beyond the key that reached
  the limit (that rise is the lockout), its end, a start-up, the delay a start-up arms or an
  ECUReset — and no special flush is needed before a reset or the programming handoff: the journal
  is current after every accepted write. A refused write changes no answer (the key was judged, the
  count in RAM counts) and is retried after `min_write_ms`, at once by a flush, until the journal
  holds the record.
- **The bound** (REQ-DIAG-068): at most `security_attempts` writes per level between two correct
  keys of that level, plus one by a correct key that follows a wrong one. A
  tester without the key — however many wrong keys, resets and power cycles — writes at most
  `security_attempts` records per level, ever, until an authorised unlock, so it can neither fill
  the journal for the fault memory, 0x14 and the codings nor wear it: no budget is needed. The wear
  check counts `security_attempts` per served level once over `min_years` and `security_attempts` +
  1 per `[nvm.assume] unlocks_per_day`. The bound counts writes the journal ACCEPTED: a put it
  reports unconfirmed is retried like a refusal, and if it had landed it falls outside the bound (a
  flash fault, not a tester's doing).
- **Restore**, per served level with stored count c, by the rule a reset follows: 0 is a clean
  start; 0 < c < `security_attempts` carries over and arms the lockout delay from boot, as after an
  ECU reset; c ≥ `security_attempts` is a lockout: the full delay from boot, after which the level
  has its attempts again — the count kept as stored, never clamped (so a start-up writes nothing) —
  and it stays stored, costing the delay at every start-up, until that level's correct key. The
  delay is the level's own: 0x37 to its seed, never to another level's. So no reset or power cycle
  grants more than `security_attempts` keys per level per lockout delay while the journal takes the
  state (a full one: below). A count of a level the firmware no longer serves is not restored and
  arms nothing (its seed is refused 0x12, and its correct key, so nothing could clear it); the first
  pass writes the record without it (one write per such firmware update). A count above the limit
  (an update that lowered `security_attempts`) reads as saturated.
- **A full journal — never an erase for the write.** The write runs in the pass that served the key,
  before the answer is pumped, so it is one append and never an erase (REQ-DIAG-062): an erase there
  would hold the 0x35 / 0x36 for 1–2 s on a single-bank H723/H735, and on the H755 stall the CM4
  executing from bank 2 mid-run. The 0x27 state cannot fill the journal (`comm/diag`
  `sa_persist_test.v` streams wrong keys for three simulated hours: three writes, and another
  writer's put is still accepted), but another writer can — persisted "now" signals, the fault
  memory's cycles, a coding — on a node with no erase point in reach: no NM, or NM kept awake. From
  then on every write is refused until the next erase point; the server judges keys and answers as
  before, holding the counts in RAM. The flush before an ECUReset erases once, after its answer is
  on the wire, and takes them across the reset (REQ-DIAG-033); with NM so does a sleep edge. A power
  cut, or a reset the server did not perform, before then restores the record last accepted — the
  counts since the journal filled are lost, as the fault memory's and the codings' changes are — and
  writes resume at the next erase point: the boot itself without NM, the next sleep edge with NM
  (an NM node never erases at boot: on a single-bank part that would stall a just-woken node 1–2 s,
  and on the H755 erase bank 2 under a CM4 running its own firmware from it). A correct key's clear
  the journal refuses leaves a higher count stored: a power cut then restores it — a delay at
  start-up, never a key — and the next flush takes the clear (`sa_persist_test.v` holds both on the
  real journal, power cuts inside the ECUReset flush's erase included).
