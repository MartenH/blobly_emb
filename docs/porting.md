# Porting — the platform line (board, CAN driver, OSAL)

Everything above `boards/`, `driver/` and `osal/` is platform-independent V. Porting
blobly to a new target means a **board layer** (how the chip starts and what an image
links), **one CAN backend** and **one OSAL backend** — the framework, the generated
code, and the application FBs never change. This is the seam, how to pick a backend,
and what each one has to provide.

Four boards exist today: three STM32H7 boards (`h723`, `h735dk`, `h755zi`) with all
three layers, and the NXP FRDM-A-S32K358 (`s32k358frdm`), which has them too: FlexCAN
(`driver/can/can_flexcan.c`, FlexCAN0..2), ThreadX on both cores, the NvM journal and the boot manager
([s32k358.md](s32k358.md)). A fifth, `sim_m7`, is QEMU: a node's image run on the PC, with a stand-in for
each driver ([simulated-board.md](simulated-board.md)), and a sixth, `linux`, is the PC itself: a two-core
node with a process per core ([threadx-linux-port.md](threadx-linux-port.md)).

## The CAN driver port

The whole contract the COM bridge depends on is eight C functions
([driver/can/can_port.h](../driver/can/can_port.h)):

```c
int      blob_can_open (const char *name, int fd_mode);                 /* >=0 handle, -1 fail */
int      blob_can_send (int h, uint32_t id, const uint8_t *d, uint8_t len, int flags);   /* flags: BLOB_CAN_FLAG_FD|EXT */
int      blob_can_tx_ready(int h);                                      /* 1=Tx can accept now, 0=full */
int      blob_can_tx_idle (int h);                                      /* 1=all handed-off frames transmitted */
int      blob_can_recv (int h, uint32_t *id, uint8_t *d, uint8_t *len, int *flags); /* 0=frame (flags=FD|EXT), -1=none */
uint32_t blob_can_rx_overruns(int h);   /* count of Rx-overrun events since open, each >=1 frame lost */
uint32_t blob_can_busoff_recoveries(int h); /* count of bus-off recoveries since open; 0 where the platform owns it */
void     blob_can_close(int h);
```

The `flags` word carries the per-frame format: `BLOB_CAN_FLAG_FD` (CAN-FD vs classic)
and `BLOB_CAN_FLAG_EXT` (29-bit extended vs 11-bit standard id). `send` reads them from
the caller's frame; `recv` reports them for the received frame. A backend must **drop
REMOTE (RTR) frames** in `recv` (return "none") — the `Frame` has no RTR flag, so a
forwarder would otherwise emit a data frame with meaningless bytes.

