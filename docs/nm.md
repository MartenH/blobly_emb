# Network Management (NM)

Coordinated bus sleep/wakeup — lean CAN network management. The bus stays awake as
long as **any** node needs it, and all nodes sleep together once none do. No
central coordinator. The *what* lives in [`requirements/nm.toml`](../requirements/nm.toml)
(`REQ-NM-*`); this is the *design*, and the numbers are config (`[nm.<bus>]`).

> De-AUTOSAR naming: equivalent to CanNm/Nm, generic terms kept. The NM message
> is a plain CAN frame, so it rides the same `can` driver + PDU plumbing.

## State machine

Each node runs an identical state machine ([`comm/nm/nm.v`](../comm/nm/nm.v)),
transport-agnostic and no-alloc:

- While a node **needs** the bus (`request`), it transmits a periodic NM message.
- Hearing **any** NM message (`on_rx`) keeps the local network awake.
- When a node no longer needs the bus (`release`) it stops transmitting but stays
  awake as long as it still hears others.
- When NM traffic stops for `timeout`, a node heads to sleep via a
  `prepare_bus_sleep` grace period, then `bus_sleep`.

```
bus_sleep ──request/on_rx──▶ repeat_message ──(repeat elapsed)──▶ normal_operation
   ▲                                                                    │ release
   │                                                                    ▼
prepare_bus_sleep ◀──(timeout, no rx)── ready_sleep ◀───────────────────┘
   │  (wait_sleep elapses, still no traffic)         ▲ request
   └──────────────▶ bus_sleep                        │ (kept awake by others' rx)
```

How the vehicle power modes request a network through this machine, and what happens when the power
master is lost, is in [vehicle-power.md](vehicle-power.md), "How the power modes and NM fit together".

`tick(now)` advances the machine and returns `true` when an NM frame should be
sent; `request`/`release`/`on_rx` are the inputs. A caller whose transmit queue can be full calls
`advance(now, room)` instead, on every pass and not only when there is room: a due frame waits for
room, the timers do not. So a node alone on its bus, whose frames nobody acknowledges and whose queue
therefore stays full, sleeps `timeout` and `wait_sleep` after its release like any other, and a frame
still waiting at the release is not sent. `hold` is a second, independent request for a platform
service: the diagnostic server holds the network while an exchange is in flight or a non-default
session is open, so the application's `release` (or `nm rel`) cannot put it to sleep under a tester.
An answer that cannot leave holds it for at most 1 s: with a tester that disappears after a request,
on a bus where nobody else acknowledges, ISO-TP gives the answer up (N_As, [can-tp.md](can-tp.md) §3.1)
and the node sleeps as above.

| state / transition | realises |
|---|---|
| awake while a node requests the bus | REQ-NM-001 |
| sleep only when all have released | REQ-NM-002 |
| any NM rx keeps the network awake | REQ-NM-003 |
| wake transmits NM messages to announce presence | REQ-NM-004 |
| `prepare_bus_sleep` after `timeout` with no demand | REQ-NM-006 |
| hold `repeat_message` for `repeat_ms` after wake | REQ-NM-007 |
| transmit every `msg_cycle_ms` while awake | REQ-NM-008 |
| the timers run while the transmit queue is full (`advance`) | REQ-NM-014 |

## The NM frame

Each ECU transmits one small NM message per network, on its own NM CAN-id, to
announce *"I'm here / here's what I need."* (The **NM↔CAN glue** — `comm/nm_can` —
encodes/decodes this frame and drives it on a CAN channel; wire format below.)

```
 byte:  0      1        2   3   4   5   6   7
       ┌────┬────────┬───────────────────────────┐
       │NID │  CBV   │   PN request / user data   │
       └────┴────────┴───────────────────────────┘
```

| byte | field | meaning | realises |
|---|---|---|---|
| 0 | **NID** — source node id | which ECU sent it (1–254) | REQ-NM-011 |
| 1 | **CBV** — control bit vector | flags below | REQ-NM-009/012/013 |
| 2–7 | **PN request** / user data | partial-network bitmask, or app data | REQ-NM-010 |

Control Bit Vector (byte 1):

| bit | name | meaning | realises |
|---|---|---|---|
| 0 | repeat-message request | "everyone re-announce" — resync the cluster | REQ-NM-009 |
| 3 | ready-to-sleep | sender has released the network | REQ-NM-012 |
| 4 | active wakeup | sender actively woke the bus (vs. woke from traffic) | REQ-NM-013 |
| 6 | PN-info present | bytes 2–7 carry a partial-network mask | REQ-NM-010 |
| 1,2,5,7 | reserved | 0 | — |

