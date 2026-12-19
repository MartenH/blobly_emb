# s32k358_dual — both cores of the FRDM-A-S32K358, bare metal (S32K358 port, PR 3)

Two images in one flash session. CM7_0 (checked by CM7_1, the lockstep pair) boots alone through
its IVT, raises the clock, starts the STM_0 time base and then starts CM7_2, which runs an image of
its own from the second half megabyte of code-flash block 0. From then on the two talk through the
board's shared window, the way the H755's cores do: plain-store channels (`boards/common/xioc.h`)
in a RAM block both map, and a doorbell interrupt each way. No RTOS, no generation step and no
function block: the generated two-core image is PR 5's, and replaces this one.

```
cm7_0/main.v ─V─▶ build/cm7_0.c ─┐ reset.S, ivt.S, startup.c, board.c ─ bare.ld ──────▶ build/cm7_0.elf ─┐
                                 dual.h, boards/s32k358frdm/xcore.h                                     ├─▶ jlink.sh flash
cm7_2/main.v ─V─▶ build/cm7_2.c ─┘ reset.S, startup.c, board.c (-DBOARD_SATELLITE) ─ bare_cm7_2.ld ─▶ build/cm7_2.elf ─┘
```

| | CM7_0 (the owner) | CM7_2 (the satellite) |
|---|---|---|
| flash | 0x00400000, 512 KB, the IVT first | 0x00480000, 512 KB, its vector table first |
| RAM | SRAM_0 from 0x20404000 | SRAM_1, 0x20440000 |
| shared | SRAM_2, 0x20480000 (`xcore.h`) | the same |
| LED | D16, 500 ms | D22, at the half-period CM7_0 commands |

The satellite links the same `board.c`, built with `-DBOARD_SATELLITE`: one time base, one LED and
one doorbell implementation for both cores, and everything only the owner may do (the clock tree,
MC_ME, the reset snapshot, starting the other core) compiled out of it. CM7_2 never writes MC_ME.

## What crosses

All four are cells of `boards/s32k358frdm/xcore.h`'s map, named in `dual.h`:

| cell | writer | what |
|---|---|---|
| the heartbeat | CM7_2 | a magic word and a count, every pass of its loop: CM7_0 waits for it once, after the start |
| the pattern | CM7_2 | four words that follow from one counter (`n`, `n * K`, `~n`, `n ^ 0xA5A55A5A`), published every pass. CM7_0 reads it as fast as it can: a value whose words do not agree is torn, one not newer than the last is a regression |
| the command | CM7_0 | CM7_2's blink half-period, 125 ms and 500 ms by turns every 4 s, and the doorbells CM7_0 has taken |
| the bell counts | CM7_2 | the doorbells CM7_2 has taken and has rung |

The doorbell is MSCM's core-to-core interrupt 0 (`board_doorbell_ring`, NVIC interrupt 0 on the
core rung). Each core rings every 20 ms, and only once the other has said it took the last ring, so
the counts on the two sides can be compared; a ring not taken within 100 ms is counted
(`g_bell_timeouts`).

| global (CM7_0) | what |
|---|---|
| `g_canary` | `0xB10B1E55`, written once at entry |
| `g_cpxnum` | MSCM CPXNUM as this core reads it: 0 |
| `g_sat_up`, `g_hb` | CM7_2's heartbeat was seen; its count |
| `g_reads`, `g_tears`, `g_regress` | pattern values read; torn; not newer than the one before |
| `g_half_us` | the half-period commanded now |
| `g_peer_taken`, `g_peer_rung`, `g_bell_timeouts` | what CM7_2 says it took and rang; rings it did not take in time |
| `g_domains`, `g_erm_open` | XRDC and SEMA42 as found at boot; which ERM clock gates opened (below) |
| `g_blink`, `g_uptime_us` | D16 toggles; `board_now_us()` every pass |

