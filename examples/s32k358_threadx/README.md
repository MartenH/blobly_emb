# s32k358_threadx — a generated ThreadX node on the FRDM-A-S32K358's two cores

`loom2v`'s ThreadX target on the S32K358, both software cores at 240 MHz, from one `ecu.toml`. This
directory is the **owner** image, CM7_0's (the lockstep pair): examples/h735_app's three function
blocks on a thread of their own, the comm thread on FlexCAN0, and what the bare-metal target cannot
carry: a diagnostic server over ISO-TP, the shell, and a trace of every thread switch and interrupt.
The partition `sat` of the same `ecu.toml` is the **satellite** image, CM7_2's, generated into
[`../s32k358_cm7_2_app`](../s32k358_cm7_2_app/). CM7_0 starts CM7_2, sends its signals on CAN, and
the two cores check what each other publishes. CM7_2 also drives a CAN bus of its own, FlexCAN1, **which the
board wires to nothing: it hears its own frames inside the chip**, so what it shows is the two cores and the
controller, not a transceiver or another node. Neither image has cross-core code of its own: the
generated code calls `boards/common/xcore_owner.c` and `xcore_sat.c`, and the board supplies the
release (`boards/s32k358frdm/xcore_release.c`).

```
ecu.toml ──loom2v [target] threadx──▶ gen/ ports/ sig/ ─┐
app/*.v  (pure FBs) ─────────────────────────────────────┼─ V -freestanding ─▶ build/app.c ─┐
main.v   (board init + gen.boot) ─────────────────────────┘                                  ├─ gcc, threadx.ld ─▶ build/app.elf ─▶ jlink.sh flash
boards/s32k358frdm (reset entry, IVT, vectors, clocks, STM_0, FlexCAN0 pins and Rx interrupt) ┤
boards/common (crt0, the ThreadX low-level init, the comm and shell glue, the trace hooks) ───┤
driver/can (-DBLOB_CAN_FLEXCAN) + ThreadX (ports/cortex_m7/gnu) ───────────────────────────────┘
```

## What it does

| core | thread | priority | what |
|---|---|---|---|
| CM7_0 | `comm` | 1 | owns FlexCAN0: woken by its Rx interrupt, it drains the FIFO into the diagnostic server, the shell and the trace module, and sends what they, the telemetry and CM7_2's signals produce |
| CM7_0 | `app_main` | 10 | the Loom with Governor (100 ms), Load (1 ms), Heartbeat (100 ms), XcoreCheck (1 ms) and BusAnswer (10 ms) |
| CM7_2 | `comm` | 10 | owns FlexCAN1 in the same way; what CM7_0 builds for it comes over a queue, and what CM7_0 needs of it goes back over another |
| CM7_2 | `sat_main` | 11 | the Loom with SatLoad (10 ms), SatChurn (2 ms), SatCheck (1 ms) and BusAsk (10 ms) |

Across the cores (`app/xcore_fbs.v`), every signal a checked pair, so a torn read shows:

| signal | from, to | what |
|---|---|---|
| `SatCount` {n, acc} | CM7_2 to CAN (`0x201`) | SatLoad's count and accumulator, each 10 ms |
| `SatStress` {k, chk} | CM7_2 to CM7_0 | SatChurn's counter and `k * 2654435761`; XcoreCheck counts a read whose two fields disagree |
| `OwnBeat` {seq, chk, up_reads, up_bad} | CM7_0 to CM7_2 | XcoreCheck's counter, its tally of `SatStress`, and a check word over the three; SatCheck counts a read whose `chk` does not match its other words |
| `XcoreBad` {bad, seen} | CM7_2 to CAN (`0x202`) | both directions' bad reads summed, and how many SatCheck judged |
| `BusTurns` {n, bad} | CM7_2 to CAN (`0x203`) | the turns made over CM7_2's bus (below), and the answers late, damaged or lost |

On CM7_2's bus a turn crosses both cores. BusAsk on CM7_2 asks for a number (`0x310`, every 10 ms); CM7_2 hears
the frame and passes it to CM7_0 whole. BusAnswer there answers (`0x311`, every 10 ms, with E2E that CM7_0 builds)
and the frame goes back down to be sent. CM7_2 hears that one too, and both cores check it. Then BusAsk asks for the next
number.

SatChurn also spins for a varying part of a millisecond, so the instant each core publishes moves
against the other core's tick: both ticks come from one clock and would otherwise stay in step.

On FlexCAN0 (J15), classic at 500 kbit/s:

