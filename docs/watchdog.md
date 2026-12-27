# The watchdog

A thread that stops making its passes resets the ECU, whichever core it is on. So does a core that stops altogether. The next start
says which thread it was and where it stood, as it does after a crash
([lifecycle.md](lifecycle.md#a-crash)).

It covers what a crash does not. A processor fault stops itself; a loop that never ends, a wait for
something that never comes and interrupts left turned off do not. Until such a thread is stopped its signals
keep their last values, and the communication thread goes on sending them with a good counter and checksum.

| part | state |
|---|---|
| one core: its threads judged in the kernel tick, the record, the hardware watchdog | built; run on zone_a's board (["On the board"](#on-the-board)), on the simulated one and on the PC |
| the second core (the H755's CM4, the S32K358's CM7_2): its own judge, and the main core's watch over it | built; run on the PC with a process for each core, on no real board yet |
| an ECU that cannot start: the boot manager stays after three failed starts ([bootloader.md](bootloader.md#an-application-that-cannot-start-req-boot-021)) | built; run on the simulated board, on no real board yet |

## How it works

**Each thread counts its own passes**, in a word nobody else writes: one more at the end of every turn of its
loop. The generator puts the line there (`C.watch_pass`), in platform code: a handler runs without privileges
and reaches neither the word nor the watchdog.

**The kernel tick judges them all.** Every millisecond it looks at each word. One that moved sets that
thread's silent time to 0, one that did not adds 1. A thread silent for longer than its limit is late. The
tick is an interrupt above every thread, so it does not matter what the thread is doing, or whether it is the
one at fault: a thread kept from the processor by another makes no pass either.

**The hardware watchdog judges the tick.** The tick feeds it, and only while no thread is late. A core with its
interrupts off, an interrupt that never ends and a stopped clock tick all end there, after `timeout_ms`.

**A late thread resets the ECU at once.** The tick writes the record and resets the chip
(`diag_sys_reset()`), as a crash does. Nothing is saved first: what was not in the journal yet is lost, as on
a power cut. A pass that comes after the verdict does not take it back.

The words are 16 bytes a thread, in the generated module (`g_watch`), and the judge's own state is 44 bytes. The
tick does a few instructions a thread, a thousand times a second.

### Two cores

Each core judges its own threads, in the tick of its own kernel. A late one on the second core is recorded by that
core and resets the chip, as on the main core.

The second core has no hardware watchdog. In its place its tick moves a word in that core's half of the
[shared memory](xcore.md#the-shared-window), one more every millisecond while none of its threads is late. The main
core's tick watches the word. When it stands still for 100 ms the whole core has stopped: its interrupts are off, or
an interrupt never ends. The main core then writes the record in the other one's name and resets the chip.
Nothing else is taken from the word: whatever a broken core writes there, it can only show that it is alive.

| what stops | who finds it | after |
|---|---|---|
| a thread, on either core | the tick of its own core | that thread's limit |
| the second core | the main core's tick | 100 ms |
| the main core | the hardware watchdog, which resets both | `timeout_ms` |

An image written by hand for the second core (`external = true`) says in the configuration whether it moves the word
(`watched`): it calls `xcore_alive()` ([`xcore_map.h`](../boards/common/xcore_map.h)) at every tick, or nobody notices
when it hangs.

## How long a thread may be silent

| thread | limit |
|---|---|
| an application thread | two periods of its fastest handler, or two of the scheduler's ticks (`[target] tick_ms`) where that is longer, and at least 100 ms; or the `deadline_ms` it states |
| the I/O thread | the same rule, over its points' `period_ms` |
| the comm thread and the SOME/IP thread | `[watchdog] comm_ms`, 1 s |
| a [service](service-threads.md) | the `deadline_ms` it must state: how long one piece of its work may take |
| any of them, for its first pass | `[lifecycle] transition_ms`, 1 s, or its own limit where that is longer: later than that, the start has failed |
| DoIP, the network stack, the display | none: counted and shown, never judged |
| the second core as a whole | 100 ms, on the [Linux board](threadx-linux-port.md) 1 s, since Linux may keep that core's process waiting; `[lifecycle] transition_ms` for its first sign of life |

A thread whose handlers run on events only still turns its loop every tick, so it has the 100 ms.

A service shows it is alive at every look at its queues, at most 100 ms apart while it waits: waiting for data is
no work and no silence. `deadline_ms = 0` says it is not judged.

A limit is not a schedule. A handler that takes longer than its period is an overrun, which the thread's
load figures count ([telemetry.md](telemetry.md)); the watchdog is for a thread that does not come back.

**How close a thread has come** is the longest it was silent since its first pass:

- `watch` in the shell prints it for every thread of the main core, with the limit, and in a last line for the
  second core as a whole;
- `g_watch` holds it over SWD, in each core's own image: four words a thread in the order of `gen/trace-manifest.csv`, the longest
  silence in the low half of the last word and the limit in the high half (`struct watch_thread` in
  [`boards/common/watch.h`](../boards/common/watch.h)).

Read it on a running node before setting a shorter limit.

## What is not counted

- **A flash erase.** The driver tells the tick before it starts one, and the tick then counts nobody until it is
  done, for at most 3 s, while it goes on feeding the hardware watchdog. On the H723 and the H735, whose flash
  is one bank, the core itself stands still for the erase, a second or two, and takes no tick. That is what
  the hardware watchdog's 5 s are for, and why `timeout_ms` cannot be below 4 s. The H755's journal is in the
  bank its CM4 runs from, so there the erase stops the CM4, and the main core does not count that either.
- **An Ethernet thread waiting for its endpoint.** It says so, and is counted from its first pass on. A CAN bus
  that does not open is another matter: the comm thread makes no first pass, so the start has failed and
  the ECU restarts.
- **A core stopped by a debugger.** The hardware watchdog stands still while the core is halted, and the
  tick takes no time it did not see. A thread that is late with a debugger attached stops at a breakpoint in
  `crash_entry` before the reset, as a crash does. A debugger that halts **only the second core** is not seen: the
  main core finds it silent and resets the chip, or stops at that breakpoint if a debugger is on it too. To
  debug the second core, halt both, or build the node with `[watchdog] enabled = false`.
- **The boot manager.** It runs without a watchdog: a reset stops the application's.

An ECUReset is not a hang either: the comm thread waits at most 0.52 s for its answer to leave, and tries a
journal that refuses a write again, before it resets the chip. The tick is told to hold for a second at each try,
of which there are 20 at the most.

## The record

It is the crash record ([lifecycle.md](lifecycle.md#a-crash)), reported by the same `[[fault]] on = "crash"` and
`[[did]] crash = true`, with a reason of its own in the place of the exception number:

| reason | what it says |
|---|---|
| 8, a hang | the threads that were late, a bit each in the word that holds HFSR in other records: bit 0 is thread 1. The thread, handler and instruction are what ran when the tick found it |
| 9, the hardware watchdog | on the S32K358 and the simulated board, what ran when it warned; on an STM32H7, and where the warning was not taken, no more than that it was the watchdog |
| 10, the second core silent | that core stopped altogether. The main core writes it, as the other core's record, and knows no more. A record that core wrote of its own end in the same run, whose reset never came, stays instead |

What ran is the culprit where a thread loops, also when the threads that were late are the ones it kept from
running. Where a thread waits for something that never comes, nothing ran: the record names it among the late
ones, with thread 0 and instruction 0.

An STM32H7's hardware watchdog gives no warning, so the next start finds its mark among the reset causes and
writes the record itself. The S32K358's raises an interrupt first, half-way through `timeout_ms`, which nobody
handles and `crash.c` therefore records; it resets the chip at the end if that interrupt was not taken.

## Configuration

A ThreadX node has it without a word in its `ecu.toml`. A bare-metal one has no kernel tick to judge by, and no
watchdog.

```toml
[watchdog]
enabled    = true     # the default
timeout_ms = 5000     # the hardware watchdog, 4000 to 30000
comm_ms    = 1000     # the comm thread and the SOME/IP thread

[[partition.thread]]
name        = "front_thread"
deadline_ms = 200     # for a thread whose limit is not to be two periods

[[service]]
name        = "ModelDetail"
thread      = "detail"
deadline_ms = 3000    # one round of its work

[[partition]]
name     = "helper"
core     = 1
external = true       # its image is written by hand
watched  = true       # it calls xcore_alive() at every tick
```

The build refuses a thread's `deadline_ms` below two periods of its fastest handler or two ticks, a service's below 200 (its
wait alone may take 100), and a service with none. It refuses an image written by hand that does not say whether
it is watched.

A node's image on the second core has it where the node has it: there is one switch for both, and both images are
flashed together when it changes.

`enabled = false` builds the node without any of it. The board nodes here say so until the bench has run them
(telem, sysnode, domain, h755_io_analog, s32k358_threadx); zone_a does not, since its image has hung on the
simulated board.

## How it is tested

- [`tools/watch`](../tools/watch) runs the judge on the PC, a tick at a time: limits, first passes, the hold,
  parked threads, wrapped counters, a verdict that stays, and the second core's word.
- `make sim` in zone_a's directory hangs the real image in seven ways and reads each back over UDS after the
  restart: a handler that never ends, a thread and the comm thread that wait for ever, a comm thread that
  loops above every other, a first call that never ends, a thread with the interrupts off, and an interrupt
  that never ends ([simulated-board.md](simulated-board.md#hanging-it-on-purpose)).
- `make test` in `examples/linux_two_core` hangs its comm thread from the shell, once with the tick stopped too;
  there the parent process that started the cores plays the hardware watchdog
  ([threadx-linux-port.md](threadx-linux-port.md)). Then a handler of the second core never ends, and that core's
  process is stopped from outside; the test reads both records back over UDS.
- `scripts/glue_link_check.sh` links it into the H735's, the H755's and the S32K358's images, both cores' of the
  last two.

Only a board can show the hardware watchdogs themselves, their clocks, the time an erase takes a core, and a second
core of a real chip that stops. The STM32H7's watchdog and its erase have been seen, below; the S32K358's and a
second core have not.

### On the board

zone_a's own (NUCLEO-H723ZG, an STM32H723), 2026-12-27, with the image as it is flashed for use, read over SWD and by a
tester on the bus:

| what was done | what came of it |
|---|---|
| left alone for ten minutes, then the bench suites through the gateway, 4,700 parameter writes, sleep and wake | no restart, no record |
| each thread's longest silence in all of that | comm 10 ms of its 1000, `front_thread` 1 ms of 100, `io` 10 ms of 100 |
| two sector erases, in the sleep of a node whose journal's sector was full | the core stood still for 0.9 s each, 4 of the kernel's ticks: no thread late, no restart |
| the debugger held it for 20 s and let go | no restart |
| a handler that never ends, twice | reset 103 and 106 ms after it began, up again 115 ms later; record, DID and DTC name the thread, the handler and the loop |
| the same with the interrupts off, twice | reset by the hardware watchdog after 5.09 s, of the 5 s it is set to; the next start says so |

`watch` itself, the shell's command, was not run there, since the shell's bus is not wired on that bench: the silences
were read from `g_watch`.

## Where it lives

| part | code |
|---|---|
| the judge | [`boards/common/watch.c`](../boards/common/watch.c), called from the tick in `tx_initialize_low_level.S` |
| the hardware watchdog, one file per kind (`BOARD_WATCHDOG` in board.mk) | [`boards/common/watchdog_iwdg.c`](../boards/common/watchdog_iwdg.c), `boards/{s32k358frdm,sim_m7,linux}/watchdog.c` |
| the second core's sign of life | [`boards/common/watchdog_sat.c`](../boards/common/watchdog_sat.c), [`xcore_map.h`](../boards/common/xcore_map.h) |
| the rules for the limits | [`tools/ecumodel/watch.v`](../tools/ecumodel/watch.v) |
| the generated lines | [`tools/loom2v/gen_watch.v`](../tools/loom2v/gen_watch.v) |
| the record | [`boards/common/crash.c`](../boards/common/crash.c), [`ecu/crash.v`](../ecu/crash.v) |

The requirements are REQ-WDG-001 to 010 ([`requirements/wdg.toml`](../requirements/wdg.toml)).
