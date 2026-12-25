# Memory protection design

Memory protection is **accounted for from day one** in the structure, even though
the host/sim build can't enforce it. The goal: when we add the ThreadX + MPU
target backend, turning protection *on* is a mechanical mapping from config, not
a redesign.

## The unit: a partition

A **partition** (≈ AUTOSAR OS-Application) is one MPU protection domain. It owns:
- its private RW data,
- its code/rodata (RX),
- a set of IOC channels it may read and/or write.

Partitions are declared in `ecu.toml` (`[[partition]]`)
and pinned to a core (AMP). A fault in an unprivileged partition stays local —
it cannot corrupt another partition or the kernel.

## Why the current code is already MPU-ready

Two deliberate choices, enforced now on host, make the retrofit trivial:

1. **Partition state has one owner, and only that owner's generated code names it.**
   The generated `Partition_<name>_state` (app partitions) and `Bridge_<bus>_state`
   (the COM bus bridge) are each one global, `g_st_<owner>` or `g_br_<bus>`, in zeroed
   static memory rather than on a thread's stack (no stack depth to budget for, and no
   allocation). An FB is handed its own part and cannot reach another's. For the MPU a
   linker section per partition is still to come: today these globals lie side by side
   in `.bss`.

2. **Cross-partition data flows ONLY through IOC.** The IOC pool
   ([`osal/osal_native.c`](../osal/osal_native.c)) is the single shared region.
   Each channel is directional: the `from` partition gets RW, the `to` partition
   gets RO. Three kinds of channel are written from both ends, each word by one side
   only, and would need RW for both or one region per side: the triple buffer (the
   reader swaps buffers with the writer), an event queue (the reader moves its
   `tail`) and a `[[bulk]]` pool (the consumer moves its cursors and gives buffers back).
   The queues' and pools' storage is part of the IOC pool, `evq` and `bulk` in it on the
   host, and `g_evq` in `comm/evq` and `g_bulk` in `comm/bulk` on a target; a partition's
   generated code holds an offset. A pool between two cores is in the board's shared
   window instead. The Loom-level lint already forbids the App partition from importing a
   driver, mirroring the MPU rule that it has no peripheral access.

## Target MPU region map (per core)

| Region | Perms | Who |
|--------|-------|-----|
| Partition private data | RW (priv or unpriv) | owning partition only |
| Code + rodata | RX | owning partition |
| IOC slot(s) — write side | RW | the `from` partition |
| IOC slot(s) — read side | RO | the `to` partition |
| CAN peripheral / MCAL | RW | **trusted** (IO) partition only |

`trusted = false` partitions (e.g. `app`) run unprivileged with no peripheral
region — application code physically cannot touch the bus.

## Roadmap to enforcement

1. ThreadX OSAL backend: map each partition onto a ThreadX module (MPU-isolated)
   or an MMU/MPU-guarded thread group, pinned to its core.
2. Generate the MPU region table above directly from `[[partition]]` + the cross-partition
   `[[signal]]` entries (each one an IOC channel).
3. IOC becomes a lock-free seqlock in a shared MPU region (the host shim already
   uses that algorithm), so no cross-domain locks are ever needed.