| id | what |
|---|---|
| `0x7E0`, `0x7E1` | CpuLoad and LoadDetail, once a second |
| `0x201`, `0x202`, `0x203` | SatLoadFrame, XcoreFrame and BusFrame, CM7_2's three signals, every 100 ms |
| `0x516` | the node's NM frame, every 100 ms while it requests the network |
| `0x7C0` / `0x7C8` (functional `0x7DF`) | the diagnostic server: 0x10 (0x10 02 hands the ECU to its boot manager), 0x22 (`0xF190`, `0xF189`, and `0xF195`, the running image's version), 0x3E and 0x11; the boot manager answers on the same ids while it stays |
| `0x7F0` in, `0x7F1` out, `0x7F2` flow control | the shell (`help`, `ps`, `uptime`, `bmc`, `stat`) |
| `0x7EC`..`0x7EF` | the trace module: command, response, records, dump flow control |

**0x27 is not served.** The description gates nothing behind a security level, so the server
answers 0x27 with serviceNotSupported.

**The journal** (`[nvm]`, [docs/nvm.md](../../docs/nvm.md)) lives in the C40 data flash, two
halves of four 8 KB sectors (`boards/s32k358frdm/bootmap.h`, `flash_c40.c`). `LoadCmd`, the
Governor's place in its sweep, is persisted: journaled at most once every 40 s (`min_write_ms`,
which the generator's wear check holds to ten years) and restored before the first activation, so
the sweep goes on after a reset from the value last journaled. A persisted signal needs `[nm]`,
whose sleep edge is where the journal is flushed and its spent half erased; the node requests the
network from boot (NM frame `0x516`, every 100 ms), so alone on a bench it stays awake.

**Left awake, it stops journaling within about 23 hours.** With no sleep edge nothing erases the
spent half: 1024 records at one every 40 s fill a half in 11.4 h, the turnover into the other
half needs no erase, and when that one is full too every write is refused until an erase point
(docs/nvm.md, "A full journal"): a tester's ECUReset, a release of the network (`nm rel` on the
shell), or `nvm_bench.sh`, whose turnover erases the spent half and whose `--erase-journal`
empties both. A reset alone does not: an NM node does not erase at boot. `bench_test.sh` says so
when it finds the journal in that state.

**0x11 resets through MC_ME**, not the core's SYSRESETREQ, which this part does not act on
(`boards/s32k358frdm/diag_board.c`, [docs/s32k358.md](../../docs/s32k358.md)). The next boot's
snapshot names it: MC_RGM FES reads SW_FUNC.

`gen/`, `ports/` and `sig/` are generated, here and in `../s32k358_cm7_2_app`; never edit them. Only
`app/*.v` and the two `main.v` are the example's.

## Layout

| file | what |
|---|---|
| `ecu.toml` | the source of truth: both partitions and their threads, FBs, signals, `[telemetry]`, `[trace]`, `[shell]`, `[isotp]`, the DIDs, `[nm]`, `[nvm]`, `[target] kind = "threadx"` |
| `bus.dbc` | the telemetry frames and CM7_2's two |
| `app/fbs.v` | the three pure FBs (h735_app's, their work constants scaled to this core) |
| `app/xcore_fbs.v` | the four FBs that cross the cores, both cores' (the satellite compiles this directory's `app/`) |
| `main.v` | clock, time base and FlexCAN0's clock and pins, then `gen.boot()` |
| `../s32k358_cm7_2_app/` | CM7_2's image: its `main.v` (`gen.boot()`), its Makefile, and its generated `gen/`, `ports/`, `sig/` |
| `bench_test.sh` | the on-silicon check of both images over SWD |
| `nvm_bench.sh` | the flash driver and the journal on the chip, their functions called through GDB |
| `boot_flash_bench.sh` | the boot manager writing the application slot: its driver, and a whole download through its server, called through GDB |
| `test/bus_bench.sh` | the bus checks through blobly_net: `test/diag.lua`, then the trace tool |
| `test/s32k358_threadx.blobnet` | the J15 bus as a blobly_net project |
| `gen/` `ports/` `sig/` | generated by `loom2v` |

## Build, flash, test

```sh
make -C ../.. deps          # the S32K358 headers and ThreadX into third_party/ (once)
make                        # generate (both images' code) + transpile + cross-compile -> build/app.elf,
                            # and the boot manager -> build/boot/boot.elf
make -C ../s32k358_cm7_2_app   # CM7_2's image -> its build/app.elf
make flash                  # builds CM7_2's too, then scripts/jlink.sh flash, one session: the boot
                            # manager, the application's factory image and CM7_2's image
BLOB_S32K358_SERIAL=<S/N> ./bench_test.sh --flash              # flash + the checks over SWD
BLOB_S32K358_SERIAL=<S/N> LOOPBACK=1 ./bench_test.sh --flash   # the same, with FlexCAN0 in loopback
BLOB_S32K358_SERIAL=<S/N> ./nvm_bench.sh --flash               # the flash driver and the journal
BLOB_S32K358_SERIAL=<S/N> ./nvm_bench.sh --flash --erase-journal   # start from an empty journal
BLOB_S32K358_SERIAL=<S/N> ./boot_flash_bench.sh --flash        # the boot manager programs the application
```

