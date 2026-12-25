# Modules & requirement areas

The decomposition the requirements are organised around. A **module** is an
implementation grouping; a **requirement area** is a capability. They are mostly
1:1, but one module may cover several areas (the Conductor implements ECU + INIT
+ MODE), because requirements are capability-based and implementation-agnostic.

Requirements live in `requirements/<area>.toml`. `make trace` derives the area
from each ID prefix (`REQ-<AREA>-NNN` / `SYS-REQ-<AREA>-NNN`).

## The modules

| Module | Purpose | Area(s) | Reqs |
|---|---|---|---|
| **osal** | platform line: cores, time, init primitives | OSAL | planned |
| **ioc** | lock-free cross-core signal transport | IOC | planned |
| **evq** | event queues under queued signals, and the handlers they run | EVQ | ✅ |
| **can** | CAN/CAN-FD driver port + backends (socket / fdcan / hal / canif) | CAN-DRV | ✅ |
| **loom** | static scheduler — snapshot In, run handlers, publish Out | SCHED | none yet |
| **app** | Function Block model + the application contract | APP | none yet |
| **com** | signal ⇄ PDU, TX modes, RX deadline monitoring | COM | ✅ |
| **route** | raw-PDU routing / gateway | ROUTE | none yet |
| **isotp** | ISO-TP segmented transport on CAN (15765-2) | CAN-TP | ✅ |
| **diag** | UDS diagnostic services (14229) | DIAG | ✅ |
| **e2e** | end-to-end protection (safety: CRC + alive counter) | E2E | ✅ |
| **secoc** | authenticated messaging (security: CMAC + freshness) | SEC | ✅ |
| **nm** | network management — coordinated wake/sleep | NM | ✅ |
| **ecu** (Conductor) | ECU lifecycle states + deterministic init order + mode arbitration | ECU, INIT, MODE | ✅ |
| **wdg** (Sentinel) | alive + deadline supervision, services the HW watchdog — host-tested, run by no image yet (REQ-WDG-005) | WDG | ✅ |
| **nvm** | non-volatile storage of calibration / state | NVM | ✅ |
| **mpu** | the memory map each image runs under, and the guard under each stack (`boards/common/mpu.c`) | MPU | ✅ |
| **topology** | multi-node system composition (nodes, ids, bus contract, cross-node checks) | TOPO | ✅ |

Cross-cutting (not a module — properties of the whole):

| Area | What | Method |
|---|---|---|
| **SYS** | system / safety / non-functional requirements (top tier) | mixed |
| **INV** | runtime invariants — no-alloc, SPSC, partition isolation, naming | analysis / review |

## Layering

```
            app (Function Blocks)
                  │  ports
        loom (scheduler)  ── ecu (Conductor: lifecycle/init/modes)
                  │                 │              │
   ioc ◄──────────┘                 │            wdg (Sentinel)
                                    │
   com ─ route ─ isotp ─ diag ─ e2e ─ secoc ─ nm  (communication)
                  │
        can (driver port + backends)
                  │
              osal (cores / time / platform)
```

The **Conductor** sits beside the Loom and drives bring-up + modes; the
**Sentinel** supervises everyone; **NM** feeds the Conductor each network's
sleep-readiness. Everything below `com` is the comms stack over the `can` driver,
on the `osal`/`ioc` platform line.

## Authored so far

Every `requirements/<area>.toml` beside this file; [docs/traceability.md](../docs/traceability.md)
says which are verified. `ioc`, `loom`, `app`, `osal` and `route` are built and tested but have no
requirements of their own yet; their invariants are in `inv`, and a route's in `topology`.
