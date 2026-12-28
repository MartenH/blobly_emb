# Memory protection design

Every target image runs with the processor's memory protection unit (MPU) on, under one map
for the whole core ([the map](#the-map)). Application code can run without privileges, in reach of its own
thread's memory and nothing else ([the call](#the-call)). The rest is built in steps
([below](#roadmap-to-enforcement)), on a structure that has kept partitions apart from day one. An app on
the PC runs as an ordinary process, without any of this; the board's image on the PC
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
   allocation). What the FBs on a thread keep is another, `g_appmem_<owner>`, and lies in an
   area of its own on a board ([application memory](#application-memory)). An FB is handed
   its own part and cannot reach another's.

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

A partition that does not say `trusted = true` (e.g. `app`) runs its handlers unprivileged with no
peripheral region: application code physically cannot touch the bus.

## The map

`boards/common/mpu.c` programs the MPU from the board's `mpu_map.h` at the start of every image, with
a kernel or without, on both cores of a two-core board. One map holds for the whole core. This is what
the platform's code may do; application code gets less ([the call](#the-call)), and so does all code on
a second core: the H755's Cortex-M4 ([the helper core](#the-helper-core)) and the S32K358's CM7_2
([its section](#the-second-core-of-the-s32k358)):

| Memory | Read | Write | Execute |
|---|---|---|---|
| code and constants, in flash | yes | no | yes |
| the first 64 KB, where a pointer never set leads | no | no | no |
| every RAM | yes | yes | no |
| the NvM journal's two flash sectors (STM32H7) | yes | yes | no |
| anything else below 0x20000000: the other flash, the chip's own constants (STM32H7) | yes | no | no |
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
- **The S32K358's CM7_0 has no memory open that no image of it uses**, and reads what CM7_2 writes: its flash,
  its RAM and its half of the shared memory. The chip is to close the rest to it
  ([outside the cores](#outside-the-cores)), and a Cortex-M7 reads ahead from memory its map opens.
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

## Application memory

What application code on one thread may write is one global, `g_appmem_<thread>`
(`tools/loom2v/gen_app.v`). It holds:

- **the state of each FB on that thread**: the fields of its struct;
- **the ports of the handler that is running**: its inputs and its outputs. Handlers of one thread run
  one after another, so they share one place, as large as the largest of them;
- **which ends of buffer pools a service holds**: their numbers ([pools](#a-services-pools)).

Everything the platform keeps for the thread is somewhere else, and no FB is handed it: the scheduler,
the thread's own copies of signals (`g_st_<thread>`), its queues, the debounce of its faults and the
pool ends themselves.

One run of a handler is three steps, in a wrapper the generator writes:

1. The wrapper sets the ports to their declared defaults and copies the signals in.
2. It calls the application through **one gate**, `loom.app_call`. What runs behind it names nothing but
   the thread's application memory.
3. It copies the outputs out: to signals, queues, fault reports and io points.

The PC runs the same lines as the boards. There the gate is a plain function call; on a ThreadX board it is
[the call](#the-call) below.

On a board each of these globals has **an area that one MPU region can cover**. `loom2v` writes
`gen/app_mem.ld`, which every board's linker script includes. An area starts at a multiple of the power
of two that holds it and is padded to an eighth of that, since a region is a power of two of which each
eighth can be left out. No other global lies in what the region would open. The startup zeroes the areas
with the rest of `.bss`.

What the generator cannot see it cannot place, so application code keeps no state of its own outside its
FBs' fields: `make lint` refuses a `__global`, a `static` and a call to C in any `app/` folder. A `const`
is in flash, where every FB may read it, but V keeps a string, an enum's value and anything it computes
at the start in RAM, in the application's module and in any other that it calls. A handler without
privileges that uses one would fault at its first run. So the build follows the calls from every such
handler through the linked image and stops at an address of RAM outside its thread's area
(`scripts/check_app_reach.sh`). It reads calls and addresses from the code; one taken from a table or
worked out at run time is left to the fault.

What it costs, against the same images before it: 32 to 1,200 bytes of flash (the largest is `domain`, with
the most handlers), and in RAM from 168 bytes more to 192 less. The ports are no longer on the thread's
stack, so a stack that was sized to large ones shrinks
([multicore-perf.md](multicore-perf.md#what-a-signal-costs-in-ram-target)).

## The call

On a ThreadX board a handler, and a service's `on_wake`, runs **without privileges**, unless its partition
says `trusted = true` (`boards/common/app_call.c`). While it runs, the processor allows it this and stops everything else:

| Memory | Read | Write | Execute |
|---|---|---|---|
| its thread's application memory | yes | yes | no |
| code and constants, in flash | yes | no | yes |
| everything else: other threads' memory, the platform's, the journal, peripherals, the MPU itself | no | no | no |

`loom.app_call` changes to a stack of the application's own, gives up the privileges and calls the
handler. The way back is a system call, which counts only from the two instructions in `app_call.c` that
make it: this one, and the one of a service's [pool call](#a-services-pools). A system call from anywhere else, like any access outside the table, is recorded as a crash and
the ECU restarts ([lifecycle.md](lifecycle.md#a-crash)). The crash record names the thread and holds the
address of the instruction, so it leads to the FB.

- **The application's stack** is at the low end of the thread's application memory, so one region covers
  both and a stack that runs over leaves the area instead of overwriting something. It is 1024 bytes and
  room for the largest inputs a handler takes; a `[[partition.thread]]` states another with `stack`, and a
  `[[service]]` has its own, 4096 bytes unless it states less or more. The
  shell's `ps` shows how much of it was ever used. The thread's own stack is the platform's.
- **A thread switch in the middle of a handler** is an ordinary one. `boards/common/tx_switch.c` gives the
  next thread its own application memory, and its privileges back unless it was in a handler too.
- **The FBs on one thread are not separated from each other.** They run one after another and share that
  thread's application memory. FBs that must not reach each other go on different threads.
- **`trusted = true` is needed** without a kernel (`kind = "baremetal"`), where there is no thread to give a
  stack of its own, and on [the helper core](#the-helper-core), which has no region to spare,
  and on a node of the Linux board, whose processor this is not written for. The
  build refuses the rest. (A board's node built for the PC, `make linux`, runs its handlers with the
  platform's rights there: [threadx-linux-port.md](threadx-linux-port.md#a-boards-node-and-its-bench-tests).) No other node says it: they have all run on the bench without
  (2026-12-27), and zone_a in CI on the simulated board too.

An image is proven on the simulated board ([simulated-board.md](simulated-board.md#application-code-that-misbehaves)):
application code that writes, reads and calls where it may not is stopped before it changes anything.

What it costs: about 45 instructions and one exception each time a handler runs: 64 cycles in and 130 out,
half a microsecond at 400 MHz (zone_a, between debugger stops, 2026-12-27); on zone_a, with one thread of handlers, 352 bytes of flash and 1,200 of RAM, most of it the
application's stack.

### A service's pools

A service passes blocks through buffer pools ([service-threads.md](service-threads.md#the-buffer-interface)),
whose memory it may not touch. It holds the number of its end, and each of its calls is the one thing
application code can ask of the platform: `app_sys` in `app_call.c`, a system call that goes on with the
platform's privileges on the platform's stack and comes back as the handler was. The platform gives an
answer only to the thread the end belongs to, and copies to and from the service's memory with the
service's rights, by the processor's own instructions for that (`LDRT`, `STRT`). An address the service may
not use is refused by the same map as if the service had used it itself.

What it costs: about 100 instructions and one exception a call, beside what the call does, not timed on a
board yet.

### Between two cores

An MPU belongs to one core. On a board with two, each has its own, and neither stops the other core from
writing the memory they share. That memory is in two halves, one for each core to write
([xcore.md](xcore.md#the-shared-window)), and the second core's map holds it to its own half; the main
core's map does not hold the main core to the other. Two more things stand there: application code on either core has no way
to that memory, since signals, events and pool calls all go through the platform, and the platform on each
side checks every position, width and length it reads from it before using it
([xcore.md](xcore.md#three-handshakes) has the list). A core that has gone wrong can then give the
other wrong values, but cannot make it read or write outside the queue, channel or pool the values are in.

## The helper core

The H755's Cortex-M4 has 8 MPU regions where every Cortex-M7 here has 16: too few to give each of its
threads a map of its own. So it is a helper, with **one fixed fence around the whole core**
(`boards/h755zi/mpu_map.h`). Its code runs with privileges, and may still reach only this:

| Memory | Read | Write | Execute |
|---|---|---|---|
| its own program, without the journal's two sectors at the end of that flash bank | yes | no | yes |
| its own RAM, 256 KB | yes | yes | no |
| the shared memory, the half this core writes | yes | yes | no |
| the shared memory, the main core's half | yes | no | no |
| the block with the hardware semaphores, which interrupt the main core | yes | yes | no |
| everything else: the main core's program and RAM, the journal, every other peripheral | no | no | no |

The guard under each stack is there as on any core. The processor's own registers (its timer, its interrupt
controller, the MPU) are not subject to an MPU and stay open. One region is left, for one block of registers
of a peripheral a board may want to give this core.

The FBs on this core are **not separated from each other**: what must be kept apart from other application code
belongs on the main core. A fault here is recorded in the main core's half of the shared memory with the map
off, as every crash is, and resets the whole ECU.

What the fence closes is refused when it is built, not found when it runs:

- **In the configuration**, by `loom2v` and the board's build files, each by name: a CAN bus or the Ethernet
  bus on this core, an end of a SOME/IP event, the io points' pins (`[io] core`), a `[[service]]`, an FB that runs a
  diagnostic routine, a signal of its own in the journal, a second partition, and a partition that does not say
  `trusted = true`. Diagnostics, fault memory, keys and the parameters are the main core's by
  construction, and so are clocks, power, reset and the start of this core.
- **In C written by hand** for the image, by `scripts/check_fence.sh`, which every link of an image of this
  core ends in. It reads the fence out of the image and refuses code that uses an address outside it, naming the
  function and what lies there (`boards/h755zi/closed.txt`): a DMA controller, the flash controller,
  clocks, a CAN controller. An address taken from a table or worked out at run time is left to the fault.

The fence closes the one register block this core needs before it is on, too: its flash cache is switched on
first (`xcore_sat_art_on`).

`scripts/fence_check.sh` runs the image of system_full's `domain_m4` inside this fence on an emulated
Cortex-M4, sees it work, then makes it reach outside eight times
([simulated-board.md](simulated-board.md#the-helper-cores-fence)).

## The second core of the S32K358

The S32K358 has two full Cortex-M7s, and an image on each. CM7_0, which a third core checks in lockstep, is
the main core. CM7_2 is the second, and it is **not a helper**: it has 16 regions, it may drive CAN controllers
of its own ([multi-image.md](multi-image.md#a-bus-on-the-second-core)), and its FBs are separated from each
other as on any core, with handlers that can run without privileges ([the call](#the-call)). But the chip
around it is CM7_0's, so its whole image, the platform's code too, runs inside a fence
(`boards/s32k358frdm/mpu_map.h`):

| Memory | Read | Write | Execute |
|---|---|---|---|
| its own program, 512 KB of flash | yes | no | yes |
| its own RAM, 256 KB (SRAM_1) | yes | yes | no |
| the shared memory, the half this core writes | yes | yes | no |
| the shared memory, CM7_0's half | yes | no | no |
| its CAN controllers, those of `[bus.canN] core = 1` | yes | yes | no |
| message unit 2, the side it interrupts CM7_0 with | yes | yes | no |
| the time base (STM_0) and which clocks run (MC_CGM, MC_ME, CONFIGURATION_GPR) | yes | no | no |
| everything else: CM7_0's program and RAM, the journal, the other CAN controllers, every other peripheral | no | no | no |

Each image is compiled for the controllers it drives (`BOARD_SAT_CANS`, which `loom2v` writes for both images
from the node's buses), so CM7_0's has no code for one of CM7_2's either.

What CM7_2 needs of the rest of the chip, CM7_0 does for it before it starts it: the clocks and pins of its CAN
controllers, their interrupts, which one block routes for all cores (MSCM), and the clock of the message unit.
Two things CM7_2 asks for while it runs, both over that unit (`boards/s32k358frdm/mu2.h`): a look at a
pool they share ([xcore.md](xcore.md#the-doorbell)) and the restart of the chip, since the registers that
restart it also start and stop cores. CM7_2 writes its crash record, asks, and waits
([lifecycle.md](lifecycle.md#a-crash)).

What is closed is refused at the link where C names it, as on the helper core: `scripts/check_fence.sh` reads the
fence out of the image and names what lies there from `boards/s32k358frdm/closed.txt`.

**This is CM7_2's own MPU**, which CM7_2's code could switch off, and no MPU stops a DMA controller. A
controller [outside the cores](#outside-the-cores) (XRDC) holds each of them, and DMA, to a table. The fence is
needed beside it: a Cortex-M7 reads ahead from memory its map allows, which XRDC would report as an attempt.

Run on the PC by the map's tests only (`tools/mpumap`) and by the links; nothing emulates this chip. What
the bench has to show is in [s32k358.md](s32k358.md#cm7_2-inside-its-fence).

## Outside the cores

The S32K358 has a controller, XRDC, between every bus master and what it reaches: with it on, what a core may do
no longer rests on that core's own MPU, and DMA is held too (`boards/s32k358frdm/xrdc_map.h`, the table, and
`xrdc.c`). **It does not hold CM7_2 yet**: on the board that core's accesses turn out to be secure ones, which the
table's codes let through ([s32k358.md](s32k358.md#the-protection-between-the-cores)). The start finds that out and
leaves CM7_2 standing, so the one node here with both cores leaves the protection off:

```toml
[target]
core_protection = false   # absent = on, where the board has such a controller
```

A CAN bus on CM7_2 is refused with it off: that core's platform code would then reach the first core's memory
and controllers.

A master belongs to a domain: CM7_0, with the core that checks it in lockstep; CM7_2; the security core, which the
chip itself puts in a domain of its own; and everything else, DMA first, in the fourth. The chip also marks each
access as secure or not, CM7_0's always and CM7_2's never, and the controller's own registers take secure ones
alone: CM7_2 cannot change the table, whatever it says.

| | CM7_0 | CM7_2 | DMA and the rest | security core |
|---|---|---|---|---|
| CM7_0's program and RAM, the journal, the boot cells | all | no | no | all |
| CM7_2's program and RAM | read | all | no | all |
| the shared memory, CM7_0's half | all | read | no | all |
| the shared memory, CM7_2's half | read | all | no | all |
| CM7_2's crash record | all | all | no | all |
| CM7_2's CAN controllers (`[bus.canN] core = 1`), its side of message unit 2 | no | all | no | all |
| the time base, which clocks run | all | read | no | all |
| every other register | all | no | no | all |
| the way into a core's fast RAM from outside, an external flash | no | no | no | all |

- **No core's MPU opens what the chip closes**, and a test holds the maps together: such a stretch would fault an
  image that did nothing wrong, or be logged when the core reads ahead by itself. CM7_2 has the same in both, but
  for two things the chip leaves it: its own program for writing, because the chip has no right that is "read, for
  everybody", which the handlers without privileges need; and its crash record, which it writes with its MPU off.
- **DMA reaches nothing** until a driver needs it. The chip could give each channel the rights of the core that set
  it up; here every channel has the fourth domain's, so that a channel set up wrongly reaches less than its core
  does. A driver that comes to use DMA opens the buffers it names, for that domain, and only CM7_0 sets a channel
  up.
- **Nothing is left out unseen**: `tools/mpumap` holds the table against the linker scripts and against every block
  of registers in the NXP headers, and every other slot of registers is CM7_0's and the security core's too. The
  chip's own start-up code has locked some slots before any image runs, of the flash, its controller and the
  chip's configuration, and may have left them open to everybody. That stays, so there only its own MPU stops
  CM7_2 ([s32k358.md](s32k358.md#the-protection-between-the-cores) names them).

### How it comes on

1. CM7_0 opens the clocks CM7_2 needs, routes each interrupt to the core that takes it, and locks those routes.
2. It writes the table, each row locked until the next reset, and reads all of it back. It switches the controller
   on, locks that too, and reads everything back once more. One word stays unlocked, its own domain: the log of
   refused accesses is read from inside the domain it is about, so CM7_0 goes there for a moment and back.
3. Only then does it start CM7_2. If anything differs, CM7_2 does not run, and `g_core2_fault` says why
   ([the codes](s32k358.md#the-protection-between-the-cores)).
4. CM7_2, before its image runs, tries one read of CM7_0's RAM. If the chip lets it through, CM7_2 stops there
   for good. If the chip refuses it, CM7_2 tells CM7_0.
5. CM7_0 finds that read in the controller's log, clears what the log has of CM7_2, and turns the controller's
   interrupt on. What was refused to anybody else until then is recorded now.

Whether a restart after a crash switches the controller off is not known, nor whether it opens the locks, so
each is handled: what is locked is compared, not written, and what is not is written again, with the controller
off. A lock on something else than the table says is another image's, and the chip is restarted in full, once,
which leaves nothing of it. A node that says `core_protection = false` does that too where it finds the
controller on. The boot manager leaves the controller alone, and a node with one core has no use for it.

### A refused access

It ends as a crash does: a record and a restart ([lifecycle.md](lifecycle.md#a-crash)). The record says that the
chip refused it, whose access it was, where to, and whether it was a write. A core that is refused takes a bus
fault, so its record names the thread, the handler and the instruction too. DMA takes none: the controller's
interrupt tells CM7_0, which writes a record that names no program. CM7_2 cannot read the log, so CM7_0 puts the
refusal into its record, when CM7_2 asks for the restart.

A core with its MPU off reads ahead from wherever it likes, which the chip then refuses. So CM7_0's MPU stays on
under FAULTMASK where the flash driver reads a segment that may be damaged (`c40_rd64`), and a bus fault whose
address the core knows is put down to a refusal in that cache line or to none.

`tools/xrdc` runs CM7_0's part, crash record included, against a model of the controller on the PC.

## Roadmap to enforcement

One step, one pull request, in this order:

Steps 1 to 5, 7 and 8 have run on the boards (2026-12-27: `requirements/verifications.toml`, `h755-crash` and
`s32k358-crash`).

1. **Record and reset** (built): every processor fault writes a crash record
   and resets, and the next start reports it ([lifecycle.md](lifecycle.md#a-crash)). No MPU yet.
2. **The MPU on, everything still privileged** (built): no write to code or
   constants, no execution from RAM, a guard under each stack, nothing at address 0
   ([the map](#the-map)).
3. **The generator splits application memory from platform memory** (built), one area per application thread, and calls each handler through one gate
   ([application memory](#application-memory)).
4. **Handlers run unprivileged** (built) behind that gate: a handler reaches its own thread's area and constants, and the
   generated wrapper around it copies the signals in and out. No FB source changes
   ([the call](#the-call)).
5. **Services** (`[[service]]`) run unprivileged too (built), their pool calls through a checked system call
   ([a service's pools](#a-services-pools)).
6. **Memory two cores share** (built, and run on the H755 with both cores healthy; a core that has gone wrong
   was tried on the PC alone): each side checks the positions and
   lengths it reads from the other, in queues, channels and buffer pools
   ([between two cores](#between-two-cores)).
7. **The H755's Cortex-M4** (built), with 8 regions where every Cortex-M7 here
   has 16: one fixed fence around the whole core, and a build that refuses it a bus of its own, DMA, flash and
   clocks. FBs on it are not separated from each other ([the helper core](#the-helper-core)).
8. **The S32K358's CM7_2** (built): a fence around its whole image, inside which its
   handlers are separated as on any core ([its section](#the-second-core-of-the-s32k358)).
9. **The S32K358's XRDC** (built; on the board it does not hold CM7_2 yet, so the one node with both cores says
   `core_protection = false`): what each core and DMA may reach, held by the chip
   ([outside the cores](#outside-the-cores)). The first board example with a bus on CM7_2 comes once it does.
