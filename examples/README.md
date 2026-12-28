# Examples

Each example is a **freestanding app** in its own folder. Build it from inside:

```sh
cd examples/overspeed
make all          # generate from config + compile -> bin/app
make run          # build + run on vcan0
```

…or from the repo root: `make example NAME=overspeed` (delegates to the above),
`make list` to list them.

## Integration testing (blobly_net)

An example can be driven and asserted on the bus by
[blobly_net](https://github.com/MartenH/blobly_net), by its **Python package** with pytest or its
**headless Lua runner** — it knows the same DBC, so it encodes/sends stimulus signals and checks responses:

```sh
make vcan                                   # bring up vcan0..vcan7
make deps-blobly-net                        # blobly_net, for the Lua suites (or BLOBLY_NET=<checkout>)
make deps-blobly-py                         # the Python package and pytest, for test/test_*.py
cd examples/overspeed
make test                                    # build + run the app + drive/assert
```

(A multi-bus example uses one vcan per bus: `gateway` uses `vcan0`, `vcan1` and
`vcan2`. Its `main.v` opens a channel per bus and calls `gen.run(c0, c1, c2)`.)

`make test` runs the built app on `vcan0` (the app *is* the ECU — the blobly_net
project has no simulation) and every suite in `test/` against it; it exits
non-zero if any assertion fails. Each example provides `test/vcan.yml` (the
blobly_net project pointing at `vcan0` + `bus.dbc`) and its suites.

**New suites are in Python** ([../docs/testing.md](../docs/testing.md)): `test/test_<what>.py`, with
[`overspeed/test`](overspeed/test/)'s `pytest.ini` and `conftest.py`, whose `node` fixture starts the app for each
test. blobly_net's [scripting_python.md](https://github.com/MartenH/blobly_net/blob/main/docs/scripting_python.md)
is the reference. To run them alone, from the example's folder:
`../../third_party/blobly-py/bin/python -m pytest test`. E.g.:

```python
def test_the_lamp(node, can1):
    can1.expect(can1.messages.LampFrame)             # the node is up
    can1.messages.Powertrain.send(EngineSpeed=5000)  # DBC-encode + send
    can1.expect_signal("LampFrame", "WarnLamp", 1, timeout_ms=200)
```

**The Lua suites**, `test/<name>.lua`, share one app. A script that
needs blobly_net to SIMULATE a peer declares its own project in its leading comment
(`-- @project netsim.blobnet`) and runs against that one, in a run of its own — never put a
simulated peer into `vcan.yml`, which the other scripts assume is silent (overspeed's
`net_faults.lua` is the example). E.g.:

```lua
bus.send_message("CAN1", "Powertrain", { VehicleSpeed = 150 })  -- DBC-encode + send
-- ... then assert the lamp frame (0x110) goes ON
```

Note: blobly_net is classic-CAN, so these examples use classic CAN
(`[bus] fd = false`); the driver picks classic vs CAN-FD from that flag.

The only thing an example needs from the main repo is the path back to it
(`REPO`, default `../..`): the generators in `tools/`, and the shared framework
(`osal`/`loom`/`driver`) found via V's `-path`.

## Available

| Example | What it shows |
|---------|---------------|
| [`minimal`](minimal/) | one FB, **FB ↔ COM** only (bus in → SpeedMonitor → bus out) |
| [`service`](service/) | what runs **when data arrives**: **queued signals** (`queue = N`) and the handlers that run on them (`on = "Command"`), CAN → FB → FB on another core, every event in order, the lost ones counted; a **`[[service]]`** on a thread of its own, for work longer than a period; and a **`[[bulk]]` pool** carrying 1 KB blocks from one service to another |
| [`io`](io/) | **FB ↔ IO** only, no bus: `[[io.gpio]]` button in → ButtonLamp → LED out, `[[io.adc]]` in → Dimmer → `[[io.pwm]]` and LED out; host pins are `io/<name>` files, poked with `tools/ioset` |
| [`overspeed`](overspeed/) | 4 FBs on 2 cores, **every** signal path (FB↔COM, same-core local cell, cross-core IOC) **+ diagnostics** (ISO-TP + UDS: per-PDU TX modes, RX deadline, DIDs incl. a live signal) |
| [`uds_auth`](uds_auth/) | the minimal node whose diagnostic server unlocks with **0x29 Authentication** (ACR, Ed25519, `access = "authentication"`) instead of 0x27; its vcan suite uses blobly_net's `diag:authenticate` |
| [`gateway`](gateway/) | **three CAN channels** and every kind of `[[route]]`: frames forwarded raw (11-bit and 29-bit ids), signals decoded and re-encoded into another frame, E2E and SecOC on either side, and a bus on another core; plus an FB from `can0` to `can1` |
| [`system_fw`](system_fw/) | a **system** of three nodes on two buses, from one `system.toml`: the generated gateway carries one signal and one frame across and keeps the rest out; the gateway node runs on vcan |
| [`trace_demo`](trace_demo/) | the **trace** on one core: the overrun trigger freezes the ring, dumped over ISO-TP and drawn by blobly_net |
| [`scale`](scale/) | **load benchmark** through the real stack: 4 cores, 8 CAN buses, **200 FBs** — config + FB handlers are themselves generated (`tools/scale_gen`). `make all`, then `make bench-scale` for per-core CPU + RAM. |

### On hardware (bare-metal targets)

These build with `arm-none-eabi-gcc` (`make -C ../.. deps` for CMSIS and, for the
S32K358, hal_nxp's headers) and flash to a real board — register-level drivers, no HAL,
no RTOS. They transpile V `-freestanding` and enter `blob_entry()` from a minimal
`startup.c` (`h735_extmem` is C alone). The STM32H7 images flash with st-flash; the S32K358 images only through
`scripts/jlink.sh` and a SEGGER J-Link ([../docs/s32k358.md](../docs/s32k358.md)).

| Example | Board | What it shows |
|---------|-------|---------------|
| [`h735_app`](h735_app/) | STM32H735G-DK | **FBs + Loom + telemetry** on silicon: scheduled function blocks + per-core CPU load streamed as a CpuLoad frame (`0x7E0`), watchable live in blobly_net |
| [`h735_extmem`](h735_extmem/) | STM32H735G-DK | the board's external memories, in C: the 16 MB HyperRAM and the 64 MB octal NOR flash tested and timed, the result read over SWD |
| [`s32k358_can`](s32k358_can/) | FRDM-A-S32K358 | the CAN check image: the board bring-up (CM7_0 at 240 MHz, read over SWD while it runs) with FlexCAN0 echoing a tester on J15, so blobly_net can ask what the CAN driver promises, and FlexCAN1 and FlexCAN2 asked in loopback |
| [`s32k358_threadx`](s32k358_threadx/) | FRDM-A-S32K358 | the generated **ThreadX** node on both cores, this image the owner on CM7_0: the comm thread on FlexCAN0 woken by its Rx interrupt, a diagnostic server (0x10, 0x22, 0x3E, 0x11), the shell and the thread/interrupt trace, stamped by STM_0; it starts CM7_2, whose FBs' signals it sends on CAN, and each core checks what the other publishes; CM7_2 drives a CAN bus of its own, FlexCAN1, in loopback; a persisted signal journaled in the C40 data flash; checked over SWD, with FlexCAN's loopback for a bench with no bus |
| [`s32k358_cm7_2_app`](s32k358_cm7_2_app/) | FRDM-A-S32K358 | s32k358_threadx's **satellite** image, on CM7_2: the partition `sat` of that example's `ecu.toml`, generated into this directory (only `main.v` and the Makefile are its own); built and flashed with the owner |

### A ThreadX node on the PC

| Example | What it shows |
|---------|---------------|
| [`linux_two_core`](linux_two_core/) | a **ThreadX** node with two cores on Linux, each core a process with a kernel of its own ([../docs/threadx-linux-port.md](../docs/threadx-linux-port.md)): a 1 ms handler preempting a long computation, signals and queued events both ways between the cores, a CAN bus on each, a persisted count, the diagnostic server and the shell. `make run` on vcan0 and vcan1, `make test` with no CAN driver at all |
| [`linux_two_core_sat`](linux_two_core_sat/) | its **satellite** image, core 1's: the partition `sat` of that example's `ecu.toml`, built with the owner |
| [`linux_eth`](linux_eth/) | a **ThreadX** node with CAN and **Ethernet** on Linux, on two cores: the boards' NetX Duo over a TAP interface, SOME/IP events both ways for an FB on each core, to groups and of 1,400 bytes, and the diagnostic server on CAN and DoIP. `make tap` then `make run`: any program on the PC reaches it. `make test` needs neither, and tests it with Blobly Net from Python (`make deps-blobly-py`) |
| [`linux_eth_sat`](linux_eth_sat/) | its **satellite** image, core 1's: the partition `sat` of that example's `ecu.toml`, built with the owner |

## Layout — four clean buckets

```
examples/<name>/
  ecu.toml  bus.dbc     configuration   (the source of truth)
  app/   Function Blocks  hand-written (app)
  main.v entry: open CAN + gen.run   hand-written (platform, tiny)
  sig/   signal types     generated ┐ never edited
  ports/ In/Out structs   generated │  (sig from each [[signal]].fields;
  gen/   codec/tables/glue generated │   gen/loom_gen.v has the COM bus bridge)
         + COM bus bridge + run()    ┘
  Makefile               make all
```

Generated code never sits in a hand-written folder, and app never mixes with
platform. Imports are short (`import sig`, `import ports`, `import osal`) — V's
`-path` resolves the example's own modules and the shared framework.

## Adding an example

1. `cp -r examples/minimal examples/<name>` (then `rm -rf <name>/gen <name>/ports <name>/sig <name>/bin`).
2. Edit `ecu.toml` (each `[[signal]]` declares its `fields`, e.g.
   `fields = { kph = "u16", status = "RxStatus" }` on a received signal), then write your `app/` FBs and `main.v`.
3. `cd examples/<name> && make all`.

Imports are not coupled to the example name, so copying needs no rewrites.
Routing is derived from each signal's `from`/`to`, where an endpoint is a
**partition** or a **bus**:

- an endpoint names a `[bus.*]` → **external**: the generated COM bridge
  rx-decodes / tx-encodes it via the DBC (the signal must be in the DBC);
- both endpoints are partitions → **internal**: `from == to` → local cell
  (same-partition FB→FB), else an IOC channel.

So "internal vs external" is explicit in config, not inferred.
