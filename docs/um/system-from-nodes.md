# How do I compose a system? (system.toml vs ecu.toml)

Once you have more than one ECU, the cross-node contract — the bus, its DBC, the
NM cluster, and the signals that cross the wire — belongs to *the system*, not to
any one node. `system.toml` is where you declare it **once**; `tools/sysgen`
lowers it into a complete `gen-<node>.toml` per node by merging that system
contract with each node's authored internals. The *manual* way is a node that
authors its own complete `ecu.toml` and DBC and meets the others at a frame id; this
page is the **dissolved** way, where nobody re-declares the shared contract.

Worked example: [`examples/system_full`](../../examples/system_full) — three boards on two CAN
buses and an Ethernet segment, each cross-node signal declared once; its button→lamp path is
[two-node-io.md](two-node-io.md). Design rationale: [../multi-node.md](../multi-node.md).

```sh
make gen-system SYSTEM=examples/system_full/system.toml   # sysgen -> gen-<node>.toml
make syscheck   SYSTEM=examples/system_full/system.toml   # cross-node checks
```

## Do I even need `system.toml`? (a single ECU doesn't)

No. A **single ECU** is a *complete* `ecu.toml` that declares its own signals —
`fields` and all — plus its buses and target, and builds with `loom2v` directly.
No `system.toml`, no `sysgen`:

```toml
# examples/h735_app/ecu.toml — a standalone node owns its whole contract
[[signal]]
name   = "LoadCmd"
fields = { iters = "u32" }
from   = "app"
to     = "app"
```
```sh
make tool-loom2v && bin/.tool-loom2v examples/h735_app/ecu.toml examples/h735_app/bus.dbc …   # no system.toml
```

`system.toml` earns its keep only once **two ECUs share a signal**. Then that
signal's definition — `name`, `fields`, `cycle_ms` — is hoisted to `system.toml`
so the producer and every consumer agree on it **once**, and each node's
`ecu.toml` becomes *partial*: it authors only internals (partitions, FBs,
`reads`/`writes` by name) and never re-declares the shared signal.

| | single ECU (standalone) | multi-node system |
|---|---|---|
| `ecu.toml` | **complete** — owns its `[[signal]]` + `fields` | **partial** — internals only |
| `system.toml` | none | the shared `[[signal]]` contract |
| where a shared field name (`kph`) lives | in the `ecu.toml`, next to the code | in `system.toml` (it *is* shared) |
| build | `loom2v` on the `ecu.toml` | `sysgen` → `gen-<node>.toml` → `loom2v` |

So a field name only "lives at the system level" **because the signal is shared**:
the moment two ECUs must agree on a value, someone has to own its name, and the
dissolution puts that owner in `system.toml`. A node-local signal (io↔app, or
app↔its own partition) keeps its name right next to the FB code that uses it —
rename it and only that node's files move.

## Who owns what

| | authored in **`system.toml`** | authored in a node's **`ecu.toml`** | generated into **`gen-<node>.toml`** |
|---|---|---|---|
| buses (`interface`, `fd`, `bitrate`, `dbc`) | ✅ once, per bus | ✗ never | `[import] dbc` + `[bus.canX]` |
| NM cluster (`peers`, `timeout_ms`, `repeat_ms`) | ✅ on the bus | ✗ never | `[nm]` (per-node `node`/`alive` resolved) |
| **cross-node** signal (crosses the wire) | ✅ once (`producer`, `bus`, `frame`, `cycle_ms`) | ✗ never re-declare | `[[signal]]` with per-node direction + `[[frame]]` on the producer |
| node identities (`nm`, `diag`, `trace`) | ✅ on `[[node]]` | ✗ never | folded into `[nm]` / diag / trace ids |
| **node-local** signal (io↔app, app↔own partition) | ✗ | ✅ authored | copied through verbatim |
| io points (GPIO/ADC/PWM), FBs, threads, partitions | ✗ | ✅ authored | copied through verbatim |
| `[telemetry]`, `[target]` | ✗ | ✅ authored | copied through verbatim |

The rule of thumb: **if a peer node can observe it on the bus, it is the
system's; if it never leaves the node, it is the node's.**

## What goes in `system.toml`

The system file *composes* — it names the buses, the cross-node signals, and the
nodes. From [`examples/system_full/system.toml`](../../examples/system_full/system.toml), the
parts that `h723_node`'s steering angle needs:

```toml
[bus.canfd_net]
interface = "can1"
fd        = true
bitrate   = 500000
dbc       = "canfd_net.dbc"

[bus.canfd_net.nm]
peers        = [0x500, 0x53F]
msg_cycle_ms = 1000
timeout_ms   = 3000

# declared once: h723_node -> canfd_net -> h735_node -> can_net -> h755_node
[[signal]]
name     = "SteeringAngle"
fields   = { deg = "u32" }
producer = "h723_node"
bus      = "canfd_net"
frame    = "SteeringFrame"
cycle_ms = 50

[[node]]
name  = "h723_node"
ecu   = "nodes/h723_node/ecu.toml"
buses = ["canfd_net"]
nm    = 0x13
nm_demand = "NmDemand"
diag  = { req = 0x7C0, rsp = 0x7C8, logical = 0x07C0 }
trace = 3

[[route]]
gateway = "h735_node"
signal  = "SteeringAngle"
from    = "canfd_net"
to      = "can_net"
```

