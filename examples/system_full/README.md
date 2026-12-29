# `examples/system_full` — the reference system (3 ECUs + a CM4 satellite; CAN + Ethernet)

`system_full` is **the one reference system** for the blobly stack: a multi-node automotive system meant to exercise *every* shipped feature on real silicon, so the ~45 single-feature one-off examples can be retired. Every built node is a real **ThreadX** image composed from a single [`system.toml`](system.toml), and the exceptions are deliberate: the `tester_node` and the `chassis_node` are **declaration-only** nodes (nothing is built; blobly_net stands in for them), and so is `mp257_node`, the car's connected unit, which is a Linux box of its own (blobly_gw) declared for its address on `eth_net` and for its CAN side on `can_net` — an NM node there, and the sender of the remote services' request.

It runs on **three boards** across **two CAN buses + Ethernet**:

- **`h735_node`** (STM32H735G-DK) — the **gateway**, routing signals `can_net` ↔ `canfd_net`; also a member of the `eth_net` SOME/IP segment (its `GwStatus` event) and its diagnostic server over **DoIP**, at `192.168.77.50` — declared in `system.toml`, not in the node — with a **CAN shell** on `can_net`.
- **`h755_node`** (NUCLEO-H755ZI-Q) — **dual-core** powertrain: a CM7 control loop + a **CM4 satellite** (`h755_node_m4`), with **NvM** persistence, cross-core **bulk** transfer into a **service thread**, cross-core **CpuLoad**, a **two-core trace**, and a **CAN shell**.
- **`h723_node`** (NUCLEO-H723ZG) — the front zone ECU: a node-local FB pipeline **and physical GPIO**.

---

## Features exercised (the consolidation goal)

