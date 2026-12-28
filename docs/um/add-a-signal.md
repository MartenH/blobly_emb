# How do I add a signal?

A signal is a typed value flowing between two **endpoints**. An endpoint is a partition
or a bus — and that's all you say; the generator derives the transport from the topology:

| `from` → `to` | derived transport | you'll see in gen/ |
|---|---|---|
| same partition, same thread | struct cell in the thread state | `st.cell_<name> = outp...` |
| bus → partition | COM decode → IOC cell | `C.ioc_get(n, ...)` in the wrapper |
| partition → bus | IOC cell → cyclic tx in the comm loop | `C.ioc_pub(n, ...)` + a producer |
| satellite partition → bus/partition | **satellite → owner channel** (cross-core) | `C.xcore_pub_n(...)` / `C.xcore_poll_n(...)` |
| owner partition or bus → a satellite FB's `reads` | **owner → satellite channel** (cross-core) | `C.xcore_opub_n(...)` / `C.xcore_down_read(...)` |

A signal between FBs of one node may leave `from` and `to` out: they then follow the FB that writes
it and the FBs that read it, so moving an FB to another core is its `thread` line alone
(REQ-INV-007; what a moved FB can and cannot do is [fb-placement.md](../fb-placement.md)). A bus or
`io` endpoint is always written. Written ones are checked against the FBs: a `from` naming another
partition than the writer's, or a `to` no reading FB is in, is refused, naming both.

## 1. Declare it

```toml
[[signal]]
name   = "Workload"            # PascalCase (a bus signal: the DBC name); becomes `sig.Workload`
fields = { v = "u32" }         # the APP-facing struct: field NAME = V type
from   = "app"                 # partition or bus name
to     = "can0"
```

