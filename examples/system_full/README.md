# `examples/system_full` — the reference system (4 ECUs + a CM4 satellite; CAN + Ethernet)

`system_full` is **the one reference system** for the blobly stack: a multi-node automotive system meant to exercise *every* shipped feature on real silicon, so the ~45 single-feature one-off examples can be retired. Every built node is a real **ThreadX** image — the CAN nodes are composed from a single [`system.toml`](system.toml), the Ethernet node is a self-contained SOME/IP endpoint, and the exceptions are deliberate: the `tester` and the `chassis` are **declaration-only** nodes (nothing is built; blobly_net stands in for them), and so is `tcu`, the car's connected unit, which is a Linux box of its own (blobly_gw) declared for its address on `tel` and for its CAN side on `compute` — an NM node there, and the sender of the remote services' request.

It runs on **four boards** across **two CAN buses + Ethernet**:

- **`sysnode`** (STM32H735G-DK) — the **gateway**, routing signals `compute` ↔ `edge`; also a member of the `tel` SOME/IP segment (its `GwStatus` event) and its diagnostic server over **DoIP**, at `192.168.77.50` — declared in `system.toml`, not in the node — with a **CAN shell** on `compute`.
- **`domain`** (NUCLEO-H755ZI-Q) — **dual-core** powertrain: a CM7 control loop + a **CM4 satellite** (`domain_m4`), with **NvM** persistence, cross-core **bulk** transfer into a **service thread**, cross-core **CpuLoad**, a **two-core trace**, and a **CAN shell**.
- **`zone_a`** (NUCLEO-H723ZG) — the edge zone ECU: a node-local FB pipeline **and physical GPIO**.
- **`telem`** (NUCLEO-H723ZG) — the telemetry node: **SOME/IP-over-Ethernet** (silicon-validated). It was `tcu` until the car's connected unit took that name.

---

## Features exercised (the consolidation goal)