`blob_can_busoff_recoveries` surfaces bus-off recovery (REQ-CAN-DRV-009): a backend that owns
the controller re-initiates bus participation after bus-off and counts it; a backend where the
platform owns recovery (SocketCAN's kernel `restart-ms`, a CanIf CDD above CanSM) returns 0.

`blob_can_rx_overruns` surfaces receive-with-loss (REQ-CAN-DRV-008): when frames arrive
faster than `recv` drains them and overflow the Rx buffer, the backend counts the overrun
**events** (a monotonic loss indicator — one hardware overrun flag can cover several
dropped frames, so it's a lower bound, not an exact frame total) rather than dropping
silently. Each backend reports it from its own overflow source: FDCAN counts `IR.RF0L`
(Rx-FIFO0 message lost), FlexCAN `ERFSR.ERFOVF` (enhanced Rx FIFO overflow, polled from
`recv` and from the counter read), the ST HAL `FDCAN_FLAG_RX_FIFO0_MESSAGE_LOST`, the CanIf CDD its
SPSC-ring push failures, and host SocketCAN the `SO_RXQ_OVFL` per-socket drop count.

A tester reads both counts with 0x22, from a `[[did]]` with `can_errors = "<bus>"`
([diagnostics.md](diagnostics.md), "DIDs").

`blob_can_tx_ready` is the non-blocking back-pressure query: return 1 only when `send`
can accept a frame right now (e.g. the Tx FIFO has a free slot). A burst sender (the
ISO-TP dump / UDS response) gates on it — `for tx_ready() && link.poll(...) { send() }` —
so it never overruns the FIFO and never blocks; `send` itself must stay non-blocking
(report full, don't spin). Report it as accurately as the backend allows: FDCAN checks
`TXFQS.TFQF`, host SocketCAN polls `POLLOUT`; a backend that can't pre-query (e.g. CanIf,
which owns its own Tx buffering) returns 1 and relies on that buffering being sized for
the worst case.

It is **polled** on purpose: the bridge is tick-driven, so `recv()` returns the next
queued frame or "none". `can.v` calls exactly these and is backend-agnostic; the
generated `gen/loom_gen.v` only ever touches `can.Channel`.

```mermaid
graph TB
  BR["COM bridge (generated)\nsend / recv frames"]
  PORT["can_port.h — the 8-function contract"]
  SEL["can_backend.c — build-time selector (-D macro)"]
  SOCK["can_socket.c\nSocketCAN / vcan (host, default)"]
  FDC["can_fdcan.c\nSTM32 H7 FDCAN, M_CAN registers (no HAL)"]
  HAL["can_sthal.c\nSTM32 H7 FDCAN via ST HAL"]
  CIF["can_canif.c\nabove AUTOSAR CanIf (CDD)"]
  RING["can_ring.h\nSPSC ring (RxIndication -> tick)"]

  BR --> PORT --> SEL
  SEL -->|default| SOCK
  SEL -->|-DBLOB_CAN_FDCAN| FDC
  SEL -->|-DBLOB_CAN_STHAL| HAL
  SEL -->|-DBLOB_CAN_CANIF| CIF
  CIF -. RxIndication .-> RING --> CIF
```

### Picking a backend

`can.v` compiles one translation unit, `can_backend.c`, which `#include`s exactly
one backend chosen by a `-D` macro. With no macro you get the host SocketCAN build,
so the examples and the blobly_net tests are unaffected.

| Target | Build flag | Backend |
|---|---|---|
| host / sim (vcan) | *(none)* | `can_socket.c` — Linux SocketCAN |
| STM32 H7 boards (`boards/*/board.mk`) | `-cflags '-DBLOB_CAN_FDCAN -I<CMSIS inc>'` | `can_fdcan.c` — FDCAN (Bosch M_CAN) at register level, no HAL |
| STM32 H7, no AUTOSAR | `-cflags '-DBLOB_CAN_STHAL -I<ST HAL inc>'` | `can_sthal.c` — FDCAN via ST HAL |
| AUTOSAR ECU (vendor BSW) | `-cflags '-DBLOB_CAN_CANIF -I<BSW inc>'` | `can_canif.c` — CanIf CDD |

The target backends are only compiled when their macro is set (and their SDK is on
the include path), so they can never break the host build. The bus identifier is the
`name` argument: a netdev (`"vcan0"`) on SocketCAN, a bus index (`"0".."2"`) on the
targets — passed from the example's `main.v` (the one hand-written, platform-aware file).

### Two integration shapes

**You own the driver.** The boards build `can_fdcan.c`, which programs the FDCAN
(Bosch M_CAN) core's registers itself, no HAL: the board enables the peripheral's
clocks and muxes the pins first (`board_can_clock_pins_init`), `board.mk` states the
kernel clock it chose (`-DBLOB_FDCAN_KCLK_HZ`, with `-DBLOB_FDCAN_TQ`), the backend
derives the bit timing from it, and `recv` reads Rx FIFO0. `can_sthal.c` is the same shape for a CubeMX project: `send` →
`HAL_FDCAN_AddMessageToTxFifoQ`, `recv` → poll Rx FIFO0, with CubeMX (`MX_FDCANx_Init`,
called from `main.v`/startup) setting the clock tree, GPIO AF and nominal+data bit
timing, and the backend only starting, stopping and moving frames. On the
**STM32H735G-DK** FDCAN1 and FDCAN2 are wired to onboard 3V3 CAN-FD transceivers at
the board edge, so buses `"0"` and `"1"` are real CAN-FD connectors with no extra
transceiver — wire one straight to a PCAN/Kvaser and the blobly_net tests run
unchanged. The board has a third, for FDCAN3 (CN16), but as delivered it is cut off:
its solder bridges SB29 and SB30 are open, and their pins, PF6 and PF7, carry the audio.
Never close them with an image in flash that plays sound (system_full's h735_node does):
two outputs would drive one pin.

`tools/canregs` runs a register-level driver on the PC (`v test tools/canregs`): `can_fdcan.c` and `can_flexcan.c` as
they are, their registers in plain memory, and a small model of each controller in `model_*.h`. One set of checks holds both
to the port's contract, in states a bench hardly reaches: nobody on the bus to acknowledge, more frames than there is room
for, bus-off and the way back. A new driver of this shape needs a model of its own and no new checks. Bit timing, clocks
and pins are the board's to show. `tools/ioregs` runs the STM32H7's IO driver (`io_stm32.c`) the same way: a pad's polarity,
and the PWM carriers its start refuses.

**You plug in above CanIf (AUTOSAR).** On a vendor BSW you do **not** own the Can
driver/MCAL — CanIf does. blobly integrates as a **CDD / CanIf user**:
`send` → `CanIf_Transmit(TxPduId, …)`; on rx, CanIf calls `Blobly_RxIndication`,
which (in ISR/BSW context) only **pushes into a per-bus SPSC ring**
([can_ring.h](../driver/can/can_ring.h)) that `recv()` drains on the bridge tick.
So application code never runs in CanIf/ISR context — the ring is the ISR↔task
boundary, the same single-producer/single-consumer discipline that makes the IOC
safe. Because `CanIf_Transmit` takes a `PduId` (not a CAN id) and rx arrives as an
`RxPduId`, the backend keeps two small **(bus,id)↔PduId tables** filled from the ECU
extract — the only per-ECU code; everything above is the generated, portable stack.

## The OSAL backend (the other half)

Same pattern for cores / time / the IOC region. The host/sim ("vcan") side is POSIX
and stays the default backend; the targets supply their own:

| Target | Cores | `now_us` | IOC region |
|---|---|---|---|
| host / sim | `fork` + pin per partition | `clock_gettime` | `mmap(MAP_SHARED)` |
| STM32 H7 (no AUTOSAR) | bare M7 (+M4 on dual-core) / ThreadX AMP | DWT cycle counter | shared SRAM |
| S32K358 (bring-up) | bare CM7_0 / ThreadX AMP on CM7_0 and CM7_2 | STM_0 on the 16 MHz crystal (the DWT counts only while a J-Link is attached) | shared SRAM |
| AUTOSAR ECU | Os tasks + SchM schedule | GPT / Os counter | shared section |

A single-core target (the H735) runs the whole stack — COM, ISO-TP/UDS, E2E/SecOC,
the Loom and FBs — on one core; the cross-core IOC simply collapses to local cells.
The dual-core story (AMP, lock-free IOC across cores) needs a dual-core part (e.g. an
H755).

## The board layer

An example names its board in its Makefile and includes that board's `board.mk`:

```make
BOARD := s32k358frdm
include $(REPO)/boards/$(BOARD)/board.mk
```

`boards/<board>/board.mk` states everything the build needs to know about the chip
and the board, as make variables:

| variable | holds |
|---|---|
| `MCU` | the compiler's core and FPU flags (`-mfpu=fpv5-d16` on the H7s, `fpv5-sp-d16` on the S32K358: its FPU is single precision) |
| `CMSIS` | the include paths of the device headers and CMSIS core |
| `BOARD_DEFS` | the part's define (`-DSTM32H735xx`, `-DS32K358`), the clock it runs at |
| `MCU_EXCLUSIVES` | 1 where `LDREX`/`STREX` make a read-modify-write atomic between the threads and handlers of one core, 0 where the part does not support them. `BOARD_DEFS` (and `BOARD_DEFS_SAT`) carry it, and shared C picks its exchange by it (`boards/common/mcu_features.h`); a target that states neither does not compile |
| `MCU_MPU_REGIONS` | how many regions the core's memory protection unit has, 8 or 16 (a core with 16 can run its handlers [without privileges](memory-protection.md#the-call)), handed to `$(call mpu_defs,...)` (`boards/common/mpu.mk`) in `BOARD_DEFS`; a second core with its own count states `MCU_MPU_REGIONS_SAT` |
| `BOARD_SAT_CLOSED` | where the second core has a fence around it ([the H755's](memory-protection.md#the-helper-core), [the S32K358's](memory-protection.md#the-second-core-of-the-s32k358)): the file that names what the fence closes (`closed.txt`), for the check of its image's link |
| `BOARD_BSP_BARE`, `BOARD_LD_BARE` | the sources and linker script of a bare-metal image |
| `BOARD_BSP_THREADX`, `BOARD_LD_THREADX` | the same for a ThreadX image (the H7 boards) |
| `BOARD_CRASH` | the memory protection, the crash record and this chip's reset, in both lists above: `boards/common/mpu.c`, `boards/common/crash.c` with `boards/common/sys_reset.c` (SYSRESETREQ) or the board's own; `CRASH_ADDR` in `bootmap.h` is where the record lies, RAM that a reset, the boot manager and the startup code leave alone ([lifecycle.md](lifecycle.md#a-crash)) |
| `BOARD_WATCHDOG` | the hardware watchdog of a ThreadX board, in the images of a node whose [watchdog](watchdog.md) is on: the four functions at the end of `boards/common/watch.h`, which start it, feed it, and say whether the last reset was its and whether it is warning now. `boards/common/watchdog_iwdg.c` on the STM32H7s. Feeding must do at any distance from the last one, since the tick does it every millisecond, and the time must stand still while a debugger holds the core. A second core's image needs no file: its place is taken by `boards/common/watchdog_sat.c`, whose word the main core watches |
| `BOARD_INCS` | include paths, and `boards/common/board.h` forced into every translation unit |
| `CAN_DEFS`, `IO_DEFS` | which backends the board's drivers compile (the H7 boards) |
| `BOARD_APP_CALL` | the board's own way into application code and from a service to its pools, where it is not `boards/common/app_call.c`, which is Arm's |
| `BOARD_BOOT` | `none` on a board with no boot manager: a `[boot]` node is its application alone, which refuses the hand-over |

Beside it the board's own sources: `board.c` (clocks, the cycle counter, LEDs), the
linker scripts, `mpu_map.h` (what may be written and executed where:
[memory-protection.md](memory-protection.md#the-map); `tools/mpumap` holds it against the linker
scripts), and on a ThreadX board its Ethernet (`eth.c` and `eth.h`, whose functions `net/nx_driver_eth.c`
hands to NetX Duo), flash and cross-core files. A linker script defines
`__stack_start__`, the low end of the main stack, which the guard under it needs, and has the line
`INCLUDE app_mem.ld` between a `.bss_start` section that sets the startup's first zeroed address and
`.bss` ([memory-protection.md](memory-protection.md#application-memory)). The generator writes that file
in `gen/`, which the example's Makefile hands the linker with `-Lgen`; an image with no FB takes the
empty one in `boards/common/no_app/`.
`boards/common/` holds what every board shares: `startup.c` (the vector table and
`Reset_Handler` of a bare image, sized for each part's interrupts and checked against
its device header by `tools/vectab/vectab_test.v`), `board.h` and the ThreadX glue.

The S32K358 shows what a board unlike the H7s adds. Its boot ROM reads a boot header
at the base of flash before any core runs (`ivt.S`); its RAM has ECC, so `reset.S`
initialises it before any C runs, and `startup.c` puts that entry in the reset slot
when `BOARD_DEFS` defines `BOARD_RESET_ENTRY`; and it is flashed through a SEGGER
J-Link, so its `board.mk` also states `JLINK_DEVICE` and `JLINK_FLASH_RANGE`, which
`scripts/jlink.sh` takes. Its `board_now_us()` cannot use the DWT as the H7s do: J-Link
stops the DWT when a session ends, so the time base is the STM_0 timer.
[s32k358.md](s32k358.md) has the details.

### Device headers

The register headers are third-party, pinned in the root Makefile and fetched by
`make deps-cmsis` (which `make deps` runs). None is vendored.

| headers | from | licence | fetched by |
|---|---|---|---|
| STM32H7 device headers (`stm32h735xx.h` …) | [STMicroelectronics/cmsis_device_h7](https://github.com/STMicroelectronics/cmsis_device_h7), `CMSIS_DEVICE_H7_PIN` | Apache-2.0 | `deps-cmsis` |
| CMSIS core (`core_cm7.h`), every board | [STMicroelectronics/cmsis_core](https://github.com/STMicroelectronics/cmsis_core), `CMSIS_CORE_PIN` | Apache-2.0 | `deps-cmsis` |
| S32K358 register headers (`S32K358_*.h`, BaseNXP's `BasicTypes.h` and `PlatformTypes.h`) | [zephyrproject-rtos/hal_nxp](https://github.com/zephyrproject-rtos/hal_nxp) at `HAL_NXP_PIN` (76ba66a6), `s32/drivers/s32k3/BaseNXP` | BSD-3-Clause (each file's SPDX tag, and `LICENSE.BSD-3`) | `deps-s32k3`, which `deps-cmsis` runs |

The S32K358 headers are a snapshot of NXP's Real-Time Drivers (RTD) 3.0.0:
`@version 1.1`, `@date 2022-10-01`, added to hal_nxp by an NXP author in commit
79f18b0f ("Based on RTD 3.0.0"). RTD's own copies are under NXP's LA_OPT licence,
which allows object code only, so they are not used; hal_nxp's are the public
BSD-3-Clause source of the same files. They are fetched sparse: the S32K358 headers,
the two type headers `S32K358_COMMON.h` includes, the licence and `s32/README`, about
4 MB. Which revision of the S32K3 reference manual the snapshot follows is not stated,
so a register a change uses is checked against the manual.

## What a new port actually costs

1. `boards/<board>/` — `board.mk`, the startup and clocks, `mpu_map.h`, a linker script (and the
   part's interrupt count in `boards/common/startup.c`).
   A two-core part also states where its shared window is (`xcore.h`, which includes the one map,
   `boards/common/xcore_map.h`) and, where it can interrupt one core from
   the other, `BOARD_DOORBELL` ([xcore.md](xcore.md) "The doorbell"). `BOARD_SAT_CAN = 1` says its
   second core may drive a CAN controller: the owner routes its interrupt to that core
   (`LOOM_SAT_CANS` says which controllers), and the board's CAN Rx glue compiles for it ([multi-image.md](multi-image.md) "A bus on the second core").
   `BOARD_CORE_PROTECTION = 1` says that the chip can hold its cores and DMA apart, which a node's `[target]
   core_protection` turns off ([memory-protection.md](memory-protection.md) "Outside the cores").
2. `driver/can/can_<backend>.c` — implement the eight `blob_can_*` functions.
3. `osal/osal_<backend>.c` — cores, `now_us`, the shared IOC region.
4. `main.v` — the platform init (HAL/CubeMX or `Can_Init`/`CanIf_Init`) + `gen.run`.

No framework, no codegen, no FB changes. Build with the matching `-cflags -D…` and
the target SDK on the include path.
