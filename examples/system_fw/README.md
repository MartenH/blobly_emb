# system_fw: a gateway in a system, and what it keeps out

Three nodes on two buses, described once in `system.toml`. The gateway carries one signal and one
frame from `compute` to `edge`, and nothing else. Design:
[docs/multi-node.md](../../docs/multi-node.md), "P2 — gateway generation".

```
 domain                      gw = the GATEWAY                             zone
 ── compute bus ──▶                                        ── edge bus ──▶
 VehSpeedFrame 0x120   SIGNAL route: decode, re-encode     VehSpeed_E 0x200   VehicleSpeed
 DiagFrame     0x400   FRAME route: the PDU unchanged      DiagFrame  0x400
 PrivateFrame  0x401   ✗ no route
```

- **Signal route** (`VehicleSpeed`): the buses carry the value in different frames, with different
  ids and cycles, so the gateway decodes it per `compute.dbc` and re-encodes it per `edge.dbc`, at
  the destination's own 200 ms.
- **Frame route** (`DiagFrame`): the frame is the same on both buses, so its bytes go across as they
  are. The full-contract compare (REQ-TOPO-007) checks that: id, length, format, and every signal's
  layout, scaling, sign, byte order, multiplexing, unit and value table. If anything differs, it
  refuses the route and asks for a signal route.
- **Allow-list** (REQ-TOPO-009): what no route names does not cross. `PrivateFrame` never reaches
  `edge`.

[`gateway`](../gateway) has the routes a single ECU's `ecu.toml` can add: 29-bit ids, E2E and SecOC,
and a bus on another core.

## Generate and validate

```sh
make gen-system SYSTEM=examples/system_fw/system.toml   # sysgen -> gen-<node>.toml
make syscheck   SYSTEM=examples/system_fw/system.toml   # cross-node, route and contract checks
```

`gen-gw.toml` gets two `[bus.*]` blocks, each with its DBC, and both routes with their frames
resolved:

```toml
[[route]] # GENERATED — resolved interfaces + src/dst DBC frames
signal = "VehicleSpeed"
from = { bus = "can0", frame = "VehSpeedFrame" }
to   = { bus = "can1", frame = "VehSpeed_E" }

[[route]] # GENERATED — raw frame forward, contract-verified (REQ-TOPO-007)
from = { bus = "can0", frame = "DiagFrame" }
to   = { bus = "can1" }
```

What the checks hold:

- `zone` reads `VehicleSpeed` on `edge`, where no node produces it. Delete the signal route and
  `syscheck` fails: `consumer "zone" reads it but is not on its bus ... and no signal route carries
  it`.
- The gateway counts as the writer of what it routes, so a second route, or an FB of its own, that
  writes the same value is refused (REQ-TOPO-012).
- Routes that would send a value round in a circle are refused (REQ-TOPO-011).

## Run the gateway on two vcans

The gateway node builds for the host straight from the system file. It has a DBC per bus and the
generators take one, so the build merges them (`tools/dbcmerge`): `DiagFrame`, defined identically
in both, is kept once, and a frame the two defined differently would stop the build.

```sh
sudo make vcan
make -C examples/system_fw/nodes/gw
examples/system_fw/nodes/gw/bin/app vcan0 vcan1 &
cansend vcan0 120#E803000000000000    # VehicleSpeed 1000 -> 200#E803... on vcan1 every 200 ms,
                                      # until 300 ms after the last VehSpeedFrame
cansend vcan0 400#DEADBEEF11223344    # DiagFrame -> the same bytes on vcan1
cansend vcan0 401#0102030405060708    # PrivateFrame -> never on vcan1
```

`make test BLOBLY_NET=/path/to/blobly_net` in `nodes/gw` runs both suites:
`route_dissolution.lua` (the value kept, the destination's cycle) and `route_firewall.lua`
(`DiagFrame` byte for byte, `PrivateFrame` never). `domain` and `zone` are descriptions only: their
FBs have no code here, and the tests play them. [`system_full`](../system_full) is the system that
runs on boards.