Comments go ABOVE the block, never inside it (vlang/v#27684).

The name is PascalCase for a signal no bus carries. A signal on a CAN bus is named exactly as in
the DBC, whatever its spelling. A signal on an eth bus has no DBC: its name is the one listed in
its `[[frame]] signals`, and any identifier is accepted (PascalCase is the convention). Either way the FB sees it snake-cased (`Workload` → `inp.workload`),
and two names that snake to the same field are refused
([fb-programming-model.md](fb-programming-model.md#names)).

### What `fields` is (and isn't)

`fields` defines the **V struct your app code sees** — nothing about the wire. Field
names are yours to choose; each entry becomes a typed struct field in `sig/`:

```v
pub struct Workload {      // fields = { v = "u32" }
pub mut:
	v u32                  // handler code: outp.workload.v = ...
}
```

A signal with `fields = { n = "u32", acc = "u32" }` is a two-field struct
(`outp.m4_count.n`, `.acc`). Prefer a descriptive name over `v` (`speed_kph = "u16"`).
On a signal received from a bus, `status = "RxStatus"` and `lost` are the bridge's — its
receive status and E2E lost-frame count ([communication.md](../communication.md)) — and a
`valid` field is refused there. Received from CAN it has one other field, its value: each DBC signal
you read is a `[[signal]]`, and a second value field is refused.

The **wire layout is the DBC's job**, matched by NAME: when an endpoint is a CAN bus, the
signal name must be a DBC signal, and the DBC says where its bits live. (On an eth bus there
is no DBC: the signal is listed in an eth `[[frame]] signals`, which derives the layout —
[../someip.md](../someip.md), `examples/host_someip`.) In DBC terms a
signal may start at any bit, span byte borders, be Motorola or signed, and scale, and a frame
may carry as many signals as fit. The PC and the boards pack and unpack it with the same
generated code (`gen/dbc_gen.v`), so what runs in the sim is what runs on target. The one
thing refused is sending a multiplexed signal (`m<N>`) under another page: send its
multiplexor too, or give that a `GenSigStartValue` of `N`. Sent with its multiplexor, it is packed only
in the frames whose multiplexor selects it.
A signal on the wire is one value field, whatever its type. Several value fields hit the
wire only where the frame is laid out in lanes — one u32 lane
per field (up to 16 of `u32`/`u16`/`u8`/`bool`), `DLC ≥ 4 × lanes` with every lane SG-owned, checked. Past 2 lanes the
frame is FD-sized and waits for the FD comm owner — see
[move-data.md](move-data.md) for the full lane contract.

## 2. Wire it to an FB

The reader/writer is declared on the handler, and the generated `ports` structs grow a
field named after the signal:

```toml
[[fb.handler]]
name      = "on_100ms"
period_ms = 100
reads     = ["LoadCmd"]        # -> inp.load_cmd (sig.LoadCmd)
writes    = ["Workload"]       # -> outp.workload (sig.Workload)
```

In the app handler you just touch the port:

```v
pub fn (mut l LoadSlow) on_100ms(inp ports.LoadSlowIn, mut outp ports.LoadSlowOut) {
	outp.workload.v = burn(inp.load_cmd.iters)
}
```

`make gen` regenerates `sig/`, `ports/`, and the wrapper glue. Nothing else to write.

## CAN bus endpoints need the DBC

If `from` or `to` is a CAN bus, the signal is on the wire: its **name must be a signal in
the example's `bus.dbc`**, which supplies the CAN id, DLC, and layout. (An eth bus takes
the signal from its `[[frame]] signals` instead — [../someip.md](../someip.md).) Add the DBC
message first (see [add-a-frame.md](add-a-frame.md)).

The ThreadX target has rules of its own (loom2v enforces them loudly):
- a tx signal is written by exactly ONE FB (the IOC cell is single-writer) and read by none,
- everything rides the comm thread's buses: `[telemetry] bus`, and those a `[[route]]` crosses;
  a frame with a COM receive check (deadline, E2E, SecOC) is received on `[telemetry] bus`,
- a received signal that crosses to its FBs as a whole struct (a status, a lost count, a value
  wider than 32 bits) is read from one FB thread; any other from as many as you like. A thread that
  reads two or more signals of the frame reads them together, in a cell of its own, and does not
  count.

**What the DBC match covers.** The signal's **name, layout, and transmitter** are
enforced against the DBC: the name must be an `SG_`, the fields must match its
width/signedness/payload, and the `BO_` sender must be the producer. What is *not*
derived from the DBC is **who receives** it — the `SG_` receiver (RX) node list is
informational. Consumers come from which FBs `read` the signal, so in a multi-node
system the RX list need not equal the reader nodes; `syscheck` only checks that any
node the DBC names (`BO_` sender or `SG_` receiver) is a real `BU_` node — no
dangling references.

*Why not enforce it?* Who consumes a signal is a **node-local software fact** (an FB
read), and adding or dropping a reader is a node-internal change. If the RX list
were load-bearing, that internal edit would force a matching edit to the **shared,
system-owned DBC** — breaking "a node stays developable in isolation." Everything
that affects the wire or the wiring (layout, transmitter, a consumer with no
producer or on the wrong bus) is already checked, so the RX list would add
bookkeeping, not safety. See [system-from-nodes.md](system-from-nodes.md).

## Cross-core signals

Nothing new to learn: give `from` a partition that lives on another core (one declared
with `image =` or `external = true`) and the generator gives it a channel in the memory
both cores see — one word for a signal of up to 4 bytes, a ring above that — instead of an IOC cell. The other way
works the same: a signal produced on the owner (an owner FB's output, or one received from
a bus) that an FB on a generated satellite (`image =`) lists in its `reads` gets an owner →
satellite channel. Readers come from the FBs' `reads`, not from `to`, so an owner FB and a
satellite FB may both read it. Constraints: up to 64 bytes, as on one core (the
fields are packed; the signals of one received frame cross together, as one channel); to a bus, `DLC ≥ 4 × fields` with the full lane contract
of [move-data.md](move-data.md), only the types the comm thread encodes (`bool`…`i32`), and
3+ lanes waits for the FD comm owner. A satellite FB reads a parameter like any input (its own
channel, restored before the satellite starts), and writes a persisted signal as an owner FB does
(the owner's journal keeps it), owns a fault, and reads or writes an io point. Not generated on a
satellite yet: an eth endpoint — [../fb-placement.md](../fb-placement.md) has the matrix. See [add-a-core.md](add-a-core.md) and [../multi-image.md](../multi-image.md).

```toml
[[signal]]
name   = "M4Count"             # DBC signal in M4LoadFrame
fields = { n = "u32", acc = "u32" }
from   = "m4"                  # satellite partition -> xioc slot, owner transmits
to     = "can0"
```

An owner FB that reads a satellite's signal gets it unpacked into its `In` struct. A
satellite signal no FB reads still gets its slot — that's for platform C readers.

## Verify

```sh
make gen && git diff sig/ ports/ gen/    # the new cell/slot/producer appears
make                                     # target build
candump can0 | grep <id>                 # bus signals: watch the PAYLOAD, not just the id
```
