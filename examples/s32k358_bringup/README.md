# s32k358_bringup — the FRDM-A-S32K358 bring-up image (S32K358 port, PR 1)

The first image on the S32K358: CM7_0 (checked by CM7_1, the lockstep pair) raised to 240 MHz by
`boards/s32k358frdm`, blinking D16 every 500 ms off the STM_0 time base. No generation step, no bus,
no function block: only the board, and three globals a probe reads while the image runs. It goes
away in PR 2, when `s32k358_app` takes its board checks over.

```
main.v ──V -freestanding──▶ build/app.c ──┐
boards/s32k358frdm/reset.S, ivt.S, board.c ├─ arm-none-eabi-gcc, bare.ld ─▶ build/app.elf ─▶ jlink.sh flash
boards/common/startup.c ───────────────────┘
```

reset.S initialises the RAM ECC, disables SWT_0 and sets VTOR before any C runs; ivt.S is the boot
header the ROM reads at 0x00400000; startup.c sets up .data/.bss and calls `blob_entry`; board.c
holds the clock tree, the STM_0 time base and the LEDs.

## What it does

`blob_entry` writes `g_canary`, then `board_clock_init()` (the boot snapshot, then the PLL) and
`board_timebase_init()` (STM_0 on the 16 MHz crystal, and the core clock measured against it), then
loops:

| global | what |
|---|---|
| `g_canary` | `0xB10B1E55`, written once at entry. Anything else: the image never got there, or something wrote its RAM |
| `g_blink` | D16 toggles since entry |
| `g_uptime_us` | `board_now_us()`, every pass of the loop (64 bits) |

D16 blinks **green** when `board_clock_init()` reached PLL PHI0 and **red** when a step of it
faulted (`g_clock_fault` names the step; the core is then on FIRC 48 MHz but for the two cases the
header of `boards/s32k358frdm/board.c` names), so a cold boot with no probe attached shows which. The
board's own globals sit beside these: `g_cpu_mhz`, `g_clock_fault`, `g_clock_fault_reg`, the time
base's `g_timebase_src`, `g_timebase_fault`, `g_timebase_fault_reg` and `g_core_khz`, and the boot
snapshot `g_boot_*` (`boards/s32k358frdm/s32k358frdm.h`). D16 keeps its 500 ms whatever the core
clock: the time base runs off the crystal.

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
HSE_CONFIG_GPR3 bit 5 (not in SBAF recovery) and MVFR0 (single precision). Item 6's FCCU NCF_S0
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

## The exclusives probe (`make excl-probe`)

Does LDREXB/STREXB work on CM7_0, in SRAM_0 and in DTCM? Evidence for D18, which keeps every
exclusive out of the images whatever this finds (NXP: the S32K3 does not support them; RM §17.1.1).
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
it); `window` 0 means the contender never hit a window and the region's run says nothing. Record the 30 words and the reading in docs/s32k358.md, then reflash the
bring-up image.
