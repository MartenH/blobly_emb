# Communication stack (COM) — design

How signals get on and off the wire: PDU pack/unpack with **transmission modes**
(periodic / on-change), **PDU routing** (local delivery + gateway forwarding), and
**ISO-TP** segmentation (the basis for diagnostics). All config-driven, generated,
and no-alloc — the same recipe as the rest of blobly.

> Naming: we keep the generic/ISO terms (**COM**, **PDU**, **ISO-TP** = ISO
> 15765-2) and avoid the AUTOSAR module names. The PDU router is the **router**
> (not "PduR"); ISO-TP is **ISO-TP** (not "CanTp"); the scheduler is the **Loom**.
>
> For how COM fits with the FBs, the Loom, the IOC and diagnostics, see
> [architecture.md](architecture.md).

## The layers

```
   FB signals (module sig)                         pure values, physical units
        ▲ unpack            │ pack
        │                   ▼
┌─────────────────────────────────────┐  COM     signal ⇄ PDU; TX modes; RX deadline
│  rx: PDU → signals    tx: signals → PDU │
└─────────────────────────────────────┘
        ▲                   │
        │ deliver           ▼ submit
┌─────────────────────────────────────┐  Router  PDU ↦ destination(s):
│  local→COM │ gateway→bus │ →ISO-TP    │            local (COM), gateway (other bus), TP
└─────────────────────────────────────┘
        ▲                   │
        │ reassembled       ▼ segmented (PDU > one frame)
┌─────────────────────────────────────┐  ISO-TP  SF / FF+CF / FC; BS, STmin, N_* timers
└─────────────────────────────────────┘
        ▲                   │
        │ Frame             ▼ Frame
        driver (CAN / CAN-FD / LIN)  ── bus
```

A **PDU** (Protocol Data Unit) is the unit of routing and transmission. On CAN a
PDU maps 1:1 to a frame (a DBC message); its signal layout comes from the DBC.
Today's generated bus bridge already does the innermost path (rx decode → IOC, IOC
→ encode tx) on a fixed 10 ms tick — COM generalizes that into real TX modes and
RX monitoring, and the router + ISO-TP sit beneath it.

## 1. COM — signal ⇄ PDU, with transmission modes

The DBC gives the *layout*; COM config gives the *behavior* per PDU (frame). A message's id is
11-bit, or 29-bit where its `BO_` id carries the extended flag (bit 31): the host bridge and the
ThreadX comm thread both send it in that format and receive it only in that format, a standard and
an extended frame of one number being two frames. A new
`[[frame]]` section maps a DBC message to its COM treatment:

```toml
# rx PDU: unpack to signals, monitor a deadline
[[frame]]
name = "Powertrain"          # DBC message
bus  = "can0"
rx   = { timeout_ms = 200 }  # no frame within 200 ms -> signals go invalid

# tx PDU: send cyclically AND on change (debounced)
[[frame]]
name = "LampFrame"
bus  = "can0"
tx   = { mode = "mixed", cycle_ms = 100, min_delay_ms = 20 }
```

**TX modes** (per tx PDU):

| mode | sends |
|------|-------|
| `cyclic` | every `cycle_ms` |
| `event` | when a contributing signal changes, debounced by `min_delay_ms`, repeated `repeat` × `repeat_ms` |
| `mixed` | both: cyclic heartbeat + immediate on change |
| `triggered` | only on an explicit `trigger` — not offered in a config yet: no generated code calls it (REQ-COM-004) |

A `cyclic` PDU keeps its period on average. The bridge looks at its PDUs once a pass, so a send is up to a
pass late; the next one is timed from when that send was due, not from when it went out. A send late by half a
period or more (the bus was silenced, the transmit path full) starts the period again, so two frames never
follow each other closer than half a period. A `mixed` PDU's heartbeat runs from its last send, whatever caused it.

**RX deadline monitoring** (per rx PDU): if no frame arrives within `timeout_ms` — counted
from bridge start, so a sender absent since boot times out too — the signals are published
once with value zero and, where the signal declares one, `status = .timeout`.