| global (CM7_2) | what |
|---|---|
| `g_canary` | `0xB10B1E72` |
| `g_cpxnum` | MSCM CPXNUM as this core reads it: 2 (processor 1 is the lockstep checker's) |
| `g_itcmcr`, `g_dtcmcr` | its own TCM control registers after `reset.S` |
| `g_release_id` | the identity of the release CM7_0 started it under |
| `g_n` | patterns published |
| `g_half_us`, `g_peer_taken`, `g_bell_timeouts` | the command as taken; rings CM7_0 did not take in time |
| `g_blink`, `g_uptime_us` | D22 toggles; `board_now_us()` every pass, on CM7_0's epoch |

The board's own globals sit beside these in each image (`boards/s32k358frdm/s32k358frdm.h`):
`g_core2_fault` and `g_core2_fault_reg` (why CM7_2 was not started), `g_doorbell_rung` and
`g_doorbell_taken`, the clock's and the time base's.

D16 blinks **green** when the clock came up and CM7_2 started, **red** otherwise. D22 blinks
**blue** when CM7_2 runs on CM7_0's time base; lit **red** without blinking, CM7_2 found no time
base running; dark, CM7_2 is not running. D16 lit without blinking is the same on CM7_0.

At boot, before CM7_2 runs, CM7_0 also reads what the domain controller (XRDC) and the hardware
semaphores (SEMA42) hold unconfigured into `g_domains` (plan D17: a record, nothing is configured),
and opens the two error-reporting modules' clock gates (ERM_0, ERM_1) so a memory error during the
run is on record. Both are `dual.h`'s; they open clock gates and write nothing else.

## Build, flash, read, debug

```sh
make -C ../.. deps-cmsis        # cmsis_core plus hal_nxp's S32K358 headers
make                            # build/cm7_0.elf and build/cm7_2.elf
export BLOB_S32K358_SERIAL=<S/N>
make flash                      # both images in one session through CM7_0, then reset
../../scripts/jlink.sh read build/cm7_0.elf g_reads                          # attaches: no halt
../../scripts/jlink.sh read build/cm7_2.elf g_n                              # CM7_2's, through CM7_0's access port
make gdbserver                  # CM7_0 on localhost:2331
make gdbserver-cm7-2            # CM7_2 on localhost:2341, beside it on the same probe
make gdb                        # gdb-multiarch on build/cm7_0.elf, attached (no `load`)
make gdb-cm7-2                  # the same for CM7_2
```

**Read CM7_2's globals through CM7_0's access port**, the default device: SRAM is one bus address
from either. A session through `--device S32K358_M7_2` resets the chip about once in two hundred
(a debugger's reset as the session closes, [docs/s32k358.md](../../docs/s32k358.md)); it is for
what only that port shows, CM7_2's own registers and a GDB session on it.

**Leave a GDB session with `monitor go`, then `detach`.** Attaching halts the core. J-Link's
S32K3 connect has run a RAM-initialisation routine on it and left a breakpoint of its own in the
DTCM; a `detach`, `kill` or `quit` from the halted core lets it run on from there with debug off,
and the core ends in a HardFault (seen on both cores). `../../scripts/jlink.sh reset` recovers.

While either core is halted STM_0 stands still (`board.c` clears both of its debug-freeze disable
bits), so the other core's `board_now_us()` stops too: neither counts a doorbell timeout for a
core a debugger is holding.

## bench_test.sh

```sh
BLOB_S32K358_SERIAL=<S/N> ./bench_test.sh --flash
SOAK_S=600 BLOB_S32K358_SERIAL=<S/N> ./bench_test.sh --flash    # plus the 10-minute soak
```

Exit 0 pass, 1 a check or the tooling failed, 2 skipped (no `--flash`, no `BLOB_S32K358_SERIAL`,
that J-Link not on USB, or another chip). About a minute plus `SOAK_S`.

| plan item | checked |
|---|---|
| 1 | MC_ME PRTN0_CORE4: CM7_2 enabled, running, started at its vector table; `g_core2_fault` 0 |
| 2 | `jlink.sh --device S32K358_M7_2 connect` returns CM7_2's CPUID and a PC inside its image; MSCM CPXNUM reads 0 through CM7_0's access port and 2 through CM7_2's |
| 3 | after that connect the heartbeat advances and both canaries are intact |
| 4 | at least 200,000 pattern values read, 0 torn, 0 out of order |
| 5 | 0 doorbell timeouts on either core; the rings one core sent against the rings the other took, read in turn |
| 6 | DCMROD4 bit 31 (CM7_2 lockup) clear, live and in the boot snapshot |
| 7 | after `jlink.sh reset` CM7_0 found CM7_2 stopped and started it again |
| 8 | `g_domains` printed: XRDC CR, HWCFG and MDA_W0_0..7, SEMA42's gates behind its opened clock gate |
| 9 | two GDB servers on the one probe, one per core: each attaches, reads a PC inside its image, resumes and detaches, and both cores run on (needs `gdb-multiarch`) |
| 10 | with `SOAK_S`: every 30 s the canaries, the tally, the doorbells, both uptimes and MC_RGM FREC |

At the end, soak or not: ERM_0's and ERM_1's status registers read 0 (no memory error on record
since boot), FCCU NCF_S0 is printed beside its boot value, and neither core is halted, locked up or
in a fault handler. Both uptimes must have kept host time since item 7's reset: a chip restarted
on the way fails the run, named with the reset MC_RGM recorded, since the few checks that go
through CM7_2's access port can cause one (above).

The board checks proper (the IVT, the clocks against host time, the boot snapshot) are
[`../s32k358_can`](../s32k358_can/)'s and are not repeated here.
