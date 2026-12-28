# s32k358_can — the FRDM-A-S32K358's CAN check image (S32K358 port, PR 2)

PR 1's bring-up image, kept and given FlexCAN0. CM7_0 (checked by CM7_1, the lockstep pair) raised
to 240 MHz by `boards/s32k358frdm`, blinking D16 every 500 ms off the STM_0 time base, with globals a
probe reads while the image runs; and FlexCAN0 open on J15 through `driver/can/can_flexcan.c`,
answering a tester on the bus, so what the CAN driver promises (`driver/can/can_port.h`) can be asked
of this silicon. No generation step and no function block:
[`s32k358_threadx`](../s32k358_threadx/) is the generated image on this board.

```
main.v ──V -freestanding──▶ build/app.c ──┐
boards/s32k358frdm/reset.S, ivt.S, board.c ├─ arm-none-eabi-gcc, bare.ld ─▶ build/app.elf ─▶ jlink.sh flash
boards/common/startup.c ───────────────────┤
driver/can (-DBLOB_CAN_FLEXCAN) ───────────┘
```

reset.S initialises the RAM ECC, disables SWT_0 and sets VTOR before any C runs; ivt.S is the boot
header the ROM reads at 0x00400000; startup.c sets up .data/.bss and calls `blob_entry`; board.c
holds the clock tree, the STM_0 time base, FlexCAN0's clock and pins, and the LEDs.

## What it does