`producer` is the one node that sends it (single writer), `frame` the DBC frame it rides in, and
`nm`, `diag` and `trace` are ids no other node may use. The `[[route]]` is there because the
consumer, `h755_node`, sits on another bus.

You declare the signal and **who produces it** — not who consumes it. A consumer
is any node whose FB `reads` that signal name; sysgen wires the rx side and
`syscheck` proves there is exactly one producer and at least one consumer.

## What goes in a node's `ecu.toml`

Only the node's **application and its own board** — everything that is true of the
node in isolation, so it stays buildable and unit-testable on its own. It must
**not** name the bus, import the DBC, declare `[nm]`, or re-declare the cross-node
signal or its frame. From
[`nodes/h723_node/ecu.toml`](../../examples/system_full/nodes/h723_node/ecu.toml), shortened:

```toml
[[io.gpio]]
name      = "UserButton"
pin       = "PC13"
period_ms = 10
default   = false

[[signal]]
name   = "UserButton"
fields = { pressed = "bool" }
from   = "io"
to     = "front"

[[fb]]
name   = "SteerLimiter"
thread = "front_thread"

  [[fb.handler]]
  name      = "on_50ms"
  period_ms = 50
  reads     = ["RawSteer", "VehicleSpeed", "UserButton"]
  writes    = ["SteeringAngle", "HeadlightLed"]
```

The pin and the `UserButton` signal are **node-local**: one end is `io`, the other the node's own
partition, so both belong here.

Note the last two lines: an FB references a **system** signal (`VehicleSpeed`,
`SteeringAngle`) by name in its `reads`/`writes` just like a local one. That name is the whole
coupling — the node never says where it goes or what frame carries it. A `[[signal]]` block with
a **bus** endpoint (`to = "can0"`) is forbidden in a node ecu.toml: that would be
re-declaring the system contract, and `syscheck` rejects it. Local ones (both
endpoints `io` or the node's own partitions) are exactly what you author here.

## How they are merged (the lowering)

`make gen-system` runs `tools/sysgen`, which for each node emits a **system-owned
prologue** then appends the node's authored `ecu.toml` **verbatim**. The prologue
is derived entirely from `system.toml`. Here is the start of the generated `gen-h723_node.toml`
(the **producer** of `SteeringAngle`; it is git-ignored, run `make gen-system` to regenerate it):

```toml
# GENERATED by tools/sysgen from system.toml — DO NOT EDIT.
[import]
dbc = "canfd_net.dbc"                  # <- from bus.canfd_net.dbc

[bus.can0]                        # <- bus.canfd_net, on this board's own first controller
interface = "can0"
fd        = true
core      = 0

[nm]                              # <- node 0x13 + bus.canfd_net.nm
node  = 0x13
demand = "NmDemand"
alive = 0x513                     #    derived: 0x500 | node
peers = [0x500, 0x53f]
msg_cycle_ms = 1000
timeout_ms = 3000

[[signal]]                        # <- the cross-node signal, PRODUCER direction
name   = "SteeringAngle"
fields = { deg = "u32" }
from   = "front"                  #    h723_node's partition -> wire
to     = "can0"
  [[frame]]
  name = "SteeringFrame"          #    frame + cyclic tx emitted on the producer only
  bus  = "can0"
  tx   = { mode = "cyclic", cycle_ms = 50 }

# --- authored internals (ecu.toml) ---
# ... the node's ecu.toml, copied through unchanged ...
```

The **consumer** (`gen-h755_node.toml`) gets the mirror image of that one signal —
direction reversed, no frame:

```toml
[[signal]]
name   = "SteeringAngle"
fields = { deg = "u32" }
from   = "can0"                   # wire -> h755_node's partition
to     = "powertrain"
```

So the single `system.toml` `[[signal]]` becomes a **tx** on the producer (with the
frame + cyclic timing) and an **rx** on every consumer — the direction resolved
per node from `producer =`. NM `node`/`alive` ids are resolved per node too
(`alive = 0x500 | node`), while `peers`/`timeout_ms`/`msg_cycle_ms` come from the
bus. Everything below the `--- authored internals ---` marker is the node's
`ecu.toml` untouched.

From there each `gen-<node>.toml` is an ordinary node description: point its build
at it and the normal `make gen` (ecucheck + loom2v) runs per node exactly as for a
single-ECU example. `gen-<node>.toml` is generated — **never hand-edit it**;
change `system.toml` or the node's `ecu.toml` and regenerate.

## The checks `system.toml` unlocks (`make syscheck`)

Things a lone `ecu.toml` cannot see because it cannot see its peers:

- **Single writer per bus** — every cross-node signal has exactly one `producer`
  and at least one consumer; zero or two producers is a build error.
- **Reachability** — an FB that `reads` a system signal must have a producer on
  its bus, or a `[[route]]` that brings the signal there ([../multi-node.md](../multi-node.md)).
- **Identity uniqueness** — no two nodes share an NM / diag / trace id.
- **No re-declared contract** — a node ecu.toml with a bus-endpoint `[[signal]]`,
  its own `[bus.*]`, or `[nm]` is rejected; those are the system's to own.

## What this buys you

The cross-node contract lives in one place, so it cannot drift: the two ends of
`SteeringAngle` can't disagree on the frame id, the bit layout, or the direction,
because there is only one declaration. Each node still builds and unit-tests
alone from its `ecu.toml`. Moving a consumer to a different node, or adding a
third node, is an edit to `system.toml` — not a coordinated change across every
node's DBC.
