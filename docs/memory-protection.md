# Memory protection design

Every target image runs with the processor's memory protection unit (MPU) on, under one map
for the whole core ([the map](#the-map)). Partitions are not separated from each other yet; that is
built in steps ([below](#roadmap-to-enforcement)), on a structure that has kept them apart from day
one. An app on the PC runs as an ordinary process, without any of this; the board's image on the PC
([simulated-board.md](simulated-board.md)) runs with it.

## The unit: a partition

A **partition** (≈ AUTOSAR OS-Application) is one MPU protection domain. It owns:
- its private RW data,
- its code/rodata (RX),
- a set of IOC channels it may read and/or write.

Partitions are declared in `ecu.toml` (`[[partition]]`)
and pinned to a core (AMP). An access outside it is stopped before it corrupts another partition or
the kernel; the ECU then records where it was and restarts, as on any crash
([lifecycle.md](lifecycle.md#a-crash)).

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
   ([`osal/osal_cells.c`](../osal/osal_cells.c)) is the single shared region.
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

What the last steps below lead to; [the map](#the-map) is what runs today.

| Region | Perms | Who |
|--------|-------|-----|
| Partition private data | RW (priv or unpriv) | owning partition only |
| Code + rodata | RX | owning partition |
| IOC slot(s) — write side | RW | the `from` partition |
| IOC slot(s) — read side | RO | the `to` partition |
| CAN peripheral / MCAL | RW | **trusted** (IO) partition only |

`trusted = false` partitions (e.g. `app`) run unprivileged with no peripheral
region — application code physically cannot touch the bus.

## The map

`boards/common/mpu.c` programs the MPU from the board's `mpu_map.h` at the start of every image, with
a kernel or without, on both cores of a two-core board. All code is still privileged, so one map holds
for the whole core:

| Memory | Read | Write | Execute |
|---|---|---|---|
| code and constants, in flash | yes | no | yes |
| the first 64 KB, where a pointer never set leads | no | no | no |
| every RAM | yes | yes | no |
| the NvM journal's two flash sectors (STM32H7) | yes | yes | no |
| anything else below 0x20000000: the other flash, the chip's own constants | yes | no | no |
| peripherals | yes | yes | no |
| the lowest 128 bytes of the running thread's stack, and of the main stack | yes | no | no |

An access the map does not allow is a processor fault: it is recorded and the ECU restarts
([lifecycle.md](lifecycle.md#a-crash)). There is no switch to turn the map off.

- **Peripherals have no row in `mpu_map.h`.** What no region covers keeps the processor's own rules,
  and each region keeps the memory type the processor gives that address by itself, so the map
  changes what an access may do and never how it is done.
- **The STM32H7 programs its flash by storing to it**, so the journal's sectors are writable. The
  S32K358 goes through its flash controller, so its data flash is not. Its 256 bytes of code that run
  from RAM while the flash is busy (`.ramfunc`) are the one piece of RAM that is executed and not
  written.
- **The guard under a stack** moves with every thread switch (`boards/common/tx_switch.c`, called by
  the kernel). It lies inside the stack's own memory, so each thread's stack is 256 bytes larger than
  what the thread needs: 128 for the guard and up to 128 to align it. A single function whose frame is
  larger than the guard can still step over it without touching it.
- **Not in a bootloader.** It writes the application's flash, and it starts the application with the
  MPU off, as a reset leaves it.
- **A board states how many regions its cores have** (`MCU_MPU_REGIONS` in `board.mk`: 16 on every
  Cortex-M7 here, 8 on the H755's Cortex-M4). The build stops when the map does not fit, and an image
  on a processor with fewer regions than stated stops at its start.

What it costs: one register write a thread switch, about 500 bytes of flash an image and 256 bytes of
RAM a thread.

## Roadmap to enforcement

One step, one pull request, in this order:

1. **Record and reset** (built, not yet run on a board): every processor fault writes a crash record
   and resets, and the next start reports it ([lifecycle.md](lifecycle.md#a-crash)). No MPU yet.
2. **The MPU on, everything still privileged** (built, not yet run on a board): no write to code or
   constants, no execution from RAM, a guard under each stack, nothing at address 0
   ([the map](#the-map)).
3. **The generator splits application memory from platform memory**, one area per application
   thread, and calls each handler through one gate.
4. **Handlers run unprivileged** behind that gate: a handler reaches its own thread's area and
   constants, and the generated wrapper around it copies the signals in and out. No FB source changes.
5. **Services** (`[[service]]`): unprivileged too, their pool calls through checked system calls.
6. **Pools between cores**: each side checks the positions and lengths it reads from the other.
7. **The H755's Cortex-M4**, with 8 regions where every Cortex-M7 here has 16: one fixed fence
   around the whole core, and a build that refuses it a bus of its own, DMA, flash and clocks. FBs on
   it are not separated from each other.