**Partial networking** (bytes 2–7): each bit is one function cluster ("partial
network"). A set bit means *"I need this PN awake."* A PN sleeps only when **no**
node sets its bit, so a sub-network can power down while the rest stays up.

**Example** — `12 48 05 00 00 00 00 00`: node `0x12`, CBV `0x48` =
ready-to-sleep (bit 3) + PN-info (bit 6), PN mask `0x05` = clusters 0 and 2 →
*"node 18 is willing to sleep but still needs partial networks 0 and 2."*

DBC (the NM message is just a frame; `tx_id 0x400` = decimal 1024):

```
BO_ 1024 NM_Powertrain: 8 ThisECU
 SG_ NM_NodeId : 0|8@1+  (1,0) [0|255] "" Vector__XXX
 SG_ NM_CBV    : 8|8@1+  (1,0) [0|255] "" Vector__XXX
 SG_ NM_PN     : 16|48@1+ (1,0) [0|0]  "" Vector__XXX
```

## Configuration

On a ThreadX target NM is a **ComModule** (docs/com-modules.md): `comm/nm_can.NmModule`
declares two endpoints — `alive` (tx, this node's NM frame) and `peers` (rx, the cluster's
NM traffic as an inclusive **id range**, the first range endpoint) — and `[nm]` in ecu.toml
binds them. loom2v emits the router range arm, the produce drain, and (with `[shell]`) an
`nm` command (`nm` = state, `nm req` / `nm rel` = demand). Timings are **calibration**, not
requirements — a requirement says *"the configured timeout"*, this is where the value lives.

```toml
[nm]
node  = 0x12           # source node id (NID byte)                    REQUIRED
alive = 0x512          # this node's NM id (default: peers base + node)
peers = [0x500, 0x53F] # the cluster's NM id range (inclusive)
pn    = 0              # partial networks this node requests (bitmask) (REQ-NM-010)
request = true         # request the bus from boot (release via `nm rel`)
demand  = "NmDemand"   # optional: requested while this signal's bit for the network is set, instead of from boot
requesters = "NmHeard" # optional: the nodes whose NM frames request the network, for an FB
wakes      = "NmWoke"  # optional: the network's wakes, counted, and the latest one's active waker, for an FB
msg_cycle_ms  = 100    # periodic NM message while awake     (REQ-NM-008)
timeout_ms    = 300    # no-demand time before sleeping      (REQ-NM-006)
repeat_ms     = 200    # repeat-message phase after wake     (REQ-NM-007)
wait_sleep_ms = 150    # prepare_bus_sleep grace period
```

A node's network is requested by three sources, none of which overrides another: the application's
request (`request` at boot, the shell's `nm req` / `nm rel`), a platform service's hold (the
diagnostic server, a routed DoIP exchange) and the node's power demand. `demand` names a signal an FB
writes, on the comm thread's core or on a generated satellite ([fb-placement.md](fb-placement.md)): a
CAN signal it sends, or a node-internal signal (not persisted), which the FB then also publishes for
the comm thread. Its value has a bit per NM instance of the
node: bit 0 is `[nm]`'s, bit n the n-th `[[nm_bus]]`'s. Every comm pass, each instance is requested
while its bit is set; before the FB first publishes the signal, by its start value (a CAN signal's
from the DBC, an internal signal's 0). A node with one network writes 1 or 0. A node with a `demand`
has no boot request. In a system, `nm_demand` on a `[[node]]` lowers to it.

A node-internal demand signal may have a second field, named `keep`, with the same bits. An instance
whose `keep` bit rises while its network is not in `bus_sleep` is kept up while the bit is set, as a
request keeps it (from `prepare_bus_sleep` it goes back to `repeat_message`, so a keep that begins
as the last remote request times out still holds); one whose network is asleep is left there, and
the bit wakes nothing later. It is how a node holds the
networks that are awake without waking the others.

`requesters` names a node-internal signal (not persisted, written by no FB, read by an FB on the
comm thread's core) of two `u32` fields, `lo` and `hi`. Every comm pass the comm thread publishes
into it the nodes of `[nm]`'s cluster whose NM frames request the network: each remote node whose
last NM frame, heard within `timeout_ms`, did not carry the ready-to-sleep bit, and this node while
it requests the network (a request, a hold, the demand or its keep: `comm/nm` `requesting`, when its
own frames lack the bit). Bit n of `lo` is NID n, bit n of `hi` NID 32 + n. A `[[nm_bus]]`'s
`requesters` does the same for its cluster. NID 0 and a NID of
64 or more are not reported, nor a node heard while 32 others are, each within `timeout_ms`. A frame without the bit counts as a request, as this NM sends it: a
node that does not request the network sets the bit, in `repeat_message` too. In a system, `nm_requesters` on a `[[node]]` is a list, a signal per cluster in `nm_demand`'s bit order (`""` for none): the first lowers to `[nm]`'s, the n-th after it to the n-th `[[nm_bus]]`'s.

`wakes` names a signal of the same kind, of two `u32` fields. Every comm pass the comm thread
publishes into the first the network's wakes since start, counted as it leaves `bus_sleep` or
`prepare_bus_sleep` for this node's request, hold or demand or for a received NM frame (a `keep`
wakes nothing), and into the second the latest wake's active waker: this node's NID with bit 8 set
when it woke the network, else the NID of the first frame since the wake that carried the active
wake-up bit with bit 9 set, 0 while none has (`comm/nm` `woken_by`, `waker_own`, `waker_named`). A `[[nm_bus]]`'s `wakes` does the same for its cluster, and `nm_wakes` on a
`[[node]]` lowers as `nm_requesters` does.

A node with a `demand` also gets `sig.nm_sleep_ms`, a fixed array with an entry per NM instance in
the demand's bit order: `repeat_ms + timeout_ms + wait_sleep_ms` as that instance runs, defaults
included. It is the NM part of the sleep bound an FB judges its networks by
([vehicle-power.md](vehicle-power.md), S11).

In system_full h735_node, the power master, writes `NmDemand` with both fields from the mode and its
reasons (can_net is bit 0, canfd_net bit 1); h755_node and h723_node request their network by an internal
`NmDemand` their FB writes from the mode frame they receive ([vehicle-power.md](vehicle-power.md),
tables B and C). h735_node reads `NmHeard` for the remote reason: the connected unit (NID 0x14)
requesting can_net. Its `[[nm_bus]]` on canfd_net publishes `NmHeardE`, and the master sends both in
PowerStatus and names from them the nodes keeping a network it released ([vehicle-power.md](vehicle-power.md), S11). From `NmWoke` and `NmWokeE` it keeps the wake record ([vehicle-power.md](vehicle-power.md),
"The wake record").

### A gateway on several clusters (`[[nm_bus]]`)

A gateway whose other route bus is an NM cluster too runs one more `NmModule` per such bus, beside
`[nm]`'s on the telemetry bus: `[nm].node` in that bus's cluster, its NM frames read in that bus's
drain and its own sent on that bus's channel. sysgen writes one `[[nm_bus]]` per cluster from
system.toml (`[bus.<name>.nm]`); the keys are `[nm]`'s, less `node` and `enabled`:

```toml
[[nm_bus]]
bus   = "can1"         # a route bus of this gateway, not the telemetry bus    REQUIRED
alive = 0x511          # an id (default: peers base + [nm].node)
peers = [0x500, 0x53F]
msg_cycle_ms = 1000
timeout_ms   = 3000
requesters   = "NmHeardE" # optional: as [nm]'s, for this cluster, a signal of its own
wakes        = "NmWokeE"  # optional: as [nm]'s, for this cluster, a signal of its own
```

`alive` is an id, never a DBC name: the DBC loom2v reads is the primary bus's. Its range is 11-bit,
and a route onto that bus landing in it is refused, since every receiver there reads the range as NM.

What the gateway sends onto that bus — a route's forward, a routed DoIP exchange — waits for that
bus's instance to be awake, as a forward onto the telemetry bus waits for `[nm]`'s. A routed DoIP
exchange there HOLDS the instance up while it is in flight (`hold`, the source the diagnostic
server is for `[nm]`), so for an instance with `request = false` a tester reaching a node behind
the gateway wakes that network. sysgen writes no `request`, so a generated gateway requests every
cluster it is in from boot, as it requests `[nm]`'s, unless it has an `nm_demand`; those networks
sleep once the gateway releases them and the other members do. The `nm` shell command answers each instance on a line naming its
bus, and `nm req` / `nm rel` act on all. Each cluster sleeps on its own: waking one does not wake
the other (sleep bridging is not built; the options are in the draft
[vehicle-power.md](vehicle-power.md)).

The legacy host path (`nm_can.Link`, a pull-model Transport binding) is configured per
network as `[nm.<bus>]` (node_id/tx_id/rx_lo/rx_hi/...), which `cfg2v` turns into
`gen.nm_<bus>_*` constants — both shapes coexist in one file (`[nm]` scalars are the module
bindings; `[nm.<bus>]` sub-tables are the legacy per-net blocks).

`cfg2v` turns this into `gen.nm_can0_*` constants, so an app builds the binding's
`Config` and the state machine's `Timings` straight from generated values — no
hand-written ids or timers:

```v
mut link := nm_can.Link{
    cfg: nm_can.Config{
        node_id:  gen.nm_can0_node_id
        tx_id:    gen.nm_can0_tx_id
        rx_lo:    gen.nm_can0_rx_lo
        rx_hi:    gen.nm_can0_rx_hi
        pn_local: gen.nm_can0_pn_local
    }
    sm: nm.Nm{ cfg: nm.Timings{
        msg_cycle_us:  gen.nm_can0_msg_cycle_us
        timeout_us:    gen.nm_can0_timeout_us
        repeat_us:     gen.nm_can0_repeat_us
        wait_sleep_us: gen.nm_can0_wait_sleep_us
    } }
}
```

## Verify

```sh
v test comm/nm comm/nm_can   # state machine + the NM↔CAN binding (deterministic)
v run cmd/nm_demo            # two nodes on vcan0: real NM frames, hand-off, sleep
```

The unit tests cover the state machine + timers (`comm/nm/nm_test.v`,
`REQ-NM-001..004, 006..008, 014`), and the frame codec + on-wire binding
(`comm/nm/frame_test.v`, `comm/nm_can/nm_can_test.v`, `REQ-NM-005, 009..013`);
`make trace` links them via `@verifies` tags. The demo drives the **real**
binding over `vcan0` — bring the interface up first with `sudo make vcan` (works
whether vcan is a module or built into the kernel, e.g. WSL2).

## Traceability

| layer | artifact |
|---|---|
| requirements | `requirements/nm.toml` (`REQ-NM-001..014` → `SYS-REQ-NM-001` / `LIFE-002`) |
| design | this document (state machine + frame) |
| config | `ecu.toml` `[nm.<bus>]` (timer values, ids, byte offsets) |
| verification | `comm/nm/nm_test.v` (state machine) + `comm/nm/frame_test.v` (frame codec) + `comm/nm_can/nm_can_test.v` (on-wire binding) — all `@verifies`-linked |

## Not yet

The **NM↔CAN glue** (`comm/nm_can` + `cmd/nm_demo`) is in place. The mapping to the
ECU lifecycle is one field, `Demand.network_busy = nm.awake()`: while any node needs
the bus NM stays awake and the ECU holds Run; once the cluster times out NM sleeps
and the ECU sleeps; an incoming NM frame wakes NM, which wakes the ECU. That is
verified across init→run→sleep→wake on the host in `ecu/handoff_test.v`
(REQ-ECU-003/004), but no generated image feeds NM into the lifecycle yet: on a
target NM drives sleep on its own, and lifecycle step 3 wires the two together
([lifecycle.md](lifecycle.md)).

The `comm/nm_can` `Config` + `nm.Timings` are now generated from `ecu.toml` by
`cfg2v` (`gen.nm_<bus>_*`, see Configuration above). Remaining: a full ECU app
example running the Conductor, NM, and partitions together end-to-end.

## NM-gated transmission (REQ-COM-007)

While the state machine reports `bus_sleep`, the node transmits NOTHING: the
generated comm loop computes `nm_up := g_nm.awake()` once per pass and every
producer — cyclic signal tx, telemetry, the trace and shell drains, the
cross-core forwarders — gates on it. NM's own drain is exempt (the state
machine owns its wire behaviour, and nothing needs to go out in sleep anyway:
the wake path is `request()` or a peers-range rx). Two consequences worth
knowing: a shell/trace response caught by sleep stays queued in its module and
goes out after wake (the ISO-TP link does not tick while gated), and
last-is-best semantics mean wake resumes with CURRENT values — no stale-frame
flush. Frames already in the CAN controller's transmit FIFO are not withdrawn: on a bus where
nobody acknowledged them the controller keeps retrying them in `bus_sleep`, and they go out when
another node appears. Bench: release → total bus silence within one wait-sleep interval;
peers frame → everything resumes. `examples/linux_two_core`'s test checks the same on a PC, in CI,
the network released and requested by an FB on the second core.

