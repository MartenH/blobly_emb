# Start, sleep and reset

What an ECU built with blobly_emb does from reset to running, when its network goes to sleep and
wakes, and when it resets or loses power. It covers one core (a ThreadX node such as h735_node on the
H735) and several cores (the H755: the CM7 as owner, the CM4 as satellite).

The *what* is in [`requirements/ecu.toml`](../requirements/ecu.toml) (`REQ-ECU-*`); this page is the
design, and it says for each part whether the code does it today or a later lifecycle step will.
The steps are listed in [ROADMAP.md](../ROADMAP.md) under *Fault handling & shutdown*:

| step | what | state |
|---|---|---|
| 1 | `ecu.Coordinator` and `ecu.Participant`: the ECU manager and each core's part, host-tested | built |
| 2 | the link between cores (SRAM4 cells on the H755) and the generated startup | built, bench-verified on h755_node |
| 3 | prepare-sleep driven by the ECU manager, replacing the flush on NM's sleep edges | in progress (design decided 2026-12-02): the manager runs on every image that can sleep and the write's rules exist; prepare-sleep itself is not built |
| 4 | low power through the board seam: H735/H723 Stop mode with CAN wake, then the H755 | planned |
| 5 | reset and supervision: a crash recorded and answered with a reset ([A crash](#a-crash)); a hang too ([watchdog.md](watchdog.md)); a silent second core resetting the ECU; ECUReset and power-down through the ordered path, a transition that fails | the crash, the hang and the silent core are built, and have run on both cores of the H755 and of the S32K358; the rest is planned |

Today, in short: an ECU starts, runs, and follows its network management (NM) to bus sleep. NM, not
the ECU manager, decides when values are flushed. A processor fault is recorded and resets the ECU, and so
does a thread that hangs, on either core of a node whose watchdog is on. Nothing enters a low-power mode, and the ECU
manager only sequences startup.

## The ECU modes

![The ECU modes and the transitions ecu.decide allows](lifecycle-modes.drawio.svg)

There are five modes: Startup, Run, PrepareSleep, Sleep and Shutdown. One function decides the next
one, `decide(mode, demand)` in [`ecu/lifecycle.v`](../ecu/lifecycle.v). The demand is six flags:
`init_done`, `network_busy`, `diag_active`, `app_busy`, `wakeup` and `shutdown_req`.

- Startup goes to Run once `init_done` is set.
- Run goes to PrepareSleep when nothing asks the ECU to stay awake. "Asks it awake" means
  `network_busy`, `diag_active`, `app_busy` or `wakeup`.
- PrepareSleep goes back to Run if something asks it awake (the abort), and otherwise to Sleep.
- Sleep goes to Run on a wake source or any demand. No mode returns to Startup.
- `shutdown_req` is tested first in every mode and goes to Shutdown. Shutdown never leaves.

### The ECU manager

Across cores, `ecu.Coordinator` ([`ecu/coordinator.v`](../ecu/coordinator.v)) runs on one core, and
every core, its own included, has an `ecu.Participant`. Each transition `decide` allows becomes a
command, and it completes only when every core has acknowledged it:

- **Identity.** A command carries `Ident{boot, wake}` and a sequence number. `boot` is new every
  boot; `wake` goes up each time the ECU leaves a Sleep command. A participant takes each command at
  most once and never one older than the last it took: it refuses another boot's command, an older
  wake's, and within the same wake any sequence number not newer than the last it took. The cell
  holds only the latest command, so a command replaced before a core read it is skipped, not taken
  late. Sequence 0 is a zeroed cell and commands nothing.
- **Timeout.** A command not acknowledged by every core within `[lifecycle] transition_ms` (default
  1000 ms) latches `failed` with the cores that missed it, and nothing more is commanded. The code's
  comments say the caller then resets the ECU; nothing does yet (step 5).
- **Aborts.** While a command is unacknowledged only an abort replaces it: Run replaces
  PrepareSleep, and Shutdown replaces anything but Shutdown.
- **The commit.** Once Sleep is commanded, a wake does not replace it. The manager waits for every
  Sleep acknowledgement, keeping a wake pulse in `woken` meanwhile, and then commands Run.

For prepare-sleep the manager's core holds the journal and writes every core's persistent data,
so it works last: `write_due` is true once it took the prepare-sleep, has not written for it
(`Participant.finish`), and every other core has acknowledged it (`others_acked`) or the
transition failed. `Coordinator.unwritten` names the cores whose data that write could not write;
prepare-sleep clears it. Nothing generated calls these yet (step 3's last parts).

`ecu.Lifecycle.step` is the same rule without commands, where PrepareSleep lasts one call. It
carries the tests of REQ-ECU-001..005 and runs in no image.

**What is wired today.** Every image that can sleep runs the ECU manager: a ThreadX target that owns
a generated satellite (a partition with an `image`) or runs NM (`life_on`,
[`tools/loom2v/gen_life.v`](../tools/loom2v/gen_life.v)). That is the two-core owners, such as
h755_node, with n = 2, and single-core NM nodes, such as h735_node and h723_node, with n = 1: the same
Coordinator and Participant, with no cell. On one core the boot identity is the constant 1, since
nothing crosses a boot in-process. A node with no NM and a bare-metal node run none. The generated demand is the constant
`{init_done: true, app_busy: true}`, so the manager takes the ECU from Startup to Run and then has
nothing to do. Nothing reads `g_life.mode` or `g_life.failed`
except a debugger over SWD, and FB threads dispatch whatever the mode. `ecu.InitSeq` (the
reverse-order stop of REQ-ECU-005) and `ecu.ModeGroup` exist and are tested on the host, but no
image uses them.

## Start on one core

![Start on one core, from reset to the FB threads dispatching](lifecycle-start-single.drawio.svg)

A ThreadX node, such as `examples/system_full` h735_node on the H735:

1. **Boot manager** (a node with `[boot]`; [bootloader.md](bootloader.md)). It takes the boot
   request cell and checks the application image: header, length within the slot, CRC. With no
   request and a valid image it jumps (vector table, stack pointer, reset vector) without touching
   the clocks. Otherwise it stays: it sets the clocks and serves the programming session until a
   tester's 0x11 ECUReset, which it performs once the answer is on the wire. Entered by request over
   a valid image, it also resets back into the application after 10 s of silence in the default
   session.
2. **crt0** turns interrupts off, copies `.data`, zeroes `.bss`, runs the constructors and calls
   `blob_entry`. Interrupts stay off until the ThreadX scheduler starts.
3. **`board_clock_init`**. Every wait in it is bounded; a clock that never comes up hangs in
   `board_clock_fault()`, so a debugger can read why. An ECU on the wrong clock has already broken
   its timing, so it does not run on.
4. **`boot()`**, generated, single-threaded, before the kernel:
   - the NvM journal mounted and its old block ids pruned ([nvm.md](nvm.md));
   - on a node *without* NM only, the pending erase and a compaction to half a sector free. An NM
     node never erases at boot: its sleep edges are its quiet points;
   - persisted signals restored: a `now` value from its newest record, a `shutdown` value only when
     the journal mounted clean (else its default);
   - parameters restored and published;
   - on an NM node, the ECU manager: `new_coordinator(1, transition_ms * 1000, 1, 0)` and the
     core's own participant;
   - last, the watchdog started ([watchdog.md](watchdog.md)): from here every thread has
     `transition_ms` for its first pass, or its own limit where that is longer.
5. **Kernel enter.** ThreadX's low-level init starts the cycle counter `board_now_us()` reads and the
   1 kHz SysTick, creates the threads and starts the scheduler, which turns interrupts on.
6. **The comm thread** runs first, by priority. It opens its bus and arms the receive interrupt; a
   bus that will not open parks the thread, before anything below: it makes no first pass, so the
   watchdog restarts the ECU, and on a node without one it stays parked. Then, where the node
   has them, it restores the diagnostic server's security state (the 0x27 failed-key counts, or the
   0x29 failed-proof counts on an authenticating node, and a running lockout) and the fault memory
   (which ends an operation cycle a reset or power cut left open), and initialises NM and requests
   the network:
   `[nm] request` defaults to true, so the node wakes its bus at boot. On an NM node it then starts
   the startup command's time and steps the ECU manager at once. Then its loop starts: each pass
   waits up to 10 ticks (a received frame wakes it early; every tick while a transition waits) and
   steps the manager.
7. **The FB threads** run once every thread above them has blocked: the comm thread, the eth thread
   (which shares its priority) and, on a node with io points (`[[io.gpio]]`, `[[io.adc]]` or
   `[[io.pwm]]`), the io thread just below it. Each FB thread takes its restored values, initialises
   its fault reporting, registers its handlers, sets its up flag (on an NM node) and dispatches every
   tick. Once every FB thread's flag is set, the manager's core acknowledges startup and the manager
   commands Run.

The eth thread runs once the comm thread blocks, since it has no time slice. An exception
(HardFault, NMI) anywhere in this sequence is a crash: recorded, then a reset
([A crash](#a-crash)). A thread that hangs in it is one too, from `boot()`'s last step on.

**A bare-metal node** (`examples/h735_app`) has no boot manager, no `boot()` and no kernel:
`blob_entry` sets the clocks and the timebase, opens CAN and calls `gen.run()`, a superloop.

## Start on several cores (the H755)

![Start on the H755: the CM7 releases the CM4 and the ECU manager commands Startup and Run](lifecycle-start-multicore.drawio.svg)

Both cores leave reset together; the factory option bytes boot the CM7 from bank 1 and the CM4 from
bank 2. Nothing holds the CM4 in hardware. It holds itself: its generated `boot()` starts with
`xcore_wait_clocks()`, which spins until the CM7 releases it, so its SysTick never runs on the boot
clock. Shared state is in SRAM4, which keeps its contents across a reset ([xcore.md](xcore.md)).

On the CM7:

1. On a `[boot]` node the boot manager first *parks the satellite*: it retracts any release left in
   SRAM4 by an earlier boot. It runs on the CM7 only and checks only bank 1; the CM4 image in bank 2
   is flashed over SWD.
2. `board_clock_init` (400 MHz, HCLK 200 MHz), then `boot()`:
   - `xcore_owner_begin` closes the owner-written window's gate, takes a new odd **owner nonce** from
     the retained one, retracts a release left from an earlier boot and resets the lifecycle command
     channel; once the down channels are initialised, `xcore_owner_commit` opens the gate for this
     boot;
   - the NvM journal and the parameters are restored as on one core; a restored value a CM4 FB
     needs is published down to the CM4 before it runs;
   - the ECU manager is created, `new_coordinator(2, transition_ms * 1000, nonce, 0)` (the limit is
     in µs), holding Startup as sequence 1, and Startup is published into the command cell;
   - `xcore_clocks_ready()` releases the CM4: it writes the nonce as the release's identity, then the
     `CLKR` magic. Where a CM4 FB uses an io point, the watchdog starts and the io points are set up
     and sampled before this ([io.md](io.md), "Startup ordering").
3. The kernel starts without waiting for the CM4. On the comm thread `g_life.start(now)` starts
   timing Startup: kernel entry cleared the cycle counter, so a time read in `boot()` would be on
   another timeline.

On the CM4:

1. It takes the `CLKR` release and notes its identity, so it never takes the same one twice.
2. It binds the boot it takes part in: `xcore_sat_boot()` returns the release's identity only while
   the owner window's gate is open for exactly that boot, else 0. A CM4 built against another
   layout fails the gate (the layout id covers the lifecycle cells too) and binds 0, which no command
   carries.
3. It initialises its acknowledgement cell, continuing the retained sequence, so its first
   acknowledgement after a restart is never numbered like one the CM7 already read. Then its kernel.

Then, on both cores, each FB thread finishes its init and sets its *up* flag. On the CM4 the first
thread's `life_serve()`, once every CM4 thread is up, takes Startup and writes the acknowledgement
`{boot, wake, seq}` into its cell. On the CM7 `life_step()`, every comm pass, acknowledges for core 0
once the CM7's threads are up, reads the CM4's cell and steps the manager. When both have
acknowledged in time, Run is commanded and acknowledged the same way. While a transition is
pending the comm thread waits 1 tick a pass instead of 10.

If a core misses `transition_ms`, `g_life.failed` names it and nothing more is commanded; the ECU
runs on, with no reset (step 5). The CM7 never waits for the CM4 otherwise: the transition time is
the one bound on its start. h755_node's bench test checks the startup on silicon (step 6 of
[`bench_test.sh`](../examples/system_full/nodes/h755_node/bench_test.sh)): Run, acknowledged by both
cores, nothing failed; with `--flash` it also resets the board and checks the same again under a new
nonce.

**A known gap.** A reset that lands between the CM7's release and the CM4's take leaves `CLKR` in
SRAM4. A `[boot]` node's boot manager retracts it as its first act, which leaves only the moments
before that open; on a two-core node without `[boot]` (no example is one today) `xcore_owner_begin`
does, after the clocks are set, so the CM4 can start before they are. A CM4 that takes the leftover release binds the
earlier boot's identity, and Startup fails naming core 1.

## Sleep and wake today

![Sleep and wake today: NM's states, the flushes on its edges, and what stops sending](lifecycle-sleep-today.drawio.svg)

Today NM ([nm.md](nm.md)) drives sleep on its own; the ECU manager stays in Run throughout.

- **Going to sleep.** When nothing on the node wants the bus (`nm rel` from the shell, no
  diagnostic exchange or session open), NM leaves `normal_operation` for `ready_sleep` and stops
  sending NM frames. Peers' frames keep it there. After the NM timeout with no NM traffic it enters
  `prepare_bus_sleep`, and after `wait_sleep` it enters `bus_sleep`. `awake()` stays true until
  `bus_sleep`. A full transmit queue (the node alone on its bus) delays none of this.
- **The flushes.** On entry to `prepare_bus_sleep`, and again on entry to `bus_sleep`, the comm
  thread flushes every persisted value, the fault memory and the 0x27 state, lays the clean marker
  if all of it is durable, and erases a sector a compaction left behind ([nvm.md](nvm.md)). A
  journal write made during `bus_sleep` (a `now` value, a fault-memory write, a coding, the 0x27
  state) re-runs the flush in one pass, without an erase, so a power cut in sleep mounts clean with
  the newest of them. A `shutdown` value an FB changes during `bus_sleep` is written by the next
  flush: a sleep edge, a journal write made in bus sleep, or an ECUReset. Nothing is flushed on a
  wake.
- **The fault operation cycle**, where it follows NM, is asked to end at `bus_sleep` and ends after a
  grace of at least 100 ms, so late reports still count. No clean marker is laid while it waits; the
  cycle end's own write lays it.
- **What stops.** From `bus_sleep` the comm thread sends nothing on its NM bus: COM frames,
  telemetry, diagnostic answers, the trace and shell replies, the CM4's signals. Replies wait and
  go out on the wake. CAN diagnostic requests are dropped in `bus_sleep`, so a CAN tester wakes the
  bus first. Routes to other buses, Ethernet, SOME/IP and DoIP keep going, and a DoIP request that
  opens a session or owes an answer holds the network, which wakes it.
- **What does not stop.** Nothing powers down. FB threads keep dispatching, the comm thread passes at
  least every 10 ticks, no WFI or Stop mode is entered, and the CAN transceiver stays in normal mode.
  On the H755 the CM4 gets no command and runs on.
- **The erase.** An erase at a sleep edge (only when a compaction left a sector) holds the comm
  thread for the sector's erase time, 1–2 s. It busy-waits through it, so no FB, io or eth thread on
  that core runs meanwhile and no DoIP, SOME/IP or route traffic is served. On the single-bank
  H735/H723 it also stalls every instruction fetch; on the H755 it stalls the CM4's fetches from bank
  2, which the journal shares.
- **Waking.** A peer's NM frame, `nm req`, or a diagnostic hold puts NM in `repeat_message`. It sends
  its NM frame at once, every producer resumes with current values, and receive deadlines restart.

## Sleep and wake in step 3 (planned)

![Sleep and wake in step 3, planned: the ECU manager commands prepare-sleep and every core acknowledges](lifecycle-sleep-step3.drawio.svg)

Step 3 hands the decision to the ECU manager. The design was decided on 2026-12-02. The manager
already runs on the images below, and its rules for the write exist (`others_acked`, `write_due`,
`unwritten`, above); the rest is not built yet:

- **The demand.** `network_busy = g_nm.awake()` and `diag_active = g_diag.active()`. NM still counts
  as awake through `prepare_bus_sleep`, so prepare-sleep starts in the pass where NM enters
  `bus_sleep`.
- **Which images** (built). Every ThreadX image with NM enabled, or with a generated satellite, runs
  the manager: the H755 owners with n = 2, and single-core NM nodes such as h735_node and h723_node (a
  member of canfd_net's NM cluster) with n = 1. A node with no NM runs none.
- **Prepare-sleep.** Every other core takes the command and acknowledges. The core holding the
  journal then writes every core's persistent data, as of that core's acknowledgement, and
  acknowledges itself. It lays the clean marker only if every core's data was written.
- **The erase** runs after that acknowledgement and before Sleep is commanded. No command is pending
  there, so nothing is timed, and a wake seen after the erase turns the next command into Run.
- **Failures.** `Coordinator.unwritten` names the cores whose data was not written, readable over
  SWD. If prepare-sleep itself fails (a core misses `transition_ms`), the owner still makes its
  write, and the result word names the missing core. After any failed transition, including a
  startup a mismatched CM4 never acknowledges, today's flush on NM's edges runs as the fallback until
  step 5 replaces it with a reset.
- **What keeps running.** FBs keep dispatching and outputs are left alone in step 3. h735_node's eth
  thread holds its SOME/IP events while its core prepares to sleep or sleeps.

Step 4 then adds low power: the H735/H723 enter Stop mode with a CAN wake, and on the H755 the CM4
enters a mode that keeps its state, the CM7 last. A core other than the manager's uses only such
modes (REQ-ECU-030). What wakes the whole car and when it sleeps is a draft of its own:
[vehicle-power.md](vehicle-power.md).

## Reset and power loss

![ECUReset and the programming handoff, and what survives a power cut](lifecycle-reset.drawio.svg)

**ECUReset** (UDS 0x11 01 or 03) and the **programming handoff** (0x10 02 on a `[boot]` node) take
the same path, on the comm thread:

1. The answer is queued. A reset whose answer could not be queued, or was lost before it left the
   link (a refused frame, a dropped DoIP connection), is cancelled. A request with the
   suppress-positive-response bit (0x11 81 or 83, 0x10 82) resets with no answer. From the moment
   the reset is asked until it is performed, the server takes no new request on either transport.
2. The answer is drained: the CAN controller's transmit FIFO for at most 20 ms, and on a DoIP node
   TCP for at most 500 ms. A drain that runs out resets all the same.
3. With a persisted fault memory, the FBs' reports are consumed and snapshots taken; on an NM node
   an operation cycle still ending is ended.
4. With `[nvm]`, the full flush with erase, as at an NM sleep edge, and the clean marker if
   everything is durable. A failed flush holds the reset for at most 20 passes.
5. For the handoff only, the boot request cell in SRAM4 is written.
6. `diag_sys_reset()`: a system reset through `SYSRESETREQ`. Every thread runs until this instant.
   On the H755 the CM4 is never told; [bootloader.md](bootloader.md) states that a system reset
   restarts both cores.

Both sub-functions do the same on a target. Without `[boot]` the reset restarts the application.
With it, every reset passes through the boot manager: after an ECUReset it finds no request and
jumps to the valid application; after the handoff it takes the request and stays in the programming
session.

**Power loss.** No code runs on a power cut: there is no brown-out handler. The journal is built for
it ([nvm.md](nvm.md)):

- an append cut short leaves a torn record whose CRC fails, so the previous value wins;
- the journal mounts clean only when its newest valid record is the clean marker. That holds after a
  cut in NM bus sleep, once a fault cycle's end is written, and after an answered ECUReset. After a
  cut while running it holds only if nothing was journalled since the last marker: no `now` put, no
  fault-memory write such as a cycle start, no coding, no 0x27 count;
- `now` values come back from their newest record. While the journal accepts the puts, a cut loses
  at most the write floor (`[nvm] min_write_ms`) plus one comm pass; a put the journal refuses (a
  sector waiting for its erase) waits until a sleep edge or an ECUReset makes room. `shutdown`
  values come back only from a clean journal, and take their defaults otherwise;
- the fault memory ends, at restore, an operation cycle its image left open.

**Faults.** The decided fault model is that a fault resets the ECU, except a clock that will not
start: that hangs in `board_clock_fault()` by decision, for SWD, since it comes before any watchdog
runs. A processor fault does that today ([A crash](#a-crash)), and so does a thread that stops making its
passes, and a core that stops altogether, the second one too ([watchdog.md](watchdog.md)). A lifecycle
transition that fails does not yet: it is only latched in `g_life.failed`. The threads are watched through it
all the same.

Step 5 plans the rest: ECUReset and power-down through the ordered path, and a failed transition. A second
core has no reset of its own: whatever ends it resets the chip, both cores.

## A crash

A **crash** is software the processor stopped: a processor fault (HardFault, MemManage, BusFault,
UsageFault, NMI), a V panic, or an interrupt no handler was linked for. On a chip that itself holds its bus
masters to what is theirs, an access it refused is one too, a DMA controller's included
([memory-protection.md](memory-protection.md#a-refused-access)). The core that crashed writes a
record and resets the chip, both cores of it. Nothing else runs on that core in between: no thread, no
interrupt, no flush. The next start reports the record and drops it.

An array index past the end is not a crash by itself. The board images are built with
`-no-bounds-checking`, so it reads or writes whatever lies there, and the processor stops it only
where nothing does, or where the memory map forbids it.

What the processor stops is more than an address with nothing behind it: every image but a bootloader
runs under a memory map ([memory-protection.md](memory-protection.md#the-map)). A write to code or
constants, a jump into data, a pointer nobody set and a stack that runs over are crashes too, and CFSR
says which: `DACCVIOL`, `IACCVIOL`, and `MSTKERR` for the stack.

This holds in every image: the application, a satellite core, the boot manager, and an image without
a kernel, whose record names no thread and no handler.

A thread that hangs is recorded and reset the same way, by the watchdog ([watchdog.md](watchdog.md#the-record)).

**The record** (`boards/common/crash.h`, 16 words a core) says:

- the thread that was running, by its number in `gen/trace-manifest.csv`, and the handler its
  scheduler was in, or the interrupt it happened in;
- the instruction, the return address and the stack pointer; the first two are 0 where the stack had no
  room left for the processor to save them, as after a stack ran over;
- the address the instruction tried to reach, where the processor knows it, and the processor's
  reason (CFSR, HFSR); or, where the chip refused an access, that it did, the address, whose access it was and
  whether it was a write;
- how many crashes came in a row without a start in between that reported one.

It lies at `CRASH_ADDR` (the board's `bootmap.h`), in RAM no reset, boot manager or startup code
writes: SRAM4 on the STM32H7 boards, the top of the standby SRAM on the S32K358. Its magic word is
written last and a check word covers the rest, so a record cut short by a power loss, and whatever
RAM holds after power-up, read as no crash. A power cut loses the record: it has not reached flash.

**How it is written** (`boards/common/crash.c`). The code trusts nothing the crashed software left:
it starts the main stack afresh, and it runs with FAULTMASK set and `CCR.BFHFNMIGN` on, so reading a
stack frame that is not there gives a wrong number and not a second fault, which would lock the core
up. It does not use the FPU, whose lazily saved registers would be written through the broken stack.
On the STM32H7 a write can fault some instructions after the one that did it; CFSR then says
`IMPRECISERR`, and the recorded instruction is near the culprit, not on it.

On the Linux board a fault is a signal, and `boards/linux/crash_signal.c` hands the same code what it
needs, the reason in the bits CFSR and HFSR have for it ([threadx-linux-port.md](threadx-linux-port.md)).

**With a debugger attached** the core stops at a breakpoint in `crash_entry` first, one frame below
the code that crashed; `continue` records and resets. What says so is a bit the debugger sets (DHCSR
`C_DEBUGEN`). It outlives a system reset and the image cannot clear it, so a board whose flashing tool
left it set stops at its next crash and stays there. st-flash (1.8.0) and OpenOCD (0.12) both leave it set on
the core they talked to, a mere read included; J-Link does not (bench, 2026-12-27). `st-flash
--connect-under-reset` leaves the reset vector catch armed too (DEMCR `VC_CORERESET`), and then every reset
by software, an ECUReset included, halts the core at its first instruction. On an STM32H7 board
`scripts/stlink_release.sh <serial>` clears both, as a power cycle does. `make flash` of a system_full node
ends with it; run it by hand after any other use of the probe.

**The reset** is `diag_sys_reset()` (`boards/common/sys_reset.c`, the S32K358's its own): the one
ECUReset uses, without its drain and flush. The S32K358's CM7_2 cannot reset the chip: it writes its record
and asks CM7_0, which does it in the interrupt that raises (`boards/s32k358frdm/xcore_release.c`); a CM7_0 that
takes no interrupts any more leaves CM7_2 waiting. Where the chip refused CM7_2 something, CM7_0 adds that to
the record first: the log of it is closed to CM7_2. What `now` values had not reached the journal is lost, as
on a power cut. On a `[boot]` node the boot manager starts the application again; it leaves the record
alone, and a crash of its own is recorded the same way.

**What the next start reports** (`tools/loom2v/gen_crash.v`, `ecu/crash.v`, `comm/fault/start.v`).
The node's core 0 reads both cores' records at init. A node says in its `ecu.toml` what to do with
them, and either works alone:

```toml
[[fault]]                 # a DTC: failed once at the start after a crash, passed at any other
name     = "Crashed"
dtc      = 0x060600
on       = "crash"
priority = 1
freeze   = [0x0121]       # keep where it was with the DTC, in the snapshot

[[did]]                   # where it was: 28 bytes (ecu/crash.v has the layout)
id    = 0x0121
crash = true
```

- The DTC is an ordinary one ([diagnostics.md](diagnostics.md)): 0x19 reads it, 0x14 clears it, and
  it is stored with the others. It is tested once a start, in the first pass in which the fault memory
  counts a result (an operation cycle open, 0x85 not off); a 0x14 does not test it again.
- The data identifier answers the crash this start followed, or zeros, until the next reset.
- The record is dropped once the fault memory took the result and the journal refused nothing of it,
  so a start that is itself cut short, or meets a full journal, leaves it to the next one. On a node with the data identifier alone it is dropped at init. A node
  with neither leaves it for a debugger, and its count goes on.

`examples/system_full`'s h723_node, h755_node and h735_node have both, `examples/linux_two_core` the data
identifier. On h755_node the CM7 reports a crash
of its CM4 too, as core 1.

**An ECU that crashes at every start**, or hangs, does so three times in a row. Then its boot manager stays, answers a
tester, and tries the application again once a minute
([bootloader.md](bootloader.md#an-application-that-cannot-start-req-boot-021)). A node without one restarts for
ever, about as fast as it boots. The count in the record tells such a loop from one crash, and the first
start that lives long enough reports it. The S32K358's own start-up code would stop at the ninth reset, so the
reset entry tells it not to ([s32k358.md](s32k358.md#booting-the-ivt-and-sbaf-recovery)).

**How it is tested.** `make sim` in h723_node's directory crashes the real image on purpose on the
simulated board, in a handler, in the comm thread, in an interrupt and before the threads run, and
reads each crash back over UDS after the restart ([simulated-board.md](simulated-board.md)). No board
has run it yet.

## Configuration

| key | default | what |
|---|---|---|
| `[[fault]] on = "crash"`, `[[did]] crash = true` | none | what a start reports of a crash before it ([A crash](#a-crash)) |
| `[lifecycle] transition_ms` | 1000 | how long every core has to acknowledge a transition (10..60000), and every watched thread to finish its first pass, unless its own limit is longer |
| `[watchdog]`, `deadline_ms` of a `[[partition.thread]]` or a `[[service]]` | on | how long a thread may be silent before the ECU resets ([watchdog.md](watchdog.md)) |
| `[nm] request` | true | request the network at boot, so the node wakes its bus ([nm.md](nm.md)) |
| `[nvm] min_write_ms` | 1000 | the floor between two puts of one `now` value, and so what a power cut can lose |
| `[fault_memory] cycle` | follows NM (needs `[nm]`) | `"power"` starts one operation cycle per power-up instead; a bool signal (`"Signal.field"`) is accepted on the host bridge only, refused on a target |

## Where it lives

| part | code |
|---|---|
| the mode rule, the ECU manager, a core's part | [`ecu/lifecycle.v`](../ecu/lifecycle.v), [`ecu/coordinator.v`](../ecu/coordinator.v) |
| the command and acknowledgement as lanes; an in-process link | [`ecu/link.v`](../ecu/link.v) |
| the cells (the H755's), release and gates | [`boards/h755zi/xcore.h`](../boards/h755zi/xcore.h), [`boards/common/xcore_owner.c`](../boards/common/xcore_owner.c), [`xcore_sat.c`](../boards/common/xcore_sat.c) |
| what the generated images do with them | [`tools/loom2v/gen_life.v`](../tools/loom2v/gen_life.v) |
| the generated boot and comm pass | [`tools/loom2v/gen.v`](../tools/loom2v/gen.v) |
| the flushes and restores | [`tools/loom2v/gen_nvm.v`](../tools/loom2v/gen_nvm.v), [`nvm/journal.v`](../nvm/journal.v) |
| ECUReset and the handoff | [`tools/loom2v/gen_diag.v`](../tools/loom2v/gen_diag.v), [`comm/diag/diag.v`](../comm/diag/diag.v) |
| the crash record and the reset | [`boards/common/crash.h`](../boards/common/crash.h), [`crash.c`](../boards/common/crash.c), [`sys_reset.c`](../boards/common/sys_reset.c) |
| the watchdog | [watchdog.md](watchdog.md#where-it-lives) |
| what the next start reports of it | [`tools/loom2v/gen_crash.v`](../tools/loom2v/gen_crash.v), [`ecu/crash.v`](../ecu/crash.v), [`comm/fault/start.v`](../comm/fault/start.v) |
| NM | [`comm/nm/nm.v`](../comm/nm/nm.v) |
| the boot manager | [`boot/target/main.v`](../boot/target/main.v), [`boot/boot.v`](../boot/boot.v) |

## Requirements

REQ-ECU-001..005 (the modes, Run after init, the sleep gate, wake to Run, ordered shutdown) are
agreed and tested on the host (`ecu/ecu_test.v`, `ecu/handoff_test.v`). REQ-ECU-006..030, the
lifecycle across cores, are draft and stay draft until each step lands, but for 029, a silent core, which the
[watchdog](watchdog.md) answers and both two-core boards have shown. Of the others, 006, 007, 009-013,
016, 017 and 022 are linked from the coordinator, link and generator tests (`@verifies`); the rest have
no test yet ([traceability.md](traceability.md)). REQ-ECU-031..033 and REQ-DIAG-128 and 129 are the
crash; they are tested on the host and on the simulated board. REQ-ECU-034 is about the resets a chip
counts, which only the S32K358 does; its test reads that board's reset entry, and the chip's own part
has not run. The watchdog's own are REQ-WDG-001..010.