**Receive status** (per rx signal, opt-in): `fields = { kph = "u16", status = "RxStatus" }`
gives the FB what the bridge last learned — `never_received` (the zero value: nothing
yet), `ok` (a good frame), `timeout` (the deadline passed), or `integrity` (the newest
frame failed its E2E CRC or SecOC check; value zero). An E2E repeat is a duplicate, not a
fault, and publishes nothing. On an E2E-protected frame, `lost = "u16"` (or `u32`) adds
the count of frames the sequence counter showed not received intact (a CRC-failed frame
counts, as in AUTOSAR E2E) — monotonic, wrapping; diff it. It is **required** on every
received signal of an E2E frame that reaches the application, CAN and SOME/IP alike: the
verdict for a gap is `ok` (the value is valid; only the gap is news), so the counter is the
only way the FB hears that frames went missing (REQ-E2E-002), and generation refuses a
signal without it (#334).
An FB that reads several signals of one CAN frame gets them from one reception: they are handed to
its thread as one value, with the status and the lost count in it once (REQ-PLACE-015,
[multicore-perf.md](multicore-perf.md)). Nothing is configured, and the FB's inputs look the same.
The bridge owns `status` and `lost` on a received signal (a `valid` field there fails
generation); on an internal signal they are ordinary fields an FB may forward. See
[diagnostics.md](diagnostics.md) §3.2.

### Queued signals

A signal carries its **latest value**: a frame that arrives before the last one was read replaces
it, and a handler sees whatever is newest when its period comes round. That is right for a speed.
It is wrong for a command or a button edge, where two arrivals are two things to do. Such a signal
is declared an **event** by giving it a queue, and its reader is a handler that runs on it:

```toml
[[signal]]
name   = "Command"
fields = { steps = "u16" }
from   = "can0"
to     = "front"
queue  = 16                   # 1..64: how many may wait for the handler

[[fb.handler]]
name  = "on_command_received"
on    = "Command"             # in place of period_ms
reads = ["Command"]
```

**What it does.** Every frame carrying the signal, and every `send()` an FB makes on it, is one
event. The handler runs once for each, oldest first, with that event as its input. The FB's side is
in [um/fb-programming-model.md](um/fb-programming-model.md); a running example is
[`examples/service`](../examples/service/) (its `Dispatcher` and `Worker`).

**When the queue is full**, the event being sent is dropped and those waiting are kept, so what the
handler does see is unbroken up to the gap. The number dropped is stamped on the next event that
gets in, and the handler reads it as `<signal>_lost` with that event. A loss is therefore known at
its place in the sequence, and only once a later event arrives. The queue also keeps its deepest
fill, for choosing the depth: on a target, `g_evq` in the image is every queue's storage, and the queue at
word `evq_off_<signal>` (a constant in `gen/loom_gen.v`) is `head, lost, peak, tail`, then the slots.

**When it runs.** On the next pass of the FB's thread: a pass is 1 ms on the host and
`[target] tick_ms` on ThreadX, and nothing wakes the thread earlier. (The host's bus bridge
reads its CAN channel every 10 ms, so there a frame waits for that first, and the queue must hold
what arrives in between. On ThreadX the CAN interrupt wakes the comm thread.) One pass runs the handler at
most `queue` times, so a sender that never stops cannot keep the periodic handlers beside it from
their turn.

**Work that takes longer than a period** belongs in a *service* instead of a handler: application code
on a thread of its own, which an event wakes at once ([service-threads.md](service-threads.md)). It
reads the queue without `on`, since every queue it reads wakes it.

**Why it is one feature and not two.** Trigger and queue could be chosen apart, as in AUTOSAR. A
trigger on a latest value would run once for an unknown number of arrivals, and a queue read on a
period would hand the handler no event, or several, which is a second way of reading ports. Tied
together, one run has one event, and every handler still takes `(inp, mut out)`.

**How it is built.** One ring per signal (`boards/common/evq.h`), in static memory sized by the
declaration. The memory is the platform's, as a latest-value cell's is: one arena behind `comm/evq`
(on the host part of the shared IOC region in `osal/osal_native.c`), and each partition's generated
code holds only the queue's place in it. One thread writes each field, with plain 32-bit loads and
stores and barriers, so neither side waits for the other and the same code runs on every board and
on the host. A head and a tail that no push and take could have left (a bad write into the ring)
name no slot: what was waiting is given up, each side puts right the one it writes, and the next
event says that something was lost. Where the sender and the reader sit on two cores' images, the
ring is in the sender's shared window and what the reader has taken is noted in its own
([xcore.md](xcore.md) "Event queues"); the declaration, the ports and the handlers are the same, and
moving an FB between the cores changes none of them. An FB's events are held in its `Out` port until
the handler returns, then queued together, like every other output.

**What generation refuses**, each with the reason:

- two threads sending one queued signal, two readers taking it, or a periodic handler reading it;
- an event over 64 bytes, or a handler whose queued signals hold over 256 bytes of events together
  (they wait in its `Out` port, which every run clears);
- a received frame with a deadline, E2E or SecOC: their verdict is a status, which an event has no
  place for;
- a `status`, `lost` or `valid` field, `persist`, `retain` or `nvm_id`: they describe a
  latest value. For the same reason a live `[[did]]`, a fault's signal, a display field or a route
  cannot name a queued signal;
- a `[[fault]]` test, a routine or a persistent signal in a handler that runs on events: each of them
  is counted or checked against a period.

- between two cores: an end in a hand-written satellite (`external = true`), a queue from one satellite
  to another, and one a `[[service]]` on the other core would read, since a queue wakes nobody across
  the cores (a buffer pool does: [service-threads.md](service-threads.md)).

**Not built yet:** a queue sent onto a bus or received over SOME/IP,
one declared in a `system.toml`, and an early wake of an FB's thread. While a tester has
reception switched off (UDS 0x28), frames bring no events.

### How a received value is unpacked

`dbc2cfg` writes each signal's bytes out as shifts, one term per byte, so nothing on target walks a
frame bit by bit. The scaling, raw * factor + offset, has three spellings, and `tools/candb`
`decode_with` picks the cheapest one that gives the field exactly the value 64-bit float gives:

| accessor | taken when |
|---|---|
| `_raw` | factor 1 and no offset, and the field holds every raw value: no float at all |
| `_phys32` | the signal has at most 16 bits, and 32-bit float gave the field the same value for every raw one, tried while generating |
| `_phys` | every other signal: 64-bit float, which the S32K358's and the Cortex-M4's FPUs do not have, so it runs in software there |

A decimal factor on an `f32` field usually keeps `_phys`: 32-bit scaling ends one step beside the
value for some raw values. A signal wider than 16 bits with a scale keeps it too.

### Sent values outside the signal range

A value an FB sends is **saturated** to its DBC signal's declared `[min|max]` and to what the
signal's bit width holds, never wrapped into the bits (#306). `comm/com` `encode_raw` is the one
rule, and `tools/candb` `encode_lines` the one place that emits the call to it with the signal's
bounds (`raw_range`): every generated `<frame>_<signal>_set` (`tools/dbc2cfg`) is built from it, which
the host bridge and the ThreadX comm thread both send through (`tools/loom2v` gen_tx.v, one function
per frame for either) — and so is a ThreadX gateway's signal route, which
decodes the forwarded value and re-encodes it (a frame route forwards its payload as it is: those
bytes are not the gateway's values). So the host bus bridge, a gateway's signal route and the target
put the same bits on the wire for the same value. The value is rounded half away from
zero to a raw step first, then held to the range in raw steps (the declared ends converted
exactly, on the decimals the DBC wrote, with ceil and floor, so an end off the raw grid is never
passed); `[0|0]` declares no range and leaves the width. ±inf go to the nearest end, and NaN, which carries no value, goes out as raw 0 brought into
the range. A value the signal's **VAL_ table names** outside the range — `255 "SNA"` on a `[0|250]`
signal — is sent as itself and not counted: it is the database's own way to say "no value", and a
gateway forwarding it must not turn it into a plausible one. A range no value fits (minimum above
maximum, factor 0, nothing inside the width) is refused by loom2v on a signal a node sends or a
route re-encodes, and only warned about by dbc2cfg, which cannot tell a sent signal from a received
one. At 64 bits the top, 2^64 - 1, is the f64 2^64, so a value rounding there is that end; past
2^53 an f64 holds every other integer only to its precision. Ethernet events need none of this: a
SOME/IP field is written at its declared type's own width, with no scaling and no DBC range.

Each value that had to be moved is **counted**, once the frame carrying it is accepted by the
channel (a value rounded onto an end is not: 100.4 on a `[0|100]` signal of factor 1 goes out as
100, which the rounding gives anyway). The count is a saturating u32 per encoding context, and the
node exposes it through a `[[did]]`:

```toml
[[did]]
id             = 0x0120
tx_saturations = true   # 4 bytes, big-endian: sent values saturated since start
```

A DID, because that is where a node's state is read from outside it today — by a tester, on the
bench, from the fault memory's snapshots (a `freeze` may name it) — on both owners, with no FB code
and no extra bus traffic; a saturation is the FB sending a value its own bus contract forbids, which
the FB cannot be told about usefully at the moment it writes. The host bridge that serves the
node's diagnostic connection counts the values it encodes; a host node whose sent signals ride
another bus's bridge is refused with the DID (each bridge counts its own, and the DID reads one).
On a target the comm thread encodes everything and serves the DID; a value a word cannot hold (a
float, a 64-bit integer) reaches it as the signal's whole struct, never truncated before its range is
checked. A satellite's is refused there: its window carries a sent field as a u32.

blobly_net's encoder (`blobly/candb` `raw_from_phys`) agrees with this bit for bit on every value
this sends unchanged — inside the declared range, the rounding at both ends included — and at the
width's ends of a signed signal and the top of an unsigned one. It does **not** hold a value to the
DBC range, deliberately: a tester has to be able to send an out-of-range value to test the receiver
of one. One difference is a defect there: a negative value for an unsigned signal wraps to its
maximum (blobly_net#415).

### Initial values

A PDU goes out as soon as it is due, not once every one of its signals has been published: on the PC
and on a target alike a `cyclic` or `mixed` frame goes out from boot (#399), and an `event`
one, which says that something happened, once any of its signals has a value. So every signal of a PDU a node sends starts at an **initial value**,
as AUTOSAR COM's signal init value does, and the frame is built over it:

- the DBC's `BA_ "GenSigStartValue" SG_ <id> <signal> <raw>;` where the signal declares one — a RAW
  value, which must be a whole number inside the signal's raw range (`raw_range`), or a value its
  VAL_ table names (an "SNA"), which the send rule above sends as itself. Anything else is refused
  when the node is generated. A file-wide `BA_DEF_DEF_` default is not a declaration: editors
  write `BA_DEF_DEF_ "GenSigStartValue" 0;` into almost every file, which as a declaration would
  refuse every signal whose range excludes 0;
- otherwise the physical value nearest 0 inside `[min|max]` — 0 itself where the range holds it.

`tools/candb` `init_raw` is the rule, through `encode_raw` like every sent value, and
`init_payload` the message's bytes (a multiplexed message: the signals its multiplexor's initial
value selects — the page is fixed at generation, so a node that publishes another selector gets that
page's unpublished fields from the initial page's bits; no example sends a multiplexed frame). Every
signal of a sent message must be able to hold one: a range with no value in it, a signal reaching past
the DLC, or a refused start value on any page fails generation, a spare signal the node never writes
included. loom2v emits those bytes in ONE place, `pdu_init_lines`, at the start of every frame
either owner builds, before any published field
is written over them. (A gateway's signal-route frame needs none: generation refuses one with a
signal no route fills, and a frame route forwards its payload as it is.) A target encodes a cell only once the FB has published it
(`ioc_get_ever`): until then the cell holds the slot's zero, which is not a value. An initial value
is never counted as a saturation.

### A value under input/output control

Where a `[[did]]` declares a `control` (0x2F, [diagnostics.md](diagnostics.md) §3.1) and a tester
holds it, the producer that encodes the signal substitutes the tester's value for the FB's before
the encode, in the frame's own function (gen_tx.v `tx_frame_fn`, the one place a frame is built, on
the host bridge and the comm thread, for an owner FB's signal and a satellite's): the field written
over what was read, before its `_set`, in the frame alone. This runs on the thread that serves the diagnostic server —
the comm thread, or the `[isotp]` bus's bridge — which also holds the control, so nothing crosses a
thread; the FB keeps writing its cell or channel and never sees the override. While a control is
active the frame goes out with its value even before the FB's first publish. The value is inside
the DBC range and on its grid (generation takes the control's bounds from it and refuses a scaling
that leaves a whole value between two raw steps, field values at raw steps its f64 conversion could round to a neighbour, and a
multiplexed signal or a multiplexor, whose page the encoder does not set), so `encode_raw` never
saturates nor rounds it and
`tx_saturations` never counts it; E2E and SecOC stamp the frame after the substitution, and a
control set or returned is a payload change, so an on-change or mixed frame goes out at once.

This replaces the bridge's unconditional 10 ms send: each PDU runs its own little
TX state machine (last-sent timestamp, change detection, repeat counter), all
generated as a static per-PDU table + a shared stepping routine (no-alloc).

## 2. Router — PDU routing & gateway

Between the driver and COM sits a routing table: for each PDU, where it goes.

```toml
[[route]]                              # gateway: forward a PDU bus→bus, unchanged
from = { bus = "can0", frame = "WheelSpeeds" }
to   = { bus = "can1" }                # optional `id = 0x...` to remap on the way out
```

Three destination kinds:

- **local** → up to COM (unpack to signals). The default for any frame named in a
  `[[frame]]`/signal; what the bridge does for its own signals.
- **gateway** → ✅ **done.** re-transmit the raw PDU on another bus (optionally a
  different id), **never decoded**. The source bus's bridge gets the destination
  channel, and on rx of the routed id forwards the frame directly (drop-free,
  immediate). The `gateway` example forwards `WheelSpeeds` `can0`→`can1`; the test
  injects a raw frame on `can0` and asserts it reappears byte-for-byte on `can1`.
- **TP** → hand the PDU to ISO-TP for reassembly (diagnostics addresses) — already
  done as `[isotp]`.

*(Fan-out — one source to several destinations / also-deliver-locally — is a future
extension; today a route is one source → one destination.)*

## 3. ISO-TP — segmented transport (ISO 15765-2)

For PDUs larger than one frame: UDS requests and answers up to the connection's maximum message
length, `max_message` (8–4095 bytes, 520 when not configured). `[isotp]` is the
node's ONE connection — the transport of its diagnostic server, `[uds]` (§4); it carries only
ISO 15765-2's settings:

```toml
[isotp]
bus    = "can0"
rx_id  = 0x101      # Request   (DBC)
tx_id  = 0x102      # Response  (DBC)
functional_id = 0x7DF   # optional: functional requests (single frame)
bs      = 0         # flow-control block size (0 = the whole message)
stmin_ms = 0        # min separation time we request
max_message = 520   # optional: the longest message either way (8..4095)
```

The ids above are normal addressing on 11-bit ids; `ext = true` makes them 29-bit, and
`addressing = "normal_fixed"` states the node's address `sa` and the tester's `ta` in their place,
from which the 29-bit ids `0x18DA<sa><ta>` (requests) and `0x18DA<ta><sa>` (answers) derive.

What is implemented — normal addressing on 11- or 29-bit ids and normal fixed addressing (not
extended or mixed addressing), 8-byte frames by default and CAN-FD frames up to 64 bytes per
`[isotp] tx_dl` (any length received; every frame a CAN-FD frame on an FD bus), single, first,
consecutive and flow-control frames, N_As / N_Bs / N_Cr / N_Ar / WFTmax — and how it
behaves where the standard leaves the choice, is [can-tp.md](can-tp.md); the requirements are
[requirements/can-tp.toml](../requirements/can-tp.toml).

No-alloc: the link holds no buffer of its own — its owner gives it one reassembly and one
transmit buffer of `max_message` bytes, generated storage sized at build time, so a node pays only
for the maximum it configures. ISO-TP delivers a reassembled PDU up to **UDS**
(below), and blobly_net’s `uds` module drives it in the integration tests (the DBC
already carries `Request`/`Response`).

## 4. UDS — diagnostic services (ISO 14229)

A table-driven, no-alloc `Server` — the node's one, configured by `[uds]` — sits above its
transports (`[isotp]` on CAN, `[doip]` on a ThreadX target's Ethernet). The owner
hands it a reassembled request and ships the response it builds. Services:
`0x10` DiagnosticSessionControl, `0x11` ECUReset, `0x22` ReadDataByIdentifier
(several DIDs per request), `0x27` SecurityAccess — or `0x29` Authentication on a node with
`[uds] access = "authentication"`, which then answers `0x27` with 0x11 — `0x28` CommunicationControl, `0x2E`
WriteDataByIdentifier (on a parameter's DID through `comm/param`: validated, durable before the
answer — [diagnostics.md](diagnostics.md) §3.4), `0x2F` InputOutputControlByIdentifier (on a live
DID with a `control`: the output overridden where it is encoded, above), `0x3E` TesterPresent, and — where a fault memory is injected (`comm/fault`,
generated from `[[fault]]` in R4b) — `0x19` 01/02/0A, `0x14` and `0x85`; anything else →
`0x7F sid 0x11`.
Negative responses follow ISO 14229-1's evaluation order.

Which of those a node answers is its **service table**, `[uds] services` — absent, the
default set above; present, exactly its rows, each optionally narrowed to `sessions` and
gated on a `security` level, unlocked by 0x27 or 0x29 (0x7F / 0x33 in ISO 14229-1's order). Generation refuses a
row the build does not perform, so a table never claims a service that does nothing
([diagnostics.md](diagnostics.md) §3.1):

```toml
[uds]
s3_ms             = 2000      # session timeout (default 5000)
security_delay_ms = 1000      # 0x27 lockout delay (default 10000)

[uds.services]                # optional: absent = the default set
"0x10" = {}
"0x11" = { sessions = ["extended"] }
"0x22" = {}
"0x27" = {}
"0x2E" = { sessions = ["extended"], security = 1 }
"0x3E" = {}
```

The server starts in the **default session** and returns to it after `s3_ms` (default
5 s) without a request; every session request relocks security (re-entering the active one
included), and returning to default
re-enables communication. An application server has no programming session of its own — erase
and download live in the bootloader. On a ThreadX node with `[boot]`, `0x10 02` hands over to it
([bootloader.md](bootloader.md)); any other node refuses it. `0x11` is
answered first and performed once the response has left (on the host that resets the
*diagnostic* state; a ThreadX target's comm thread restarts the MCU once its controller has sent
the answer, flushing the NvM journal first and keeping the 0x27 state across the restart). `0x28` —
non-default sessions only (extended or programming), normal messages only (network
management is refused until NM is gated by it) — stops sending and/or decoding this bus's
application frames, and suspends their rx deadlines while reception is off so a
diagnostic command never looks like a comms timeout — on the host bridge and, since R5, a ThreadX
comm thread; on a node with a bus on each core, both buses' at once, asked for as "all networks".
Diagnostic traffic is never gated,
and neither is traffic a gateway routes between buses — that is not this ECU's own
communication. Only an owner that acts on `0x11` / `0x28` offers them (the generated
bridge does; DoIP and the bootloader's delegate answer serviceNotSupported). A connection with a `functional_id` also serves
functional requests (one single frame), answered on `tx_id`, with the negative responses a
functional request must not send withheld. The plan these belong to is
[diagnostics.md](diagnostics.md).

`0x27` (extended or programming session, physical requests only) unlocks the levels the `[[did]]`
gates name: requestSeed `27 2L-1` returns a 4-byte seed, sendKey `27 2L` checks the key
against that one seed, which a wrong key spends. After `security_attempts` wrong keys
(default 3) the answer is `0x36` and no seed of that level is issued for `security_delay_ms`
(default 10 s, `0x37`; another level's seed is not delayed). Each level's wrong keys since its last correct key survive an ECU reset, so a
reset after a wrong key costs the delay too, while a reset after a correct key or a boot unlocks at
once; on a target they survive a power cycle as well, kept in the node's NvM journal (one record,
written only when it changes, before the answer reporting it is sent — at most `security_attempts`
writes per level until a correct key, so a stream of wrong keys cannot fill the journal — a node
that performs 0x27, or 0x29, must declare `[nvm]`, [diagnostics.md](diagnostics.md) §3.1). Seeds and keys come
from an injected `uds.SecurityOps`, so the stack fixes no key algorithm; a node with
`[uds] access = "authentication"` unlocks the same levels with `0x29` instead (ISO's ACR with
Ed25519 against per-level public keys, `comm/udsauth`; [diagnostics.md](diagnostics.md) §3.1
"Authentication (0x29)"), and 0x27 is not served there; the generated host
bridge injects `uds.ReferenceSecurity`, blobly_net's reference key (each seed byte XOR
0xFF) — a SIM key, not a secret. A target image injects the board's (with UDS on the
target, rung R2).

DataIdentifiers come from `[[did]]` — a constant, a **live signal** (read from the
IOC each tick and encoded big-endian), or a writable RAM cell:

```toml
[[did]]
id = 0xF190; ascii = "BLOBLY-OVERSPEED-01"   # constant (19 B -> multi-frame read)
[[did]]
id = 0xF1A0; signal = "VehicleSpeed"          # live: current km/h via the IOC
[[did]]
id = 0xF1AA; writable = true; bytes = "00 00" # RAM (write then read back)
[[did]]
id = 0xF1AB; bytes = "00"; write = { session = ["extended"] }   # gated write
```

`read` / `write` take `{ session = [...], security = N }`: the sessions the access is
allowed in (default / extended / programming / safety; absent = every session) and the
security level it needs (1..8, unlocked by 0x27 or 0x29; absent = none). A DID not allowed in
the active session is answered as unsupported (`0x31`). A server holds at most 16 DIDs of
at most 32 bytes each, checked at generation.

The protocol logic lives in `comm/uds` (unit-tested); the generated bridge fills
the DID table and refreshes signal-backed DIDs. So a tester can read a live bus
signal — or any FB output — straight over diagnostics.

## Faults and DTCs

An FB tests; the platform keeps the DTC ([diagnostics.md](diagnostics.md) §3.3). A `[[fault]]`
names the DTC, the handler that tests it, and how its results are debounced:

```toml
[[fault]]
name     = "EngineOverRev"
dtc      = 0x021900                    # 3-byte DTC
from     = "EngineMonitor.on_10ms"     # the handler that tests it
debounce = { kind = "counter", fail = 6, pass = 3, inc = 2, dec = 1 }  # or { kind = "time", fail_ms, pass_ms }
enable   = ["IgnitionOn.on"]           # bool fields the handler reads: false = not counted
confirm  = 1                           # failed operation cycles to confirm (default 1)
aging    = 2                           # passing cycles to age out (default 0 = never)

[fault_memory]
cycle = "IgnitionOn.on"                # the operation cycle (bool, received on the diag bus)
```

The **counter** debounce is shaped like AUTOSAR DEM's: one counter rises by `inc` per failed
result and falls by `dec` per passed one (both default 1), qualifying failed at `+fail` and passed
at `-pass`. It **accumulates** across reversals by default, so an intermittent fault — failing two
dispatches in three — still drifts up and qualifies; `jump = true` resets it on a reversal instead
("`fail` in a row"). `fail = 1` means one failed result is the verdict, so it jumps by default:
an accumulating counter healed down to −`pass` would need `pass + 1` failures to reach +1, and an
event like a lost gap could never qualify. The **time** debounce needs `fail_ms` / `pass_ms` of
continuous results.

The FB gets a `fault` field on its Out port and writes the **current** result every dispatch —
`out.fault.engine_over_rev = .failed` / `.passed` (untouched = `.not_tested`) — and keeps no latch:
reporting is one-way. The generated Loom debounces it on the FB's own thread right after the
handler and publishes the debounced state and counters in a cell per FB; the diagnostic bridge
owns the fault memory (`comm/fault`), keeps each DTC's ISO 14229-1 status through operation cycles
(confirmation, pending, aging), and answers `0x19` 01/02/0A, `0x14` and `0x85`. A clear reaches the
FB's thread as a new generation in a control cell, so its debounce restarts. On a ThreadX target
(R6's first step) the ThreadX comm thread owns the memory and the two cells ride the byte IOC; there
the operation cycle is NM's wake -> bus sleep, or `[fault_memory] cycle = "power"`; the memory is
persisted in the node's NvM journal with snapshots and extended data, and signal-status faults
(below) run there too — docs/diagnostics.md §3.3.

A fault can also be raised by a received signal's **status** — no FB code, the diagnostic bridge
(on a ThreadX target, the comm thread) is the detector:

```toml
[[fault]]
name   = "BrakeMsgTimeout"
dtc    = 0xC12100                      # U0121-00
signal = "BrakePressure"               # received on the diagnostic bus
on     = "timeout"                     # or "integrity" / "lost"
```

The watched signal needs `status`; `timeout` also needs a deadline on its frame, `integrity` E2E
or SecOC, `lost` the E2E `lost` counter — each refused at generation when missing.

- **Every publication of the watched signal is a result**, stepped where the frame is published.
  A frame that fails E2E or SecOC, a deadline running out, or a counter gap is failed; a good
  frame is passed. That places each one on the right side of an operation-cycle edge, a clear or
  a 0x28 switch in the same 10 ms pass. A corrupt frame followed by a good one is still one
  integrity failure.
- **The level** (a timeout still holding, a sender gone quiet) is stepped once per pass, and only
  in a pass that published nothing.
- `never_received` is not tested, and nothing is tested while 0x28 has reception off — nor, on a
  ThreadX node with NM, while the network is asleep (REQ-COM-009).
- A `lost` gap is one failed result, and the next good frame passes. So a `lost` fault takes
  `fail = 1`, and its DTC confirms without staying testFailed.

## E2E protection (ISO 26262)

**The supported E2E profiles are AUTOSAR E2E Profile 1 (P01)**, Data ID mode BOTH, **and
Profile 5 (P05)**, each bit-exact to the specification. On a CAN frame of up to 30 bytes (P01's
DataLength limit of 240 bits) P01 interoperates with an AUTOSAR ECU configured for P01, and with
blobly_net's `autosar_p01`; P05, on any CAN or CAN-FD frame, with one configured for P05 and with
blobly_net's `autosar_p05`. P01 is the P01 algorithm on longer frames and on a SOME/IP event's
trailer too, but that is not an AUTOSAR configuration: AUTOSAR protects SOME/IP through its E2E
transformer profiles (P04 and later), which also cover header fields. P05 is implemented on CAN
frames only; a SOME/IP trailer is always P01.

| | Profile 1 | Profile 5 |
|---|---|---|
| CRC | CRC-8, polynomial 0x1D, start value 0x00, no final XOR (not the catalogue's CRC-8/SAE-J1850, 0xFF / 0xFF: AUTOSAR's chained CRC calls cancel those) | CRC-16/CCITT-FALSE: polynomial 0x1021, start value 0xFFFF, no final XOR |
| where | one byte, `crc_pos` | two bytes, low byte first, at `crc_pos` and `crc_pos + 1` |
| what it covers | the 16-bit Data ID (low byte, then high), then every frame byte except the CRC's own | every frame byte except the CRC's two, then the Data ID (low byte, then high) |
| counter | 4 bits (the low nibble of `counter_pos`), 0..14 then 0; a received 15 is refused | the whole byte after the CRC (`counter_pos = crc_pos + 2`), 0..255 then 0 |

Both are pinned by vectors from an independent implementation (autosar-e2e) in
`comm/e2e/e2e_test.v` and `comm/e2e/p05_test.v`, the same tables blobly_net's `autosar_p01` and
`autosar_p05` are pinned by. Other profiles (P02, P04, P07 and later) and the LOW / ALT / NIBBLE
Data ID modes are not implemented. On a frame that also carries SecOC, either CRC additionally
excludes SecOC's bytes (REQ-E2E-004, below). That composition rule goes beyond the profiles
themselves.

A `[[frame]]` can be **end-to-end protected**: `comm/e2e` stamps an alive counter
and a CRC into the frame on tx and verifies them on rx, so the receiver detects
corruption (CRC), repetition / a stuck sender (counter unchanged), individual lost
frames (counter skip), and total loss of the sender — through E2E's **own** timeout,
`timeout_ms` on an rx frame's `e2e` (REQ-E2E-002): no *valid* message (ok or lost) within
the period, so a stuck sender that only repeats, or one whose frames all fail the CRC,
runs it out too. It is independent of the QM COM deadline (`rx = { timeout_ms }`), which
is a complementary monitor; either may be configured alone, and both publish `timeout`.
The E2E timeout is required on a received E2E frame whose signals reach the application,
and each of those signals must declare `status`, so a loss never reaches an FB as a
plain zero, and `lost`, so a skipped sequence reaches it at all (a gap's verdict is `ok`).
A valid frame that arrives after the timeout ran out, but before the bridge's next pass
noticed, still reports `timeout` for that frame.
A *lost* frame is still consumed (it's valid and fresh — the skip just marks the gap);
*repeated* and *corrupt* frames are dropped. The generator rejects an `e2e` whose
`crc_pos`/`counter_pos` fall outside the frame DLC, and a `timeout_ms` on a transmitted
frame.

```toml
[[frame]]
name = "LampFrame"; bus = "can0"
tx   = { mode = "mixed", cycle_ms = 100 }
e2e  = { data_id = 0x10, crc_pos = 1, counter_pos = 2 }  # AUTOSAR E2E Profile 1

[[frame]]
name = "BrakeStatus"; bus = "can0"                        # rx: E2E owns the loss check
e2e  = { data_id = 0x44, crc_pos = 4, counter_pos = 5, timeout_ms = 300 }

[[frame]]
name = "ChassisFd"; bus = "can0"                          # Profile 5: CRC bytes 2-3, counter 4
e2e  = { profile = "P05", data_id = 0x0BEE, crc_pos = 2, counter_pos = 4 }
```

`profile` is `"P01"` or `"P05"` (`PROFILE_01` / `autosar_p01` and their P05 forms read the
same); absent, it is the DBC's `E2EProfile`, else P01, so a table written before Profile 5 means
what it always did.

**The whole contract may come from the DBC instead** (blobly_net#271), through five message
attributes defined once, for both repositories, in blobly_net's
[`docs/dbc_attributes.md`](https://github.com/MartenH/blobly_net/blob/main/docs/dbc_attributes.md):
`E2ECounterSignal` and `E2ECrcSignal` (signal names), `E2EProfile` (`"P01"` or `"P05"`, the
profiles `comm/e2e` implements; `PROFILE_01` and `autosar_p01` read as P01, `PROFILE_05` and
`autosar_p05` as P05), `E2EDataId`, and
`E2ETimeout` (ms, E2E's own sender-loss timeout for a receiver; 0 means none, and a sender
ignores it). blobly_net reads and writes the same attributes and its `cmd/arxml2dbc` exports
them, so both tools take one contract from one file. One gap remains: `cmd/arxml2dbc` still
exports Profile 1 only, so an ARXML PROFILE_05 frame reaches a node's DBC unprotected until
blobly_net#707 lands; write its `[[frame]].e2e` table by hand meanwhile. `tools/ecumodel`'s `resolve_frame_e2e` is
the one resolution: a `[[frame]].e2e` field, `timeout_ms` included, is an override, and one that
contradicts the DBC is refused unless the table says `deviates_from_dbc = true`; a field it
leaves out is the DBC's (the profile included). For P01 the CRC signal must be 8 bits on a byte
boundary and the counter 4 bits in a byte's low nibble; for P05 the CRC signal must be 16 bits,
little-endian, on a byte boundary, and the counter 8 bits in the byte after it — blobly_net's
rule for `autosar_p05`. A frame carrying the ECU's own signals needs no `[[frame]]` at all on an
ECU with one CAN bus (with several, or for a routed frame, a `[[frame]]` names its bus); a
received one still needs a timeout from one place or the other. Without a DBC declaration the
table must give all three of `data_id`, `crc_pos` and `counter_pos`; a declaration `comm/e2e`
cannot stamp (another profile, a multiplexed field) is refused unless a complete table replaces
it with `deviates_from_dbc = true`. Declarations on frames the ECU does not carry are not its
business and are ignored. `examples/overspeed`'s BrakeStatus is declared this way, with no
`[[frame]]`:

```
BA_ "E2ECounterSignal" BO_ 769 "BrakeCounter";
BA_ "E2ECrcSignal" BO_ 769 "BrakeCrc";
BA_ "E2EProfile" BO_ 769 "P01";
BA_ "E2EDataId" BO_ 769 68;
BA_ "E2ETimeout" BO_ 769 300;
```

The bridge stamps **after** the on-change decision (so the ever-changing counter
doesn't defeat send-on-change), and on rx **decodes only if the check passes** — a
bad frame is ignored, and the rx deadline then invalidates the signals. It's a raw
wrap/unwrap on the frame bytes, so it is **independent of the signal transport**.

## SecOC — authenticated messaging (security)

E2E's security sibling: same shape, but the unkeyed CRC becomes a **keyed AES-128
CMAC** and the counter becomes a **freshness value** (anti-replay). E2E stops random
faults (safety); SecOC stops a malicious sender — spoofing, tampering, replay
(ISO-SAE 21434) — because only a key holder can forge the MAC.

```toml
[[frame]]
name = "SecureFrame"; bus = "can0"
tx   = { mode = "cyclic", cycle_ms = 50 }
secoc = { key = "10 11 ... 1f", data_id = 0x20, fresh_pos = 1, mac_pos = 2, mac_len = 4 }
```

On tx the bridge stamps the freshness + a truncated CMAC over `(data_id ‖ payload ‖
freshness)`; on rx it recomputes the MAC (constant-time compare) and checks the
freshness advanced, decoding only an authentic, fresh frame. `comm/secoc` (AES + CMAC)
is unit-tested against the FIPS-197 / RFC 4493 vectors. The wiring is identical to
E2E — the real cost is the crypto and **key + freshness management** (distribution,
sync, monotonicity across resets), which a production system must own.

**Composing E2E + SecOC on one frame** (REQ-E2E-004) is supported with one hard rule:
the four protection fields occupy **disjoint bytes** (the generator rejects a CRC or
counter inside the freshness/MAC windows). The E2E CRC then *excludes* SecOC's bytes
(`protect_ex`), TX stamps E2E first and SecOC over the E2E-protected result, and RX
verifies SecOC first — only an authentic frame reaches the E2E check, so a passing MAC
never masks a repeat/loss verdict. Worked example: `examples/gateway`'s
`E2eSecuredSpeed` (built by CI, its bytes checked by `test/route_e2e.lua` on vcan; semantics
pinned in `comm/e2e/compose_test.v`).

## No-alloc & generation

Everything new follows the existing split — build-time generators emit static
tables + glue; runtime is fixed-size and lock-free where it crosses cores:

| Generator | Adds |
|-----------|------|
| `dbc2cfg` | already emits decode **and** encode per signal — TP needs no codec |
| `cfg2v`   | per-PDU TX-mode/timeout table, route table, ISO-TP connection table |
| `loom2v`  | the bridge consults those tables: TX stepping, RX deadlines, routing |

Runtime homes (framework, shared): `comm/com/` (TX modes, RX monitoring),
`comm/router/` (dispatch), `comm/isotp/` (segmentation). COM/router run on the
bus-bridge partition; signals still cross to app partitions via the IOC.

## Phased plan

1. **COM TX modes + RX deadline** — ✅ **done**. `[[frame]]` config; the generated
   bridge, and a target's comm thread, holds a `com.TxState` per tx PDU (event/mixed;
   a cyclic one its last time, `com.TxCyclic`) and a
   `com.RxState` per monitored rx PDU. Runtime in `comm/com/` (unit-tested);
   blobly_net asserts cadence + invalidate-on-silence.
2. **Multi-bus + PDU routing** — ✅ **done**. Multi-bus: a signal flows in on one
   bus and out another (the `gateway` example: `can0` → FB → `can1`), one generated
   bridge per bus, `gen.run` taking a channel per bus. Raw-PDU **gateway**: `[[route]]`
   forwards a frame bus→bus untouched (the same example forwards `WheelSpeeds`).
3. **ISO-TP** — ✅ **done**. The `[isotp]` connection; the bridge holds a
   `diag.Connection` (`comm/diag`) wrapping an `isotp.Link` (SF / FF+CF / FC, BlockSize + STmin) in `comm/isotp`
   (unit-tested both directions). Reassembled requests go to the UDS server (§4)
   and responses are re-segmented. blobly_net's UDS
   client (`:raw`) asserts single- and multi-frame round-trips on the bus.
4. **Diagnostics (UDS)** — ✅ **done**, on the host and on a ThreadX target's comm thread. `comm/uds`
   table-driven server (sessions + S3, ISO NRC order, per-DID session/security gating,
   multi-DID reads, functional requests, 0x11, 0x27, 0x28) above each ISO-TP connection;
   `[[did]]` sources (constant / live signal / RAM). blobly_net's `uds` client asserts
   all of it on vcan (`examples/overspeed/test/diag.lua`). The fault memory (0x19/0x14/0x85) and
   what is still open are in [diagnostics.md](diagnostics.md).

## Testing

blobly_net already covers all of it headless: periodic/event TX is asserted by
watching frame cadence on the bus; routing by checking a frame reappears on the
second bus; ISO-TP/UDS via its `isotp`/`uds` modules against `Request`/`Response`.