`bench_test.sh` needs no bus. It reads both running images through jlink.sh's attach, CM7_2's
memory through CM7_0's access port: the boot (240 MHz on the PLL, STM_0 on the crystal, CM7_2
started), each kernel's threads, tick against host time, trace ring and load, and that FlexCAN0's Rx
interrupt is armed. Then the two cores: the layout handshake, the lifecycle command acknowledged
under this boot's owner nonce, `SatCount` at its rate, and both checks' tallies advancing with no
bad read (`WINDOW_S` seconds, 20 by default); and CM7_2's bus: its frames counted on both cores, and the turns
over it. Then it has the image reset the chip `RESETS` times
(9) through its own `diag_sys_reset` (set as the PC through a GDB server, so it needs
`gdb-multiarch` and `JLinkGDBServerCLExe`): nine resets in a row, more than the eight after which
the chip's own start-up code stops starting an application that has not told it otherwise. After
each it reads the boot's snapshot and that the cores joined again with nothing torn, and after
all of them the two bits with which `reset.S` tells it. Then it hangs CM7_2: its
[watchdog](../../docs/watchdog.md) is made to find a thread late, records it and has CM7_0
restart the chip. Last, the same after `jlink.sh reset`. It also waits for the journal's first
write of the run and, after each of those resets, checks that the value restored is the one the
journal held, and at the end that neither core recorded a crash nobody made.

The node is behind its boot manager (`[boot]` in ecu.toml; `docs/s32k358.md`, "PR 8"), and the
bench begins and ends with it. It first flashes an application with one byte changed and checks
that the boot manager stays. At the end it asks for programming mode as a tester's 0x10 02 would
(`boot_handoff_request`, then the reset, through GDB) and checks that the boot manager takes the
request, stays with CM7_2 not started, and returns to the application about 10 s later. That
adds about a minute to a run.

`nvm_bench.sh` makes the cases the running image does not reach on a bench with no tester. It
stops the image at a breakpoint and calls its own functions through GDB (`bflash_*`, the
journal's `compact`, the generated flush): the driver's refusals, a program and an erase with
their times, a segment made unreadable on purpose, a record cut at the journal's frontier, a
turnover with the erase of the spent half, and a program and an erase with interrupts on while
the tick is counted. It writes data-flash sectors 9..15, which the journal does not use, and the
journal itself; nothing in code flash.

`boot_flash_bench.sh` does the same in the boot manager. It asks it to stay (the request cell the
application leaves), then calls its flash driver in the slot's last sector, spoils a segment
inside the application's image and resets to see the boot manager still come up, and puts a
download of `build/app.img` through the boot manager's own UDS handler: erase, transfer, check,
mark, reset. The debugger stands in for the tester and for the 0x29 unlock, since this bench has
no bus and the chip no entropy for the challenge. It leaves the application it programmed
running.

**`LOOPBACK=1`** builds the image with FlexCAN0 hearing its own frames inside the chip
(`-DBLOB_FLEXCAN_LOOPBACK`, `driver/can/can_flexcan.c`), for a bench with nothing wired to J15: the
node's frames then come back through the Rx FIFO, so the test can count the Rx
interrupts and see the comm thread empty the FIFO. That image sends nothing to J15; flash without
`LOOPBACK` for a bus bench.

The bus checks need J15 wired to a CAN adapter blobly_net opens, **terminated at both ends**: 60 Ω
across CANH-CANL in all, measured with a multimeter with everything powered off, since whether the
board fits a terminator on J15 is not established yet. blobly_net goes beside this repo (or
`BLOBLY_NET`):

```sh
BLOB_S32K358_CAN=cansub:e5a16adf/3 test/bus_bench.sh
```

It runs `test/diag.lua` (the CpuLoad cadence, CM7_2's three frames with `XcoreBad` and `BusBad` 0, 0x28 silencing the bus of each core, 0x3E, 0x10, the
two DIDs, 0x27 refused, the shell, 0x11 followed by both images answering again, and 0x10 02: the
boot manager answers, refuses 0x29 and the erase, and returns on 0x11), then
blobly_net's `cmd/trace_dump` (op_ident and a dump).

## Board specifics

- **The tick** is SysTick on the 240 MHz core clock, 1 ms; `boards/common/tx_initialize_low_level.S`
  is the H7 boards' file, unchanged.
- **The trace clock** is STM_0 at 16 MHz (`TRACE_CLOCK_ADDR` / `TRACE_CLOCK_MHZ` in board.mk), not the
  DWT cycle counter: a J-Link ending its session stops this part's DWT.
- **FlexCAN0's Rx interrupt** is the enhanced Rx FIFO's "data available", on interrupt line 110
  (`FlexCAN0_1`). The flag cannot be acknowledged without taking the frame, so the handler masks it
  and wakes the comm thread, which enables it again before it next waits
  (`boards/s32k358frdm/comm_glue_flexcan.c`).
- **`board_clock_require()`**: an image that takes its tick from the core clock stops with the red
  LED on if the PLL did not come up, rather than run its kernel five times slow on FIRC.
- **CM7_2** runs from its own half megabyte of flash (0x00480000) and SRAM_1, started by this image
  once the clock is up and the shared window's release is written; it takes CM7_0's clock and time
  base and reaches neither the clock tree nor MC_ME, nor anything else of CM7_0's
  ([docs/memory-protection.md](../../docs/memory-protection.md#the-second-core-of-the-s32k358)). A functional
  reset stops it, so every boot starts it again. Debug it with `make -C ../s32k358_cm7_2_app gdbserver` (its own access port,
  localhost:2341) beside this image's.
