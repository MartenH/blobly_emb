# How do I build, flash, and talk to the target?

The complete bench recipe for the two-core reference (`examples/system_full`'s `h755_node` on the
NUCLEO-H755ZI-Q), from a clean checkout to a running node behind its bootloader, plus the
blobly_net side (CLI tools and the GUI). The FRDM-A-S32K358 is
flashed differently, through a J-Link: section 4. Design docs:
[../bootloader.md](../bootloader.md), [../nvm.md](../nvm.md),
[../multi-image.md](../multi-image.md).

## 0. Prerequisites

**Tools** (one-time): the V compiler, `arm-none-eabi-gcc`, `stlink-tools`
(`st-flash`/`st-util`), `openocd`, `can-utils` (`candump`/`cansend`), and
`make -C <repo> deps` once for ThreadX + CMSIS (and hal_nxp's S32K358 headers). A node with a
display (`system_full`'s h735_node) also needs `make -C <repo> deps-lvgl` once. For the
S32K358 add SEGGER's J-Link software (`JLinkExe`, `JLinkGDBServerCLExe`; V10.10a on the
bench, the Linux `.deb` with its udev rule) and `gdb-multiarch`.

**Bench** (every session, WSL): attach the ST-LINK and the CAN adapter, then bring the
SocketCAN interface up:

```sh
usbipd.exe attach --wsl --busid 4-3     # ST-LINK (elevated `usbipd bind` once)
usbipd.exe attach --wsl --busid 2-9     # PCAN-USB Pro FD
sudo ip link set can0 up type can bitrate 500000
sudo ip link set can0 txqueuelen 1000   # default 10 drops ISO-TP bursts (flasher, dumps)
```

The PCAN box silk-screen is 1-indexed: the connector labelled **can1** is SocketCAN
**can0**. Wiring gotchas (transceiver STB, CANH/CANL, VIO) are in the board bring-up
notes; if the wire worked yesterday, suspect the pair first.

## 1. The everyday loop

```sh
cd examples/system_full/nodes/h755_node
make gen                     # ecucheck + loom2v (only after ecu.toml / app changes)
make                         # build/h755_node.bin, and its boot manager
make flash SERIAL=<sn>       # both of them over SWD, and a reset (section 2 has the layout)
candump can0                 # NM alive 0x512, VehicleSpeed 0x120, CpuLoad 0x7E2
                             # (the CM4's DynPt 0x12A only once the image below runs)
```

The CM4 satellite's image is generated into a directory of its own and flashed to bank 2 once
(rebuild and reflash it only when the config that feeds it changes; on a fresh or erased
board flash it FIRST, or the two-core checks stay dark):

```sh
make -C ../h755_node_m4 flash SERIAL=<sn>
```

A node with no `[boot]` table (`examples/h735_app`) owns the whole flash bank: its image is linked
at 0x08000000 and `make flash` writes that one image.

**NvM sectors** (bank-2 tail, 0x081C0000 + 0x081E0000): the journal mounts read-only, so
a board with unknown residue there should get the pair erased once. `st-flash erase`
with a range **mass-erases the whole chip** — don't; use OpenOCD for a targeted erase
(then reflash both images, order doesn't matter):

```sh
openocd -f interface/stlink.cfg -f target/stm32h7x.cfg \
  -c 'init; halt; flash erase_address 0x081C0000 0x40000; reset run; shutdown'
```

## 2. Behind the bootloader — the field layout

Boot manager at sector 0, app at APP_BASE 0x08020000 (64-byte header, vectors at
+0x400) — the board's `bootmap.h` says so, and nothing else does. A node that declares
**`[boot]`** in its `ecu.toml` (the `system_full` CAN nodes: h755_node, h735_node, h723_node) gets
everything from its own config, through `gen/loom_build.mk` → `boot/boot.mk`:

- its application **linked at the app slot** (`make` — no flag: the link follows `[boot]`);
- its **boot manager**, one program for every board and node (`boot/target/main.v`), built
  on the node's `[isotp]` ids, bus and frame format and its `[boot]` keys (`make boot`,
  part of `make`) — so a tester addresses the app and then its boot identically;
- both **image containers** (`make image SW_VERSION=<n>`): `build/<node>.img`, signed and
  unmarked (the boot verifies it and writes the mark LAST — the torn-transfer guarantee),
  and `build/<node>-factory.img`, pre-marked, for SWD only.

**First time (factory, over SWD):** `make flash` on such a node is `boot-flash` — the boot at
0x08000000, the factory image at APP_BASE, a reset:

```sh
make -C examples/system_full/nodes/h755_node flash SERIAL=<sn> SW_VERSION=1
make -C examples/system_full/nodes/h755_node_m4 flash SERIAL=<sn>   # H755 bank 2: the CM4 satellite
```

The boot manager owns only the CM7 app slot — **CAN field updates do not refresh the
CM4 image**; it rides bank 2 and is reflashed over SWD when its config changes.

**Single-bank boards (H723 h723_node, H735 h735_node):** the app slot is sectors 1..5 (640 KB) and the
NvM journal sectors 6 + 7 (0x080C0000 + 0x080E0000, `bootmap.h` NVM_*). A boot manager built for an
older map (the H735's app slot was sectors 1..7 before its journal existed) erases the journal on its
next download and accepts images over 640 KB: reflash the boot (`make flash`, which is `boot-flash`)
and erase the pair once, with OpenOCD as above:

```sh
openocd -f interface/stlink.cfg -c "adapter serial <sn>" -f target/stm32h7x.cfg \
  -c 'init; halt; flash erase_address 0x080C0000 0x40000; reset run; shutdown'
```

**Every time after (field, over CAN):** the application's diagnostic server hands over
itself — `0x10 03`, then `0x10 02` (behind 0x27 where its `"0x10 02"` row asks): it answers
`50 02`, writes the boot request cell and resets, and the boot opens the programming session
on the same ids. The flasher then drives the UDS session (0x29, erase, transfer, on-target
check, valid mark, reset). system_full's nodes hand over only while the car is parked: in
Comfort, Ignition or Driving the request is answered 0x22 ([../vehicle-power.md](../vehicle-power.md)):

```sh
# build the new image, then ONE Lua suite: 0x10 03 (+ 0x27 where the node's row asks) → 0x10 02 →
# blobly_net's flash.program over the handed-off connection → the new version's DID checked
BLOBLY_NET=../blobly_net VERSION=8 examples/system_full/test/boot_bench.sh h723_node
```

`boot_bench.sh` runs that for each node it is given, in ONE Lua suite
(`boot_handoff.lua`): the handoff, blobly_net's `flash.program` over the handed-off connection
(blobly_net #388), and the version check. A transfer cut anywhere leaves an image the boot
refuses (valid mark last) — the board sits in programming mode and a plain re-run of
`cmd/flash` recovers it ([../bootloader.md](../bootloader.md) bench log).

The bench must have ONE tester on the nodes' diagnostic ids: ISO-TP's normal addressing has no
room for two, and another tester's Single Frame aborts the multi-frame request an ECU is
receiving (ISO 15765-2) and puts its answer where the flasher awaits a Flow Control — `ISO-TP:
expected Flow Control, got 0x04` (emb#407: blobly_gw's `otad` reads F181/F190/F195 from every node
on can_net at each server poll; stop it for the bench). `boot_bench.sh` records the buses to
`examples/system_full/test/build/boot_bench.log` (`BOOT_RECORD`, empty for none) and its last test
fails, naming the frames, when anything but this run sent on a node's request id.

## 3. blobly_net — CLI and GUI

blobly_net is the tester side (an automotive bus tester, own repo). Everything speaks plain
SocketCAN, so it works against vcan0 sims and the real bench alike.

**GUI** — yes, it exists: a native Dear ImGui app.

```sh
cd ../blobly_net
scripts/setup_env.sh      # once: GLFW + FreeType etc.
BLOBLY_PROJECT=../blobly_emb/examples/system_full/system_full.blobnet scripts/run_gui.sh
```

A **project** (a `.blobnet` file) wires the panels for a target —
[`system_full.blobnet`](../../examples/system_full/system_full.blobnet) is the bench's: a monitor
of both buses, **Trace panel** (Record / Stop / Dump → the multi-core swimlane, needs the node's
`gen/trace-manifest.csv`, so build it first), **Shell panel** (`ps`, `stat`, `nm`, `bmc`,
`bulkperf`, ... with history — it handles the ISO-TP flow control a bare `cansend` doesn't), dashboards for
signals, and the Lua **Script panel**.

**CLI tools** (`cmd/`, run like `cmd/flash` above):

| tool | what |
|---|---|
| `cmd/flash` | the UDS flasher (section 2); the GUI's Flash panel runs the same session |
| `cmd/trace_dump` | arm/stop/stream a trace window, decoded with the manifest |
| `cmd/dbc_decode`, `cmd/signal_decode` | bus decoding against a DBC |
| `scripts/runtests.sh` | headless Lua test runner (CI) |

**Shell from the raw CLI** (no GUI): single frame in, ISO-TP out — but nearly every
response is multi-frame, and a multi-frame response needs a flow control on the `fc`
id. Start the receiver first, then send:

```sh
isotprecv -s 0x7F2 -d 0x7F1 can0 &     # answers the FF with the flow control
cansend can0 7F0#7073                  # "ps"
```

A bare `cansend` without the receiver wastes that response: the shell waits for the
flow control, times out after ~1 s (ISO-TP N_Bs), and recovers — retry with the
receiver running. The GUI shell panel does all of this for you.

## 4. The FRDM-A-S32K358 — J-Link, not st-flash

The S32K358 board is flashed, read and debugged only through `scripts/jlink.sh`, over a
SEGGER J-Link on J9 with **JP11 removed**. Its images are `examples/s32k358_can` (the
bring-up with FlexCAN0 answering a tester on J15, and FlexCAN1 and 2 in loopback) and `examples/s32k358_threadx` (the generated ThreadX
node on both cores; its `make flash` writes `examples/s32k358_cm7_2_app`, CM7_2's image, too). The board page, [../s32k358.md](../s32k358.md), has the
wiring, what a connect does to the chip, every refusal and why, and how to restore the
factory image.

**Bench** (every session, WSL): attach the J-Link with `--auto-attach` and leave it running
(a J-Link firmware update re-enumerates the probe), and name it:

```sh
usbipd.exe attach --wsl --busid <id> --auto-attach   # elevated `usbipd bind` once
export BLOB_S32K358_SERIAL=<S/N>                     # as JLinkExe prints it
```

**Build, flash, read:**

```sh
cd examples/s32k358_can               # or examples/s32k358_threadx
make                                   # build/app.elf
make flash                             # jlink.sh flash: checks, LoadFile, IVT read back, reset
../../scripts/jlink.sh read build/app.elf g_blink    # attaches: no halt, no RAM written
../../scripts/jlink.sh mem 0x4028C000                # 32-bit words, here MC_RGM DES
```

`jlink.sh` loads only an ELF whose every segment lies inside code-flash block 0
(0x00400000-0x005FFFFF), and refuses anything else before the probe is touched: UTEST at
0x1B000000 is one-time programmable and J-Link can program it. It has no erase command.

**Debug:** `make gdbserver` (CM7_0 on localhost:2331), then `make gdb` in another shell,
which attaches `gdb-multiarch` without a `load` — a load from GDB would write flash around
jlink.sh's checks.

**On-target test:** `BLOB_S32K358_SERIAL=<S/N> ./bench_test.sh --flash` in either;
without the serial, or with that J-Link not on USB, it skips. The bus checks run through
blobly_net with J15 wired to an adapter, named by `BLOB_S32K358_CAN`: `test/can_bench.sh` in
s32k358_can, `test/bus_bench.sh` in s32k358_threadx (each README says what they need).

## Debugging the target

- **Use OpenOCD** for anything forensic: `openocd -f interface/stlink.cfg -f
  target/stm32h7x.cfg`, then `gdb-multiarch build/*.elf -ex 'target extended-remote
  :3333'`. Its reset semantics are trustworthy and detach resumes cleanly.
- **st-util resets the target on connect** — every attach shows you a seconds-old fresh
  boot, which silently invalidates post-mortems (`--no-reset` attaches live, but detach
  can leave the core halted). Fine for quick pokes, not for forensics.
- A board that ACKs frames but sends nothing may be HardFault-parked — the FDCAN ACKs
  autonomously. Check the PC before blaming the wire.