`blob_entry` writes `g_canary`, then `board_clock_init()` (the boot snapshot, then the PLL),
`board_timebase_init()` (STM_0 on the 16 MHz crystal, and the core clock measured against it) and
`board_can_clock_pins_init()` (MC_CGM MUX_3 on AIPS_PLAT_CLK / 3 = 40 MHz, FlexCAN0's partition
gate, PTA6/PTA7, and the TJA1043's STB_N and EN high: Normal mode), tries to open an instance the
driver does not serve (refused: REQ-CAN-DRV-005), opens FlexCAN0 classic at 500 kbit/s, asks FlexCAN1
and FlexCAN2 the same promises in loopback ([below](#flexcan1-and-flexcan2)), then loops:

| global | what |
|---|---|
| `g_canary` | `0xB10B1E55`, written once at entry. Anything else: the image never got there, or something wrote its RAM |
| `g_blink` | D16 toggles since entry |
| `g_uptime_us` | `board_now_us()`, every pass of the loop (64 bits) |
| `g_can_open`, `g_can_fd` | FlexCAN0 is open; in CAN-FD mode |
| `g_can_bad_open` | 1: opening instance '3' was refused |
| `g_can_loop` | FlexCAN1's and FlexCAN2's loopback steps that passed, a bit each; 0xFF is all |
| `g_can_rx_irq1`, `g_can_rx_irq2` | the interrupt lines their Rx FIFOs raised, an IRQ number a byte; 114 and 117 expected |
| `g_can_echoed`, `g_can_stall_closes` | frames echoed; stall closes run (below) |

D16 blinks **green** when `board_clock_init()` reached PLL PHI0 and FlexCAN0 is open, and **red**
otherwise: `g_clock_fault` names a clock step that faulted (the core is then on FIRC 48 MHz but for
the two cases the header of `boards/s32k358frdm/board.c` names), `g_can_fault` a step of the CAN
setup, and `g_can_open` 0 an open that failed. So a cold boot with no probe attached shows which.
The board's own globals sit beside these: `g_cpu_mhz`, `g_clock_fault`, `g_clock_fault_reg`, the
time base's `g_timebase_src`, `g_timebase_fault`, `g_timebase_fault_reg` and `g_core_khz`,
`g_can_fault` and `g_can_fault_reg`, and the boot snapshot `g_boot_*`
(`boards/s32k358frdm/s32k358frdm.h`). D16 keeps its 500 ms whatever the core clock: the time base
runs off the crystal.

### On the bus

All ids 11-bit; `main.v`'s header is the reference.

| frame | what |
|---|---|
| any data frame but 0x6F0 | echoed with id + 1, its width (11 or 29 bit) and payload kept, in the channel's format (open CAN-FD, every frame goes out as CAN-FD) |
| `0x6F3` | one counting byte every 100 ms: the node is alive |
| `0x6F0` | a command, byte 0 the opcode, answered on `0x6F1` |

| command | answer |
|---|---|
| `01` / `02` | close and open again, classic / CAN-FD (2 Mbit/s data phase), then the status |
| `03` | the status: `[op, mode, rx_overruns (u16 BE), busoff_recoveries (u16 BE), flags, g_can_fault]` |
| `04 hi lo` | read nothing for hi:lo ms (at most 5000), then the status: a burst sent meanwhile overflows the enhanced Rx FIFO (REQ-CAN-DRV-008) |
| `05 n` | n frames (1..32) on `0x6F2` as fast as they go, then `[05, sent, tx_idle after the last send, tx_idle at the end, µs until tx_idle (u32 BE)]`: tx_idle is the wire, not the message buffer |
| `06 1` / `06 0` | arm / disarm the stall close: a frame pending 50 ms closes the channel for 5 s, then it opens again and sends the status with flag 1, and nothing goes out in between (REQ-CAN-DRV-009) |

### FlexCAN1 and FlexCAN2

The driver serves three controllers and the board wires one. The Makefile's
`-DBLOB_FLEXCAN_LOOPBACK=6u` (a bit a controller) has the driver run the other two in FlexCAN's internal
loopback, each hearing its own frames inside the chip, and `board.c` open their gates. At boot,
with FlexCAN0 open, `loop_check` opens both, classic and then CAN-FD, sends a frame of its own on
each (8 bytes on an 11-bit id, then 64 on a 29-bit one), and asks that each receives that frame and
nothing else. In between it asks which interrupt line each Rx FIFO raises, which no document we have
says and `boards/s32k358frdm/comm_glue_flexcan.c` assumes. Nothing of it reaches a pin. An image
that stops there (`g_uptime_us` stands still) shows in `g_can_loop` how far it came.

## Build

```sh
make -C ../.. deps-cmsis        # cmsis_core plus hal_nxp's S32K358 headers
make                            # build/app.elf (V=<path to v> for a pinned V)
make excl-probe                 # build/probe/excl_probe.elf, below
```

## Flash, read, debug

Everything goes through `scripts/jlink.sh`, which needs the probe's serial number:

```sh
export BLOB_S32K358_SERIAL=<S/N>    # as JLinkExe prints it
make flash                          # jlink.sh flash: allow-list and IVT checks, LoadFile, the IVT read back, r, g
../../scripts/jlink.sh read build/app.elf g_blink        # attaches: no halt, no RAM written
../../scripts/jlink.sh mem 0x4028C000                    # MC_RGM DES, live
make gdbserver                      # CM7_0 on localhost:2331; then, in another shell:
make gdb                            # gdb-multiarch on build/app.elf, attached (no `load`)
```

`make gdb` attaches only: a `load` from GDB would write flash around jlink.sh's checks.

## bench_test.sh

```sh
BLOB_S32K358_SERIAL=<S/N> ./bench_test.sh --flash
SOAK_S=600 BLOB_S32K358_SERIAL=<S/N> ./bench_test.sh --flash    # plus the 10-minute soak
```

Exit 0 pass, 1 a check or the tooling failed, 2 skipped. It skips without touching the probe when
`--flash` or `BLOB_S32K358_SERIAL` is missing or that J-Link is not on USB, and after the identity
read when the chip is not part 358, so `make hwtest` on another bench does not fail. It builds,
flashes, then reads the running image over attach-only sessions (`jlink.sh mem`), about 75 s plus
`SOAK_S`:

| plan item | checked |
|---|---|
| 1 | `jlink.sh probe` reads part 358 |
| 2 | flash returns 0 with a clean log, so the IVT read back before the first reset matched (jlink.sh compares it and resets only on a match); after the reset, the IVT and the vector table's SP and reset words read back as the ELF has them |
| 3 | `g_uptime_us` ~55 s apart advances with host time within 3%, on FXOSC (`g_timebase_src` 2, `g_timebase_fault` 0); `g_core_khz` 240000 within 1%; `g_cpu_mhz` 240, `g_clock_fault` 0 |
| 4 | `g_blink` advances while `g_canary`, the boot snapshot and the live DES/FES stay as they were |
| 5 | with `SOAK_S`: uptime continuous every 30 s, FREC 0 |
| 7 | the boot snapshot printed whole; SWT_0's CR read with WEN 0, SWT_1's and SWT_2's read with WEN 0 or gated (a gated watchdog cannot count) |
| 8 | DEMCR printed; VC_CORERESET armed fails (jlink.sh flash and reset clear it after g and check it took) |
| 10 | after `jlink.sh reset` the image restarted, the snapshot names a reset kind and the live DES/FES read 0 |

Also: DHCSR (not halted, not locked up), ICSR (thread mode), VTOR (the image's table),
HSE_CONFIG_GPR3 bit 5 (not in SBAF recovery), DCMRWP1 bits 22 and 23 (nor will resets end in it) and MVFR0 (single precision). And FlexCAN0 as the
board and the driver left it, which needs no bus: `g_can_fault` 0, open classic, instance '3'
refused, MUX_3 on AIPS_PLAT_CLK / 3, the pads and the TJA1043's STB_N and EN, MCR out of freeze and
disable, CBT's 500 kbit/s, FDCTRL classic and the enhanced Rx FIFO on. And FlexCAN1 and FlexCAN2 in
loopback: `g_can_loop` 0xFF, `g_can_rx_irq1` 114 and `g_can_rx_irq2` 117. Item 6's FCCU NCF_S0
is printed, boot copy and live, to compare with the power-cycle baseline. Every JLinkExe session's
command file and log is kept in `~/.cache/blob-jlink`.

Nothing here is timed by CYCCNT: J-Link clears DEMCR when a session ends, and the DWT then stops
until the next connect (docs/s32k358.md, "What a connect does to the chip"). `g_uptime_us` is
STM_0's count on the crystal, so against host time it reads the crystal; `g_core_khz` is the core's
cycles (SysTick) in 1 ms of STM_0, so it reads the PLL against the crystal. Both are board.c's
(THE TIME BASE).

### By hand

- **Item 1:** what the identity check does on a foreign board (an STM32 on the same probe):
  `jlink.sh probe` runs SEGGER's S32K3 script before MIDR1 is read (jlink.sh, WHAT A CONNECT DOES).
- **Item 2:** what a FAILED LoadFile prints, and JLinkExe's exit status then: jlink.sh refuses a
  missing image before the probe, so run JLinkExe by hand on a command file `LoadFile
  /nonexistent.elf` / `exit`, and narrow jlink.sh's `log_failed` and `log_loaded` to what it says.
- **Item 6:** after a power cycle with no connect, `../../scripts/jlink.sh mem 0x40384080` (FCCU
  NCF_S0) is the baseline; then again after `make flash`.
- **Item 8:** the first flash's start session log (`~/.cache/blob-jlink/*-flash-start.log`): the
  `w4` line, and DEMCR as read back after it.
- **Item 9:** power-cycle the board (USB out and in), connect nothing, then
  `../../scripts/jlink.sh read build/app.elf g_blink` twice (it advances),
  `read build/app.elf g_boot_des` (bit 0, F_POR), `mem 0x4028C014` (FREC 0) and `mem 0x4039C028`
  (bit 5 clear).
- **Item 11:** the exclusives probe, below; then `make flash` again.
- **Item 12:** `make gdbserver`, then
  `gdb-multiarch build/app.elf -ex 'target remote :2331' -ex 'break blob_entry'`.

## The bus checks (`test/can_bench.sh`)

`test/can_check.lua`, run through blobly_net, asks the image the driver's promises from J15. It
needs the image running (`./bench_test.sh --flash`), J15 wired to a CAN adapter blobly_net opens and
terminated (60 Ω across CANH-CANL in all, measured with a multimeter with everything powered off),
the adapter named by `BLOB_S32K358_CAN` without a rate, and blobly_net beside this repo (or
`BLOBLY_NET`):

```sh
BLOB_S32K358_CAN=cansub:e5a16adf/3 test/can_bench.sh            # exit 0 pass, 1 failed, 2 skipped
BLOB_S32K358_CAN=cansub:e5a16adf/3 test/can_bench.sh --busoff   # plus the two shorts, by hand
```

| test | what |
|---|---|
| alive | 16 to 24 heartbeats in 2 s (20 sent; an adapter may deliver in batches), counting |
| open classic | the status says classic, `g_can_fault` 0 |
| classic | 11- and 29-bit frames of 0, 1, 7 and 8 bytes at the edge ids come back with id + 1, width and payload kept (REQ-CAN-DRV-010) |
| CAN-FD | the same at 8..64 bytes with BRS, and classic frames sent to it, come back as CAN-FD; then classic again |
| tx_idle | a burst of 8: in order, tx_idle false right after the last send and true at the end, at least one frame's time later |
| rx_overruns | 64 frames while the image reads nothing for 1.5 s raise `rx_overruns` (REQ-CAN-DRV-008) |
| bus-off (`--busoff`) | a short of CANH to CANL on J15 is recovered from: the heartbeat returns and `busoff_recoveries` rises |
| deliberate close (`--busoff`) | with the stall close armed, a second short closes the channel: the first frame after it is the close's status, 5 s later, with no recovery counted (REQ-CAN-DRV-009) |

`test/s32k358_can.blobnet` is the bus as a blobly_net project: one CAN-FD row at the image's rates
(500 kbit/s, 2 Mbit/s data), which carries the classic frames too.

## The exclusives probe (`make excl-probe`)

Does LDREXB/STREXB work on CM7_0, in SRAM_0 and in DTCM? Evidence for D18, which keeps every
exclusive out of this board's images whatever this finds (NXP: the S32K3 does not support them; RM §17.1.1).
A C-only image linked with the same board files, entered as `excl_probe_main`; it copies the vector
table into RAM with its own HardFault and SysTick handlers and points VTOR there. Never part of
`all`: it carries the instructions `scripts/check_exclusives.sh` refuses.

```sh
make excl-probe && make flash-probe      # runs once, ~0.3 s; D16 then lights steady
../../scripts/jlink.sh mem 0x$(arm-none-eabi-nm build/probe/excl_probe.elf | awk '$3 == "g_probe" { print $1 }') 30
```

D16 ends **green** when no stage faulted, **red** when one did. The 30 words of `g_probe`:

| word | field | reads |
|---|---|---|
| 0 | `magic` | `0x45584350`, or the probe never reached its first stage |
| 1 | `stage` | 7 when every stage ran or faulted; 1-3 SRAM, 4-6 DTCM (single, clrex, contended) |
| 2 | `vtor` | the RAM table's address, as read back |
| 3 | `faults` | faults taken |
| 4 | `fault_stage` | the stage the first fault hit, 0 for none |
| 5-9 | `cfsr` `hfsr` `bfar` `mmfar` `fault_pc` | the first fault's registers and stacked PC |
| 10-19 | SRAM_0 | the ten fields below |
| 20-29 | DTCM (cell at 0x20008000, above the 32 KB a connect fills) | the ten fields below |

Per region:

| offset | field | reads |
|---|---|---|
| +0 | `single` | one LDREXB/STREXB pair's status: 0 stored, 1 refused, `0xFFFFFFFF` not run (a fault before it) |
| +1 | `after_clrex` | STREXB's status after CLREX: 1 when CLREX cleared the monitor |
| +2 | `ok` | contended STREXB status 0: 262144 when the run finished |
| +3 | `refused` | status 1 |
| +4 | `other` | any other status (the architecture defines only 0 and 1) |
| +5 | `lost` | increments overwritten: a STREXB stored over a SysTick write it never saw |
| +6 | `extra` | increments that happened though STREXB said they did not |
| +7 | `ticks` | SysTick's plain increments of the same byte, one every 997 cycles |
| +8 | `window` | ticks that landed while the flag around an LDREXB..STREXB pair was set |
| +9 | `stuck` | 1 when STREXB refused 100000 times in a row; the run stopped there |

Reading it: an exception clears the local monitor (ARM, Cortex-M7 Devices Generic User Guide,
"Synchronization primitives"), so where the exclusives work, `lost` and `extra` are 0, `single` 0,
`after_clrex` 1, and `refused` is somewhat below `window`: the flag is set a few instructions before
the LDREXB and cleared a few after the STREXB, and a tick there counts in `window` but refuses
nothing. `lost` > 0 means a STREXB stored over a write it should have refused; `stuck` 1 or
`single` 1 means STREXB never stores there; a fault says the bus rejects the access (CFSR names
it); `window` 0 means the contender never hit a window and the region's run says nothing. Record the 30 words and the reading in docs/s32k358.md, then reflash this
image.