| Feature | Node(s) | Silicon status |
|---|---|---|
| 2-bus CAN gateway routing (raw copy + id remap) | `h735_node` | ✅ on-silicon |
| **Mixed classic↔CAN-FD backbone**: canfd_net is CAN-FD (500k/2M), gateway forwards classic⇄FD | `h735_node` (H735 FDCAN2) + `h723_node` | ⏳ builds; **bench-pending** (PLL2 80 MHz FDCAN kernel + FD timing, #266) |
| NvM persistence (`DriveMode` survives resets, and `DynKept`, written on the CM4 and journalled by the CM7) | `h755_node` + `h755_node_m4` | ✅ |
| Cross-core **bulk** + **CpuLoad** (AMP, CM7↔CM4) | `h755_node` + `h755_node_m4` | ✅ (bulkperf ~28 MB/s over CAN, before the service took the blocks) |
| **Service thread** ([docs/service-threads.md](../../docs/service-threads.md)): `ModelDetail`, on a thread of its own below every FB, takes the model-detail blocks the CM4 fills in the shared window and checks each one; the doorbell interrupt wakes it, and `bulkperf` counts what it gets through | `h755_node` + `h755_node_m4` | ✅ on silicon (`nodes/h755_node/bench_test.sh --flash`, 2026-12-27) and on the PC (`nodes/h755_node/test/test_blocks.py`) |
| Cross-core **signals both ways**: the CM4's `TorqueEstimate` up into the CM7 loop; down to the CM4 a protected `DynCmd` (checked by the CM7 comm thread, with its receive status), `HostLedLevel` (read on both cores) and `PtState` (a CM7 FB output), reported back as `DynEcho` / `DynLed` / `DynPt` | `h755_node` + `h755_node_m4` | ✅ bench 2026-11-06: `test/xcore_h755_node.lua` 14/14 on the H755 (both banks flashed from one build), the parameter, the CM4's persisted `DynKept`, its fault and its live DID among them |
| Two-core **trace** (thread/ISR/FB, one timeline) | `h755_node` | ✅ |
| CAN **shell** (`bulkperf`, `ps`, `bmc`, `watch`; can_net 0x7F0 in / 0x7F1 out / 0x7F2 fc) | `h755_node` | ✅ bench 2026-12-27: `nodes/h755_node/test/test_shell.py` (help, ps, watch, bulkperf over the CANsub) |
| CAN **shell** on the gateway (`ps`, `bmc`, `stat`, `nm`, `uptime`, `watch`; can_net 0x7F4 in / 0x7F5 out / 0x7F6 fc) | `h735_node` | ✅ bench 2026-12-27: `test/shell_h735_node.lua` (help, uptime, nm, ps, watch over the CANsub) |
| **Vehicle power mode** ([docs/vehicle-power.md](../../docs/vehicle-power.md)): the power master decides it from the bench stand-in `PowerInput` (0x113, sent by a test) and sends it, with the reasons held, as `PowerMode` on can_net and `PowerModeE` on canfd_net; the master and the nodes request their networks by it (the master each network by the mode, the after-run only those awake; h755_node can_net while charging; mp257_node's NM request the remote reason, read through `NmHeard`; a diagnostic session at h735_node the diagnostics reason, through `DiagEngaged`); `PowerStatus` on eth_net (0x8021, to a multicast group that the tester joins) reports the mode, the reasons, the master's demand, the nodes requesting each network and the newest wake record; the master keeps its last four wakes, their source and active waker, at DID 0x0110, and names the nodes still requesting a network it released past the sleep bound at DIDs 0x0111 and 0x0112 | `h735_node` (+ `h755_node`, `h723_node`) | ✅ bench 2026-12-15: `test/power_modes.lua` (the daily cycle, the after-run, the charge plug, mp257_node's request as a stand-in NM frame, a DoIP session at h735_node, read off can_net; who keeps each network awake, read off NM; PowerStatus with its last wake, read off eth_net; the workshop node named for keeping both networks, read over DoIP; the master halted in Ignition, both networks asleep by NM, and reset, back in Ignition) |
| **The system on the gateway's screen** ([docs/display.md](../../docs/display.md)): the screen reads `PowerMode` (`[display] reads`) and each NM network (`[display] nm`) through cells of its own. Its System tab shows the mode with a Start and a Stop button (`[display] writes` PowerButton, which the power master turns into an unlock and a start press, or a start press and a lock) and, per network, its state and the nodes requesting it, or how long it has been silent and any frame still heard on it; it announces "All systems ready" when the car is in Ignition and every node it needs requests its network, and "Systems offline" when both networks have gone quiet after use, each also spoken on the board's green audio jack | `h735_node` | ✅ bench 2026-12-12: `PowerMode` on the screen (framebuffer over SWD) and the phrases on the jack. The System tab and its buttons are rendered on the host; their bench run is pending |
| **Load FBs**: 20 FBs on the CM7 and 10 on the CM4 pass a hop count from `HostLedLevel` along a chain that stays on one core, goes down to the CM4 twice and comes back up three times, and leaves on five frames (`LoadOutA..E`, 0x140–0x144) — signals flowing for the per-core load `ps` prints | `h755_node` + `h755_node_m4` | ✅ (`test/load_fbs.lua`; busy CM7 10.3 %, CM4 15.2 % with its ART cache on, 46.3 % off) |
| Network Management (coordinated sleep/wake + NvM flush) | `can_net` bus | ✅ |
| Node-local FB→FB signalling (intra-thread cell) | `h723_node` | ✅ |
| Physical **IO** (GPIO: button → signal, signal → LED) | `h723_node` | ⚙️ config-proven on silicon (re-flash after the #247 pool fix to see the LED) |
| Physical **PWM** (cross-node `LedLevel` → LD3 intensity, 0.5 Hz breathing) | `h755_node` → `h723_node` | ✅ on-silicon (TIM12 at 1 kHz, CCR1 sweeping 0..49999 over SWD, LD3 fades) |
| Analog **input** and a 20 kHz **PWM** (`Pot` on PA3, the count as live DID `0xF1A3`; `FanDuty` on PE9, the `LedLevel` triangle), checked on the ADC's, the DMA's and the timer's registers with nothing wired | `h755_node` | ✅ on silicon (`nodes/h755_node/io_regs_bench.sh`, run by `bench_test.sh`, 2026-12-27) |
| **Tester as a node**: `tester_node` (declaration only) produces `HostLedLevel` → `h755_node`'s LD3 as PWM; blobly_net restbus-simulates it | `tester_node` → `h755_node` | ✅ on-silicon via the CANsub (`simulation: tester_node`, H755 TIM12 CCR1 follows the sine) |
| **Receive checks on a target** (R5): `chassis_node` (declaration only) sends a protected `SafetyCmd` — E2E Profile 1 + a 300 ms sender-loss timeout from `canfd_net.dbc` — and `h723_node`'s comm thread checks it; its FB sees the value with its `RxStatus` and lost count (echoed on `SafetyView`), three signal-status faults raise DTCs with no FB code, and 0x28 rx off records nothing | `chassis_node` → `h723_node` | ⏳ builds; **bench-pending** (`test/rx_faults_h723_node.lua`, `test/rx_faults.blobnet`) |
| **DoIP** (the UDS server over TCP/UDP 13400, one session with CAN) | `h735_node` | ✅ on-silicon (#338, hand-authored `[doip]`); declared in `system.toml` since rung 6 — ⏳ bench re-run pending |
| **DoIP entity transport** (routing-activation policy — the bench tester alone, `testers = [0x0E00]` — alive check, entity status, power mode, inactivity timers; docs/net.md) | `h735_node` | ⏳ builds; bench: `test/doip_entity.py` |
| A **gateway on the SOME/IP segment** (`GwStatus` to the bench, beside its CAN routes; one NetX for SOME/IP + DoIP) | `h735_node` | ⏳ builds; **bench-pending** |

---

## Nodes

| Node | Hardware | Role | Bus | In `system.toml`? |
|---|---|---|---|---|
| `h735_node` | STM32H735G-DK | Gateway: routes 5 signals `can_net` ↔ `canfd_net`; publishes `GwStatus` on `eth_net`; DoIP entity `0x07A0` at `192.168.77.50`; CAN shell | `can_net` (can0/FDCAN1), `canfd_net` (can1/FDCAN2), `eth_net` (Ethernet) | ✅ |
| `h755_node` | NUCLEO-H755ZI-Q (CM7) | Powertrain + persistence + AMP owner; NvM, bulk, trace, shell | `can_net` (can0) | ✅ |
| `h755_node_m4` | …the H755's **CM4** | `h755_node`'s co-processor **satellite** (bulk producer + CpuLoad; `DynamicsModel` reads `DynCmd`, `HostLedLevel`, `PtState` and the `DynLedCap` parameter from the CM7 and writes `TorqueEstimate`, `DynEcho`, `DynLed`, `DynPt`, and the persisted `DynKept` with its echo `DynKeptOut`, and tests the `DynCmdRejected` fault); a `[[partition]] image=`, flashed to flash **bank 2** (`0x08100000`) | — (built by `h755_node`'s gen) | — (a satellite, not a node) |
| `h723_node` | NUCLEO-H723ZG | Front zone: sensor→limiter FB pipeline + **physical GPIO + PWM**; checks `chassis_node`'s protected `SafetyCmd` (R5) | `canfd_net` (can1) | ✅ |
| `chassis_node` | — (nothing built) | **Declaration-only**: an absent canfd_net ECU — produces the E2E-protected `SafetyCmd` for `h723_node` and reads back `SafetyView`; blobly_net restbus-simulates it and breaks it on purpose (`test/rx_faults.blobnet`) | `canfd_net` (can1) | ✅ |
| `tester_node` | — (nothing built) | **Declaration-only**: the bench tool as ONE node on BOTH buses — produces `HostLedLevel` on CAN, and receives h735_node's `GwStatus` and `PowerStatus` at `192.168.77.190`; blobly_net restbus-simulates it | `can_net` (can0), `eth_net` (Ethernet) | ✅ |
| `mp257_node` | STM32MP257F-DK (Linux; built in blobly_gw, not here) | **Declaration-only**: the car's connected unit (software update; remote services planned in blobly_gw's PLAN.md) — a DoIP tester to `h735_node` and an HTTP client of its backend, at `192.168.77.52`. A **plain IP host** on `eth_net` (`someip = false`): no port, no events, nothing lowered there; declared so its address is the system's (`MP257_NODE_ADDR` in `gen-net.env`, moved by `BLOB_NET_SUBNET`). On `can_net` an **NM node** (`nm = 0x14`, alive `0x514`) that sends `RemoteRequest` and reads `HeadlightState`; `built = false` is what lets a node built elsewhere hold an NM allocation, and its NM runs in blobly_gw | `can_net` (can0), `eth_net` (Ethernet) | ✅ |

---

## The Ethernet segment

The segment is a `[bus.eth_net]` whose carrier is a SERVICE (`kind = "someip"`, a `service` + `version` where a CAN bus has its `dbc`), and — because there is no DBC to own the layout — the **events are declared by the system too**, as `[[frame]]`s carrying id, signal set and tx mode. `tools/sysgen` lowers all of it. Two things are worth knowing:

- **A someip segment has no shared wire**, so the endpoint is the NODE's identity, not the bus's: each `[[node]]` carries its `endpoint`, and each member's `peer` is *derived* from the other end of the events it exchanges — which is what makes reciprocity checkable rather than asserted. `PowerStatusEvent` is the exception: it names a multicast `group`, so h735_node sends it once and any tool that joins the group sees it ([docs/someip.md](../../docs/someip.md#events-to-a-multicast-group)).
- **The far end is declared as a node** — and it is the *same* node as the CAN-side tester. `tester_node` sits on `can_net` **and** `eth_net`, at `192.168.77.190` there. That is what makes h735_node's events *received* by somebody under REQ-TOPO-001, instead of the model needing an "off-system" concept.

  It is a **leaf on both, not a gateway.** Nothing routes between CAN and SOME/IP — that needs a translating bridge and is refused until its own rung. `System.is_someip_leaf()` owns the generated shape.

One model rule bends for the carrier, deliberately: a cross-node signal on a CAN bus carries **exactly one** value field, because a DBC signal *is* a scalar. A SOME/IP event's payload is a **struct** — its fields packed in canonical order — so `PowerStatus` carrying seven is the ordinary case there, not an error.

A node on Ethernet alone, with the shell over SOME/IP and E2E on its events, is [`examples/h723_someip`](../h723_someip/); it was this system's `telem`.

`h735_node` publishes its own `GwStatus` (uptime, from its GwHealth FB) and `PowerStatus` there beside its CAN routes (ROADMAP rung 6), and its `endpoint` is also where its DoIP server answers (`doip = { logical = 0x07A0 }` on its `[[node]]`) — so `nodes/h735_node/ecu.toml` authors none of its network. What is still a follow-up is the *deeper* half of #245: a signal crossing **eth↔CAN** needs a SOME/IP⇄CAN translating path on `h735_node`. Nothing crosses today — a route touching `eth_net` is refused — so that remains its own rung.

### The tester is a node

Every real system has a tester on the bus, so `system_full` declares one: `tester_node` (`nodes/tester_node/ecu.toml` — a **declaration only**: one FB writing each signal it produces — `HostLedLevel`, `DynCmd`, `PowerInput` — so the model's single-writer rule has its producer). Nothing is built for it: **blobly_net restbus-simulates it** (`simulation: tester_node` in the `.blobnet`, keyed on the DBC transmitter name — blobly_net reads `can_net.dbc`, never the node) exactly as it would any absent ECU. The model knows only that it is built elsewhere (`built = false`, as for `chassis_node` and `mp257_node`) — no off-system concept: single-writer and reachability hold as for any node. It carries no `nm`: a tester is not an NM node.

*(The same is true of `h755_node_m4`: it's a CM4 **satellite image**, a `[[partition]] image=` inside `h755_node`'s own config, not a system-level node — so it isn't in `system.toml` either.)*

---

## Cross-node signals & gateway routes (the CAN system)

All five routes are **layout-identical** (same signal position/scale/DLC on both buses), so the gateway forwards each as a raw payload copy with an id remap — no decode/re-encode on target.

| Signal | Producer | Route (via `h735_node`) | Consumer | Frame ids | Rate |
|---|---|---|---|---|---|
| `VehicleSpeed` | `h755_node` (can_net) | `can_net` → `canfd_net` | `h723_node` | `0x120` → `0x130` | 100 ms |
| `HeadlightCmd` | `h755_node` (can_net) | `can_net` → `canfd_net` | `h723_node` | `0x123` → `0x131` | 100 ms |
| `LedLevel` | `h755_node` (can_net) | `can_net` → `canfd_net` | `h723_node` | `0x126` → `0x133` | 100 ms |
| `HostLedLevel` | `tester_node` (can_net; blobly_net on the bench) | — (consumed on `can_net`) | `h755_node` | `0x127` | 100 ms |
| `DynCmd` | `tester_node` (can_net; `test/xcore_h755_node.lua` on the bench), E2E Profile 1 (Data ID 0x56, 300 ms timeout) | — (consumed on `can_net`) | `h755_node` (its CM4, handed down by the CM7 with its receive status) | `0x124` | on demand (no cycle) |
| `DynEcho` | `h755_node` (its CM4: `DynCmd` sent back while its status is ok, else `0xFFFFFF00` \| status) | — (consumed on `can_net`) | `tester_node` | `0x129` | 100 ms |
| `DynPt` | `h755_node` (its CM4: the CM7's `PtState.seq`, `0xFFFFFFFF` if its lanes tore) | — (consumed on `can_net`) | `tester_node` | `0x12A` | 100 ms |
| `DynLed` | `h755_node` (its CM4: `HostLedLevel` as the CM4 sees it, held to the `DynLedCap` parameter) | — (consumed on `can_net`) | `tester_node` | `0x12B` | 100 ms |
| `DynKeptOut` | `h755_node` (its CM4: the persisted `DynKept`, set by a `DynCmd` in `0xFE000000..0xFEFFFFFF`) | — (consumed on `can_net`) | `tester_node` | `0x12C` | 100 ms |
| `SteeringAngle` | `h723_node` (canfd_net) | `canfd_net` → `can_net` | `h755_node` | `0x132` → `0x125` | 50 ms |
| `RemoteRequest` | `mp257_node` (can_net; blobly_gw on the car) — a token: 0 none, a new nonzero value a new request ("find my car") | — (consumed on `can_net`) | `h755_node` (declared; not acted on yet) | `0x121` | 100 ms |
| `HeadlightState` | `h723_node` (canfd_net) — the headlamp as it drives LD1: 1 lit, 0 dark | `canfd_net` → `can_net` | `mp257_node` | `0x135` → `0x136` | 100 ms |
| `SafetyCmd` | `chassis_node` (canfd_net; blobly_net on the bench) | — (consumed on `canfd_net`) | `h723_node` | `0x128`, E2E Profile 1 | 50 ms |
| `SafetyView` | `h723_node` (canfd_net) | — (consumed on `canfd_net`) | `chassis_node` | `0x134` | 100 ms |

These cross h755_node's two cores rather than the gateway, each CM7 → CM4 shape once (owner → satellite channels in the owner-written SRAM4 window, [docs/xcore.md](../../docs/xcore.md)). The CM7 comm thread checks `DynCmd` (E2E and its deadline) and hands the CM4 the value with its receive status, so the CM4's `DynEcho` shows a stopped sender (`0xFFFFFF02`) and a corrupt frame (`0xFFFFFF03`) as well as the command. `HostLedLevel` is decoded once for PowertrainCtrl (LD3) and the CM4, which sends it back as `DynLed`, held to `DynLedCap` — a parameter (DID `0x0130`) the CM7's journal keeps and its one publish point hands down at the restore and on every 0x2E. `PtState` — `{ seq, inv }`, the CM7 tick and its complement, a node-internal signal not in `system.toml` — comes back as `DynPt`, so a read mixing two publishes shows on the wire. `DynKept` is a persisted signal the CM4 writes: a `DynCmd` in `0xFE000000..0xFEFFFFFF` sets it to the low 24 bits, the CM7's journal keeps it from the CM4's up channel and restores it down a channel before the CM4 starts, and the CM4 reports it as `DynKeptOut` — which the CM7 also serves as live DID `0xF1A2`, read from the CM4's up channel. `DynCmdRejected` (DTC `U1101-00`) is a fault the CM4 tests: a `DynCmd` in `0xFD000000..0xFDFFFFFF` fails it, the CM4 debounces it, and the CM7's fault memory keeps it (0x19 / 0x14 / 0x85), freezing `0xF1A2` at the first failure. `DynCmdFrame` has no `GenMsgCycleTime`, so the watch project's tester simulation never sends it.

This closes a **bidirectional** loop through the H735: `h755_node` switches its headlights on `h723_node`'s routed steering (`headlight_cmd = steering > 90`), and `h723_node` clamps its steering by the `VehicleSpeed` it receives from `h755_node`. Every cross-bus hop goes through the gateway's forwarder.

### Node-local signalling + physical IO (inside `h723_node`)

`h723_node` runs a **two-FB pipeline on one thread**: `SteerSensor` sweeps a raw angle onto a **node-local** signal `RawSteer` (`from == to` ⇒ an intra-thread cell, never on a bus, **not** in `system.toml`), and `SteerLimiter` reads it, clamps it by the received `VehicleSpeed`, and emits `SteeringAngle`.

`SteerLimiter` also drives **physical IO** (`docs/io.md`), tying the cross-node signals to real pins on the NUCLEO-H723ZG:

- h755_node's **`HeadlightCmd`** (can_net → gateway → here) lights **LD1 (PB0)** — a cross-node command reaching a physical pin;
- h755_node's **`LedLevel`** (same path) — a 0.5 Hz triangle `PowertrainCtrl` breathes out (0..1000 permille) — is the duty of an **`[[io.pwm]]` point on LD3 (PB14, TIM12_CH1, 1 kHz)**, so the red LED visibly fades in and out. The DK's own LEDs (PC2/PC3) have no timer AF, which is why the fade lands on the Nucleo, not the gateway;
- the **user button (PC13)** forces a hard `SteeringAngle`, which rides back canfd_net → gateway → can_net — a physical input driving a cross-node signal.

The `[[io.gpio]]` / `[[io.pwm]]` points bind to `[[signal]]`s with `from/to = "io"`; the boards layer (`boards/h723`, generic `driver/io/io_stm32.c`) owns the pins — adding an IO point is config, not code.

---

## Build

```sh
cd examples/system_full

make syscheck   # validate cross-node invariants, single-writer rules, identity, routing (CAN model)
make gen        # dissolve system.toml into per-node gen-<node>.toml
make nodes      # cross-build ALL node images + the CM4 satellite, one job per core (needs arm-none-eabi + `make -C ../.. deps`)
```

`make nodes` builds every `NODES` image **and** the `h755_node_m4` satellite (after `h755_node`, whose gen emits it):

| Image | Board | What it is |
|---|---|---|
| `nodes/h735_node/build/h735_node.bin` | `boards/h735dk` (H735 M7) | 2-bus gateway |
| `nodes/h755_node/build/h755_node.bin` | `boards/h755zi` (H755 CM7) | powertrain + NvM + bulk + trace + shell |
| `nodes/h755_node_m4/build/h755_node_m4.bin` | `boards/h755zi` (H755 **CM4**) | the satellite (bulk producer + CpuLoad), flashed to bank 2 (`0x08100000`) |
| `nodes/h723_node/build/h723_node.bin` | `boards/h723` (H723ZG) | front-zone FBs + physical IO (GPIO + PWM) |

The CAN nodes link the generated comm thread against the shared `boards/common/comm_glue.c` — the one glue for every shape (one thread or several, one bus or a gateway's, io or none) — and the board's CAN Rx glue (`boards/common/comm_glue_fdcan.c`), both listed by `gen/loom_build.mk` (`LOOM_GLUE_SRCS`); the network a node links — the board's eth driver, the NetX driver, the shared bring-up `driver/eth/netx_up.c` and the SOME/IP (`eth_netx.c`) and/or DoIP (`doip_netx.c`) seams its config asks for — is generated into `gen/loom_build.mk` (`LOOM_NET_SRCS`), plus the cells its signals cross threads in, `boards/common/ioc_pool.c` and `iocb.c`, sized by `gen/ioc_cells.h`. All pass the `_vinit`-trap lint.

### The gateway on target

`h735_node`'s comm thread owns both FDCAN buses — it opens `can0` (FDCAN1 = can_net) and `can1` (FDCAN2 = canfd_net), arms each instance's Rx interrupt into one wake semaphore, and forwards the 5 resolved routes as a **raw payload copy + id remap**. This works because every route is *layout-identical*; a route whose layouts differ is rejected at gen time (host-only). The forwarded-frame count is the exported `g_fwd_count`, SWD-observable at the bench. Both buses are on the DK's own transceivers: FDCAN1 on `PH13`/`PH14`, FDCAN2 on `PB6`/`PB5` (AF9), clear of the Ethernet RMII pins.

### Bench notes

- **Flash** a node: `make -C nodes/<node> flash SERIAL=<st-link sn>` — every node takes the SAME selector, so the wrong board can't be written by using the wrong variable name. ST-Link serials → boards are in the bench notes.
- **The Ethernet network**: h735_node, the connected unit (`mp257_node`) and the host running blobly_net (the `tester_node`) sit on the `eth_net` segment's `subnet`, **192.168.77.0/24** — hosts .50, .52 and .190. Give them a network of their own: a small router for the bench (its LAN at 192.168.77.1/24, its DHCP pool clear of .50/.52/.190) with the boards and the host's Ethernet port on its LAN ports, and the host's adapter at 192.168.77.190. To use another network, set `BLOB_NET_SUBNET=<network>/<prefix>` and rebuild + reflash h735_node; the bench scripts — blobly_gw's too, which read `MP257_NODE_ADDR` — follow through `gen-net.env`, the two `test/*.blobnet` projects are edited by hand ([docs/net.md](../../docs/net.md), "Moving the bench network").
- **Ethernet**: on WSL, the board's UDP events land on the **Windows** side (mirrored networking), so validate SOME/IP with a `powershell.exe` listener, not a WSL socket. `ping` works from WSL because ICMP is shared. A probe binds the tester's port 30491 and sends first, since the Windows firewall drops an unsolicited inbound datagram until the host has sent to that endpoint.
- **Watch the CAN traffic**: [`system_full.blobnet`](system_full.blobnet) is a [blobly_net](https://github.com/MartenH/blobly_net) monitor for this bench — it taps both buses (`can0` = can_net, `can1` = canfd_net) and decodes them with the DBCs, so you can see the gateway forward. Run it from the blobly_net repo:
  `BLOBLY_PROJECT=/path/to/blobly_emb/examples/system_full/system_full.blobnet ./scripts/run_gui.sh`.
- **Diagnostics (UDS)**: every CAN node serves UDS over ISO-TP on the ids `system.toml` allocates — h755_node 0x7B0/0x7B8 and h735_node 0x7A0/0x7A8 on can_net, h723_node 0x7C0/0x7C8 on canfd_net (ISO-TP in 64-byte CAN-FD frames on the CAN-FD bus, `[isotp] tx_dl = 64`; any frame length received), 0x7DF functional. `test/diag_h755_node.lua` runs against the watch project; `test/diag_nodes.lua` against [`test/diag_bench.blobnet`](test/diag_bench.blobnet), which transmits on canfd_net too. h755_node's live DID `0xF1A3` is the analog input on PA3 (0 to GND, about 4095 to 3V3); `0xF1A0` (VehicleSpeed) and `0xF1A2` (the CM4's DynKeptOut) carry a 0x2F **input/output control** (extended session, every parameter): a tester's value replaces what 0x120 / 0x12C carry where the CM7 comm thread encodes them, never inside an FB — `test/ioctl_h755_node.lua` (watch project) sets, freezes, resets and returns each, and sees control returned by a session change, S3 and an ECUReset.
- **Without the board**: `make -C nodes/h755_node linux` runs both of `h755_node`'s cores on the PC and the five suites written for it (`xcore_h755_node`, `diag_h755_node`, `ioctl_h755_node`, `load_fbs`, and `test_shell` in `nodes/h755_node/test`) against them, then `test_blocks` there, which follows the blocks between the cores in their memory — as CI does ([docs/threadx-linux-port.md](../../docs/threadx-linux-port.md#a-boards-node-and-its-bench-tests)).
- **Cross-core signals**: `test/xcore_h755_node.lua` (on `test/diag_bench.blobnet`, which simulates no tester) sends `DynCmd` (stamped, stopped, corrupted) and `HostLedLevel`, checks the CM4's `DynEcho`, `DynLed` and `DynPt`, codes `DynLedCap` and sees the CM4 apply it (at once, and through a reset), sets the CM4's persisted `DynKept` and sees it restored through a reset, reads it as live DID `0xF1A2`, fails the CM4's `DynCmdRejected` and reads it back confirmed with its snapshot, cleared (also while failing) and suppressed by 0x85, and resets the node to show the retained SRAM4 window does not bring old values back. Flash **both** H755 banks from one build first — the layout id gates every cross-core channel, so a mismatched pair shows as `DynPt` never advancing (the CM4's frames go out at their initial payload). After `st-flash --connect-under-reset`, clear the core-reset vector catch before an ECUReset test (the note in `diag_nodes.lua`), or 0x11 parks the node at its reset vector.