| Feature | Node(s) | Silicon status |
|---|---|---|
| 2-bus CAN gateway routing (raw copy + id remap) | `sysnode` | ✅ on-silicon |
| **Mixed classic↔CAN-FD backbone**: edge bus is CAN-FD (500k/2M), gateway forwards classic⇄FD | `sysnode` (H735 FDCAN2) + `zone_a` | ⏳ builds; **bench-pending** (PLL2 80 MHz FDCAN kernel + FD timing, #266) |
| NvM persistence (`DriveMode` survives resets, and `DynKept`, written on the CM4 and journalled by the CM7) | `domain` + `domain_m4` | ✅ |
| Cross-core **bulk** + **CpuLoad** (AMP, CM7↔CM4) | `domain` + `domain_m4` | ✅ (bulkperf ~28 MB/s over CAN, before the service took the blocks) |
| **Service thread** ([docs/service-threads.md](../../docs/service-threads.md)): `ModelDetail`, on a thread of its own below every FB, takes the model-detail blocks the CM4 fills in the shared window and checks each one; the doorbell interrupt wakes it, and `bulkperf` counts what it gets through | `domain` + `domain_m4` | ✅ on silicon (`nodes/domain/bench_test.sh --flash`, 2026-12-27) and on the PC (`nodes/domain/test/test_blocks.py`) |
| Cross-core **signals both ways**: the CM4's `TorqueEstimate` up into the CM7 loop; down to the CM4 a protected `DynCmd` (checked by the CM7 comm thread, with its receive status), `HostLedLevel` (read on both cores) and `PtState` (a CM7 FB output), reported back as `DynEcho` / `DynLed` / `DynPt` | `domain` + `domain_m4` | ✅ bench 2026-11-06: `test/xcore_domain.lua` 14/14 on the H755 (both banks flashed from one build), the parameter, the CM4's persisted `DynKept`, its fault and its live DID among them |
| Two-core **trace** (thread/ISR/FB, one timeline) | `domain` | ✅ |
| CAN **shell** (`bulkperf`, `ps`, `bmc`, `watch`; compute bus 0x7F0 in / 0x7F1 out / 0x7F2 fc) | `domain` | ✅ bench 2026-12-27: `nodes/domain/test/test_shell.py` (help, ps, watch, bulkperf over the CANsub) |
| CAN **shell** on the gateway (`ps`, `bmc`, `stat`, `nm`, `uptime`, `watch`; compute bus 0x7F4 in / 0x7F5 out / 0x7F6 fc) | `sysnode` | ✅ bench 2026-12-27: `test/shell_sysnode.lua` (help, uptime, nm, ps, watch over the CANsub) |
| **Vehicle power mode** ([docs/vehicle-power.md](../../docs/vehicle-power.md)): the power master decides it from the bench stand-in `PowerInput` (0x113, sent by a test) and sends it, with the reasons held, as `PowerMode` on compute and `PowerModeE` on edge; the master and the nodes request their networks by it (the master each network by the mode, the after-run only those awake; domain compute while charging; the tcu's NM request the remote reason, read through `NmHeard`; a diagnostic session at sysnode the diagnostics reason, through `DiagEngaged`); `PowerStatus` on tel (0x8021, to a multicast group that telem and the tester join) reports the mode, the reasons, the master's demand, the nodes requesting each network and the newest wake record; the master keeps its last four wakes, their source and active waker, at DID 0x0110, and names the nodes still requesting a network it released past the sleep bound at DIDs 0x0111 and 0x0112 | `sysnode` (+ `domain`, `zone_a`) | ✅ bench 2026-12-15: `test/power_modes.lua` (the daily cycle, the after-run, the charge plug, the tcu's request as a stand-in NM frame, a DoIP session at sysnode, read off compute; who keeps each network awake, read off NM; PowerStatus with its last wake, read off tel; the workshop node named for keeping both networks, read over DoIP; the master halted in Ignition, both networks asleep by NM, and reset, back in Ignition) |
| **The system on the gateway's screen** ([docs/display.md](../../docs/display.md)): the screen reads `PowerMode` (`[display] reads`) and each NM network (`[display] nm`) through cells of its own. Its System tab shows the mode with a Start and a Stop button (`[display] writes` PowerButton, which the power master turns into an unlock and a start press, or a start press and a lock) and, per network, its state and the nodes requesting it, or how long it has been silent and any frame still heard on it; it announces "All systems ready" when the car is in Ignition and every node it needs requests its network, and "Systems offline" when both networks have gone quiet after use, each also spoken on the board's green audio jack | `sysnode` | ✅ bench 2026-12-12: `PowerMode` on the screen (framebuffer over SWD) and the phrases on the jack. The System tab and its buttons are rendered on the host; their bench run is pending |
| **Load FBs**: 20 FBs on the CM7 and 10 on the CM4 pass a hop count from `HostLedLevel` along a chain that stays on one core, goes down to the CM4 twice and comes back up three times, and leaves on five frames (`LoadOutA..E`, 0x140–0x144) — signals flowing for the per-core load `ps` prints | `domain` + `domain_m4` | ✅ (`test/load_fbs.lua`; busy CM7 10.3 %, CM4 15.2 % with its ART cache on, 46.3 % off) |
| Network Management (coordinated sleep/wake + NvM flush) | `compute` bus | ✅ |
| Node-local FB→FB signalling (intra-thread cell) | `zone_a` | ✅ |
| Physical **IO** (GPIO: button → signal, signal → LED) | `zone_a` | ⚙️ config-proven on silicon (re-flash after the #247 pool fix to see the LED) |
| Physical **PWM** (cross-node `LedLevel` → LD3 intensity, 0.5 Hz breathing) | `domain` → `zone_a` | ✅ on-silicon (TIM12 at 1 kHz, CCR1 sweeping 0..49999 over SWD, LD3 fades) |
| Analog **input** and a 20 kHz **PWM** (`Pot` on PA3, the count as live DID `0xF1A3`; `FanDuty` on PE9, the `LedLevel` triangle), checked on the ADC's, the DMA's and the timer's registers with nothing wired | `domain` | ✅ on silicon (`nodes/domain/io_regs_bench.sh`, run by `bench_test.sh`, 2026-12-27) |
| **Tester as a node**: `tester` (declaration only) produces `HostLedLevel` → `domain`'s LD3 as PWM; blobly_net restbus-simulates it | `tester` → `domain` | ✅ on-silicon via the CANsub (`simulation: tester`, H755 TIM12 CCR1 follows the sine) |
| **Receive checks on a target** (R5): `chassis` (declaration only) sends a protected `SafetyCmd` — E2E Profile 1 + a 300 ms sender-loss timeout from `edge.dbc` — and `zone_a`'s comm thread checks it; its FB sees the value with its `RxStatus` and lost count (echoed on `SafetyView`), three signal-status faults raise DTCs with no FB code, and 0x28 rx off records nothing | `chassis` → `zone_a` | ⏳ builds; **bench-pending** (`test/rx_faults_zone_a.lua`, `test/rx_faults.blobnet`) |
| **SOME/IP-over-Ethernet** (cyclic events + E2E + RPC rx) | `telem` | ✅ silicon-validated (ping, tx/rx, E2E tx); the E2E receive path awaits a telem bench run |
| **DoIP** (the UDS server over TCP/UDP 13400, one session with CAN) | `sysnode` | ✅ on-silicon (#338, hand-authored `[doip]`); declared in `system.toml` since rung 6 — ⏳ bench re-run pending |
| **DoIP entity transport** (routing-activation policy — the bench tester alone, `testers = [0x0E00]` — alive check, entity status, power mode, inactivity timers; docs/net.md) | `sysnode` | ⏳ builds; bench: `test/doip_entity.py` |
| A **gateway on the SOME/IP segment** (`GwStatus` to the bench, beside its CAN routes; one NetX for SOME/IP + DoIP) | `sysnode` | ⏳ builds; **bench-pending** |

---

## Nodes

| Node | Hardware | Role | Bus | In `system.toml`? |
|---|---|---|---|---|
| `sysnode` | STM32H735G-DK | Gateway: routes 5 signals `compute` ↔ `edge`; publishes `GwStatus` on `tel`; DoIP entity `0x07A0` at `192.168.77.50`; CAN shell | `compute` (can0/FDCAN1), `edge` (can1/FDCAN2), `tel` (Ethernet) | ✅ |
| `domain` | NUCLEO-H755ZI-Q (CM7) | Powertrain + persistence + AMP owner; NvM, bulk, trace, shell | `compute` (can0) | ✅ |
| `domain_m4` | …the H755's **CM4** | `domain`'s co-processor **satellite** (bulk producer + CpuLoad; `DynamicsModel` reads `DynCmd`, `HostLedLevel`, `PtState` and the `DynLedCap` parameter from the CM7 and writes `TorqueEstimate`, `DynEcho`, `DynLed`, `DynPt`, and the persisted `DynKept` with its echo `DynKeptOut`, and tests the `DynCmdRejected` fault); a `[[partition]] image=`, flashed to flash **bank 2** (`0x08100000`) | — (built by `domain`'s gen) | — (a satellite, not a node) |
| `zone_a` | NUCLEO-H723ZG | Front zone: sensor→limiter FB pipeline + **physical GPIO + PWM**; checks `chassis`'s protected `SafetyCmd` (R5) | `edge` (can1) | ✅ |
| `telem` | NUCLEO-H723ZG | **Telemetry — SOME/IP-over-Ethernet** at `192.168.77.51` | `tel` (Ethernet) | ✅ |
| `chassis` | — (nothing built) | **Declaration-only**: an absent edge-bus ECU — produces the E2E-protected `SafetyCmd` for `zone_a` and reads back `SafetyView`; blobly_net restbus-simulates it and breaks it on purpose (`test/rx_faults.blobnet`) | `edge` (can1) | ✅ |
| `tester` | — (nothing built) | **Declaration-only**: the bench tool as ONE node on BOTH buses — produces `HostLedLevel` on CAN, and is telem's SOME/IP peer (`LampCmd`, `LampCmdSafe`) at `192.168.77.190` — and the receiver of sysnode's `GwStatus`; blobly_net restbus-simulates it | `compute` (can0), `tel` (Ethernet) | ✅ |
| `tcu` | STM32MP257F-DK (Linux; built in blobly_gw, not here) | **Declaration-only**: the car's connected unit (software update; remote services planned in blobly_gw's PLAN.md) — a DoIP tester to `sysnode` and an HTTP client of its backend, at `192.168.77.52`. A **plain IP host** on `tel` (`someip = false`): no port, no events, nothing lowered there; declared so its address is the system's (`TCU_ADDR` in `gen-net.env`, moved by `BLOB_NET_SUBNET`). On `compute` an **NM node** (`nm = 0x14`, alive `0x514`) that sends `RemoteRequest` and reads `HeadlightState`; `built = false` is what lets a node built elsewhere hold an NM allocation, and its NM runs in blobly_gw | `compute` (can0), `tel` (Ethernet) | ✅ |

---

## The Ethernet node (`telem`) — a member like any other

`telem` publishes a cyclic, E2E-protected SOME/IP **telemetry event**, answers an RPC and a **command round trip**, and receives an **E2E-protected command** whose receive verdict (ok / timeout / integrity, and the frames the sequence showed missing) it reports back on `BenchSafeStatus` — all from config + the H723 Ethernet board driver (`boards/h723/eth.c`). It's **silicon-validated**: link + ARP + ICMP (`ping 192.168.0.51`, 0% loss), SOME/IP tx (service `0x0100`, event `0x8001`, E2E counter+CRC — validated with the pre-Profile-1 E2E format; the P01 wire awaits a bench run with the Ethernet connected) and rx (`uptime` RPC → response, request-id mirrored). Its wire shares `host_someip`'s service id `0x0100` and its `BenchTelem` / `BenchCmd` / `BenchCmdSafe` layouts, but is not identical: telem's `BenchEcho` mirrors `BenchCmd` alone (host_someip's sums both levels) and carries the power mode telem last received from sysnode, telem adds `BenchSafeStatus` `0x8005`, and it has no `BenchEvent` / `BenchMixed`. The benches of the retired standalone `examples/h735_someip` moved here — the RPC to `nodes/telem/bench_test.sh` (REQ-NET-016, check `telem-someip-hwtest`) and the protected receive path to `test/telem_e2e.lua` (REQ-E2E-002 on eth) — and both are **pending a telem bench run**: they need the H723's Ethernet cabled to the LAN.

**Since #245 it is a full `system.toml` member, dissolved like every CAN node.** The segment is a `[bus.tel]` whose carrier is a SERVICE (`kind = "someip"`, a `service` + `version` where a CAN bus has its `dbc`), and — because there is no DBC to own the layout — the **events are declared by the system too**, as `[[frame]]`s carrying id, signal set, tx mode and E2E trailer. `tools/sysgen` lowers all of it into `gen-telem.toml`, and `nodes/telem/ecu.toml` is internals only: its target, its shell method binding, its partition and its FB.

Two things made that possible, and both are worth knowing:

- **A someip segment has no shared wire**, so the endpoint is the NODE's identity, not the bus's: each `[[node]]` carries `endpoint = { address, port }`, and each member's `peer` is *derived* from the other end of the events it exchanges — which is what makes reciprocity checkable rather than asserted. With sysnode on the segment it has three members, so each EVENT is the point-to-point unit: `tester` hears telem and sysnode, and its generated config names `GwStatus`'s producer as that event's own `peer`. `PowerStatusEvent` is the exception: it names a multicast `group`, so sysnode sends it once and telem and `tester` both receive it — the one SOME/IP event between two ECUs here, and any tool that joins the group sees it ([docs/someip.md](../../docs/someip.md#events-to-a-multicast-group)).
- **The far end is declared as a node** — and it is the *same* node as the CAN-side tester. `tester` sits on `compute` **and** `tel`: it produces `HostLedLevel` on one and is telem's peer at `192.168.77.190` on the other. That is what makes telem's telemetry *received* by somebody under REQ-TOPO-001, instead of the model needing an "off-system" concept. One bench tool is one node: it was briefly two (`tel_bench` alongside `tester`) only because the lowering could not yet carry a CAN bus and a segment in one file.

  It is a **leaf on both, not a gateway.** Nothing routes between CAN and SOME/IP — that needs a translating bridge and is refused until its own rung. The distinction matters to the generator: a multi-bus node used to mean "router", which emits every bus in the CAN/DBC shape and no `[someip]` at all. `System.is_someip_leaf()` now owns the shape, because four places have to agree on it (two dissolution checks, the lowering, and the loom2v precheck — which silently skipped `tester` as a "gateway" the first time round, dropping the gate it used to have).

One model rule bends for the carrier, deliberately: a cross-node signal on a CAN bus carries **exactly one** value field, because a DBC signal *is* a scalar. A SOME/IP event's payload is a **struct** — its fields packed in canonical order — so `BenchTicks` carrying `{wraps, ticks}` is the ordinary case there, not an error.

The lowering is behaviour-preserving by construction: `telem.bin` built from the system-lowered config is **byte-identical** to the image built when the wiring was authored in its own `ecu.toml`.

`sysnode` is a member of the segment too (ROADMAP rung 6): the gateway publishes its own `GwStatus` (uptime, from its one FB) there beside its CAN routes, and its `endpoint` is also where its DoIP server answers (`doip = { logical = 0x07A0 }` on its `[[node]]`) — so `nodes/sysnode/ecu.toml` authors none of its network. What is still a follow-up is the *deeper* half of #245: a signal crossing **eth↔CAN** needs a SOME/IP⇄CAN translating path on `sysnode`. Nothing crosses today — a route touching `tel` is refused — so that remains its own rung.

### The tester is a node

Every real system has a tester on the bus, so `system_full` declares one: `tester` (`nodes/tester/ecu.toml` — a **declaration only**: one FB writing each signal it produces — `HostLedLevel`, `DynCmd`, `PowerInput` — so the model's single-writer rule has its producer). Nothing is built for it: **blobly_net restbus-simulates it** (`simulation: tester` in the `.blobnet`, keyed on the DBC transmitter name — blobly_net reads `compute.dbc`, never the node) exactly as it would any absent ECU. The model knows only that it is built elsewhere (`built = false`, as for `chassis` and `tcu`) — no off-system concept: single-writer and reachability hold as for any node. It carries no `nm`: a tester is not an NM node.

*(The same is true of `domain_m4`: it's a CM4 **satellite image**, a `[[partition]] image=` inside `domain`'s own config, not a system-level node — so it isn't in `system.toml` either.)*

---

## Cross-node signals & gateway routes (the CAN system)

All five routes are **layout-identical** (same signal position/scale/DLC on both buses), so the gateway forwards each as a raw payload copy with an id remap — no decode/re-encode on target.

| Signal | Producer | Route (via `sysnode`) | Consumer | Frame ids | Rate |
|---|---|---|---|---|---|
| `VehicleSpeed` | `domain` (compute) | `compute` → `edge` | `zone_a` | `0x120` → `0x130` | 100 ms |
| `HeadlightCmd` | `domain` (compute) | `compute` → `edge` | `zone_a` | `0x123` → `0x131` | 100 ms |
| `LedLevel` | `domain` (compute) | `compute` → `edge` | `zone_a` | `0x126` → `0x133` | 100 ms |
| `HostLedLevel` | `tester` (compute; blobly_net on the bench) | — (consumed on `compute`) | `domain` | `0x127` | 100 ms |
| `DynCmd` | `tester` (compute; `test/xcore_domain.lua` on the bench), E2E Profile 1 (Data ID 0x56, 300 ms timeout) | — (consumed on `compute`) | `domain` (its CM4, handed down by the CM7 with its receive status) | `0x124` | on demand (no cycle) |
| `DynEcho` | `domain` (its CM4: `DynCmd` sent back while its status is ok, else `0xFFFFFF00` \| status) | — (consumed on `compute`) | `tester` | `0x129` | 100 ms |
| `DynPt` | `domain` (its CM4: the CM7's `PtState.seq`, `0xFFFFFFFF` if its lanes tore) | — (consumed on `compute`) | `tester` | `0x12A` | 100 ms |
| `DynLed` | `domain` (its CM4: `HostLedLevel` as the CM4 sees it, held to the `DynLedCap` parameter) | — (consumed on `compute`) | `tester` | `0x12B` | 100 ms |
| `DynKeptOut` | `domain` (its CM4: the persisted `DynKept`, set by a `DynCmd` in `0xFE000000..0xFEFFFFFF`) | — (consumed on `compute`) | `tester` | `0x12C` | 100 ms |
| `SteeringAngle` | `zone_a` (edge) | `edge` → `compute` | `domain` | `0x132` → `0x125` | 50 ms |
| `RemoteRequest` | `tcu` (compute; blobly_gw on the car) — a token: 0 none, a new nonzero value a new request ("find my car") | — (consumed on `compute`) | `domain` (declared; not acted on yet) | `0x121` | 100 ms |
| `HeadlightState` | `zone_a` (edge) — the headlamp as it drives LD1: 1 lit, 0 dark | `edge` → `compute` | `tcu` | `0x135` → `0x136` | 100 ms |
| `SafetyCmd` | `chassis` (edge; blobly_net on the bench) | — (consumed on `edge`) | `zone_a` | `0x128`, E2E Profile 1 | 50 ms |
| `SafetyView` | `zone_a` (edge) | — (consumed on `edge`) | `chassis` | `0x134` | 100 ms |

These cross the domain's two cores rather than the gateway, each CM7 → CM4 shape once (owner → satellite channels in the owner-written SRAM4 window, [docs/xcore.md](../../docs/xcore.md)). The CM7 comm thread checks `DynCmd` (E2E and its deadline) and hands the CM4 the value with its receive status, so the CM4's `DynEcho` shows a stopped sender (`0xFFFFFF02`) and a corrupt frame (`0xFFFFFF03`) as well as the command. `HostLedLevel` is decoded once for PowertrainCtrl (LD3) and the CM4, which sends it back as `DynLed`, held to `DynLedCap` — a parameter (DID `0x0130`) the CM7's journal keeps and its one publish point hands down at the restore and on every 0x2E. `PtState` — `{ seq, inv }`, the CM7 tick and its complement, a node-internal signal not in `system.toml` — comes back as `DynPt`, so a read mixing two publishes shows on the wire. `DynKept` is a persisted signal the CM4 writes: a `DynCmd` in `0xFE000000..0xFEFFFFFF` sets it to the low 24 bits, the CM7's journal keeps it from the CM4's up channel and restores it down a channel before the CM4 starts, and the CM4 reports it as `DynKeptOut` — which the CM7 also serves as live DID `0xF1A2`, read from the CM4's up channel. `DynCmdRejected` (DTC `U1101-00`) is a fault the CM4 tests: a `DynCmd` in `0xFD000000..0xFDFFFFFF` fails it, the CM4 debounces it, and the CM7's fault memory keeps it (0x19 / 0x14 / 0x85), freezing `0xF1A2` at the first failure. `DynCmdFrame` has no `GenMsgCycleTime`, so the watch project's tester simulation never sends it.

This closes a **bidirectional** loop through the H735: `domain` switches its headlights on `zone_a`'s routed steering (`headlight_cmd = steering > 90`), and `zone_a` clamps its steering by the `VehicleSpeed` it receives from `domain`. Every cross-bus hop goes through the gateway's forwarder.

### Node-local signalling + physical IO (inside `zone_a`)

`zone_a` runs a **two-FB pipeline on one thread**: `SteerSensor` sweeps a raw angle onto a **node-local** signal `RawSteer` (`from == to` ⇒ an intra-thread cell, never on a bus, **not** in `system.toml`), and `SteerLimiter` reads it, clamps it by the received `VehicleSpeed`, and emits `SteeringAngle`.

`SteerLimiter` also drives **physical IO** (`docs/io.md`), tying the cross-node signals to real pins on the NUCLEO-H723ZG:

- the domain's **`HeadlightCmd`** (compute → gateway → here) lights **LD1 (PB0)** — a cross-node command reaching a physical pin;
- the domain's **`LedLevel`** (same path) — a 0.5 Hz triangle `PowertrainCtrl` breathes out (0..1000 permille) — is the duty of an **`[[io.pwm]]` point on LD3 (PB14, TIM12_CH1, 1 kHz)**, so the red LED visibly fades in and out. The DK's own LEDs (PC2/PC3) have no timer AF, which is why the fade lands on the Nucleo, not the gateway;
- the **user button (PC13)** forces a hard `SteeringAngle`, which rides back edge → gateway → compute — a physical input driving a cross-node signal.

The `[[io.gpio]]` / `[[io.pwm]]` points bind to `[[signal]]`s with `from/to = "io"`; the boards layer (`boards/h723`, generic `driver/io/io_stm32.c`) owns the pins — adding an IO point is config, not code.

---

## Build

```sh
cd examples/system_full

make syscheck   # validate cross-node invariants, single-writer rules, identity, routing (CAN model)
make gen        # dissolve system.toml into per-node gen-<node>.toml
make nodes      # cross-build ALL node images + the CM4 satellite, one job per core (needs arm-none-eabi + `make -C ../.. deps`)
```

`make nodes` builds every `NODES` image **and** the `domain_m4` satellite (after `domain`, whose gen emits it):

| Image | Board | What it is |
|---|---|---|
| `nodes/sysnode/build/sysnode.bin` | `boards/h735dk` (H735 M7) | 2-bus gateway |
| `nodes/domain/build/domain.bin` | `boards/h755zi` (H755 CM7) | powertrain + NvM + bulk + trace + shell |
| `nodes/domain_m4/build/domain_m4.bin` | `boards/h755zi` (H755 **CM4**) | the satellite (bulk producer + CpuLoad), flashed to bank 2 (`0x08100000`) |
| `nodes/zone_a/build/zone_a.bin` | `boards/h723` (H723ZG) | front-zone FBs + physical IO (GPIO + PWM) |
| `nodes/telem/build/telem.bin` | `boards/h723` (H723ZG) | SOME/IP-over-Ethernet |

The CAN nodes link the generated comm thread against the shared `boards/common/comm_glue.c` — the one glue for every shape (one thread or several, one bus or a gateway's, io or none) — and the board's CAN Rx glue (`boards/common/comm_glue_fdcan.c`), both listed by `gen/loom_build.mk` (`LOOM_GLUE_SRCS`); the network a node links — the board's eth driver, the NetX driver, the shared bring-up `driver/eth/netx_up.c` and the SOME/IP (`eth_netx.c`) and/or DoIP (`doip_netx.c`) seams its config asks for — is generated into `gen/loom_build.mk` (`LOOM_NET_SRCS`), plus the cells its signals cross threads in, `boards/common/ioc_pool.c` and `iocb.c`, sized by `gen/ioc_cells.h`. All pass the `_vinit`-trap lint.

### The gateway on target

`sysnode`'s comm thread owns both FDCAN buses — it opens `can0` (FDCAN1 = compute) and `can1` (FDCAN2 = edge), arms each instance's Rx interrupt into one wake semaphore, and forwards the 5 resolved routes as a **raw payload copy + id remap**. This works because every route is *layout-identical*; a route whose layouts differ is rejected at gen time (host-only). The forwarded-frame count is the exported `g_fwd_count`, SWD-observable at the bench. Both buses are on the DK's own transceivers: FDCAN1 on `PH13`/`PH14`, FDCAN2 on `PB6`/`PB5` (AF9), clear of the Ethernet RMII pins.

### Bench notes

- **Flash** a node: `make -C nodes/<node> flash SERIAL=<st-link sn>` — every node takes the SAME selector, so the wrong board can't be written by using the wrong variable name. ST-Link serials → boards are in the bench notes.
- **The Ethernet network**: sysnode, telem, the connected unit (`tcu`) and the host running blobly_net (the `tester`) sit on the `tel` segment's `subnet`, **192.168.77.0/24** — hosts .50, .51, .52 and .190. Give them a network of their own: a small router for the bench (its LAN at 192.168.77.1/24, its DHCP pool clear of .50/.51/.52/.190) with the boards and the host's Ethernet port on its LAN ports, and the host's adapter at 192.168.77.190. To use another network, set `BLOB_NET_SUBNET=<network>/<prefix>` and rebuild + reflash sysnode and telem; the bench scripts — blobly_gw's too, which read `TCU_ADDR` — follow through `gen-net.env`, the two `test/*.blobnet` projects are edited by hand ([docs/net.md](../../docs/net.md), "Moving the bench network").
- **Ethernet (`telem`)**: on WSL, the board's UDP events land on the **Windows** side (mirrored networking), so validate SOME/IP with a `powershell.exe` listener, not a WSL socket. `ping` works from WSL because ICMP is shared. The RPC probe is `nodes/telem/bench_test.sh` (`--flash` builds and writes telem only given `BLOB_TELEM_SERIAL`, so `make hwtest` never replaces zone_a on the bench H723 by accident; without it, it probes whatever answers at telem's address). The E2E receive legs are `test/telem_e2e.lua`, run through blobly_net's headless runner (`BLOBLY_NET=…; v -enable-globals run $BLOBLY_NET/cmd/script/run.v test/telem_e2e.lua`). Both bind the tester's port 30491 and send first, since the Windows firewall drops an unsolicited inbound datagram until the host has sent to that endpoint.
- **Watch the CAN traffic**: [`system_full.blobnet`](system_full.blobnet) is a [blobly_net](https://github.com/MartenH/blobly_net) monitor for this bench — it taps both buses (`can0` = compute, `can1` = edge) and decodes them with the DBCs, so you can see the gateway forward. Run it from the blobly_net repo:
  `BLOBLY_PROJECT=/path/to/blobly_emb/examples/system_full/system_full.blobnet ./scripts/run_gui.sh`.
- **Diagnostics (UDS)**: every CAN node serves UDS over ISO-TP on the ids `system.toml` allocates — domain 0x7B0/0x7B8 and sysnode 0x7A0/0x7A8 on compute, zone_a 0x7C0/0x7C8 on edge (ISO-TP in 64-byte CAN-FD frames on the CAN-FD bus, `[isotp] tx_dl = 64`; any frame length received), 0x7DF functional. `test/diag_domain.lua` runs against the watch project; `test/diag_nodes.lua` against [`test/diag_bench.blobnet`](test/diag_bench.blobnet), which transmits on edge too. domain's live DID `0xF1A3` is the analog input on PA3 (0 to GND, about 4095 to 3V3); `0xF1A0` (VehicleSpeed) and `0xF1A2` (the CM4's DynKeptOut) carry a 0x2F **input/output control** (extended session, every parameter): a tester's value replaces what 0x120 / 0x12C carry where the CM7 comm thread encodes them, never inside an FB — `test/ioctl_domain.lua` (watch project) sets, freezes, resets and returns each, and sees control returned by a session change, S3 and an ECUReset.
- **Without the board**: `make -C nodes/domain linux` runs both of `domain`'s cores on the PC and the five suites written for it (`xcore_domain`, `diag_domain`, `ioctl_domain`, `load_fbs`, and `test_shell` in `nodes/domain/test`) against them, then `test_blocks` there, which follows the blocks between the cores in their memory, and `make -C nodes/telem linux` runs `telem` with `test/telem_e2e.lua` and the tests in `nodes/telem/test`, as CI does ([docs/threadx-linux-port.md](../../docs/threadx-linux-port.md#a-boards-node-and-its-bench-tests)).
- **Cross-core signals**: `test/xcore_domain.lua` (on `test/diag_bench.blobnet`, which simulates no tester) sends `DynCmd` (stamped, stopped, corrupted) and `HostLedLevel`, checks the CM4's `DynEcho`, `DynLed` and `DynPt`, codes `DynLedCap` and sees the CM4 apply it (at once, and through a reset), sets the CM4's persisted `DynKept` and sees it restored through a reset, reads it as live DID `0xF1A2`, fails the CM4's `DynCmdRejected` and reads it back confirmed with its snapshot, cleared (also while failing) and suppressed by 0x85, and resets the node to show the retained SRAM4 window does not bring old values back. Flash **both** H755 banks from one build first — the layout id gates every cross-core channel, so a mismatched pair shows as `DynPt` never advancing (the CM4's frames go out at their initial payload). After `st-flash --connect-under-reset`, clear the core-reset vector catch before an ECUReset test (the note in `diag_nodes.lua`), or 0x11 parks the node at its reset vector.
