# Application model — Function Blocks (FB)

How application developers write code in blobly_emb.

> A **Function Block (FB)** is a unit of application logic with typed **input
> signals**, typed **output signals**, and private state, that runs on a
> schedule. (Term from IEC 61131-3 control engineering — *not* AUTOSAR. It names
> exactly this shape and composes natively.)

## The golden rule

> An FB is a **pure function of its input signals to its output signals**, plus
> private state. It knows nothing about buses, cores, IOC, the other FBs, or where
> its signals come from. It never allocates.

Everything else — routing a signal between FBs or to/from a bus, choosing a
transport, scaling raw bus values — happens **around** the FB, in generated glue
and config. That's what makes an FB trivially testable and portable.

## Anatomy of an FB

- **State**: a value struct, private to the FB (no heap).
- **Handlers**: methods the Loom calls, periodically (`period_ms`; `on_10ms` is a naming
  convention) or once per event of a queued signal (`on = "<Signal>"`). There is no init
  handler yet.
- **Signals**: typed values it reads (inputs) and writes (outputs). A signal type
  is a value struct (e.g. `VehicleSpeed { kph u16; status RxStatus }`).

The FB's whole view — signals, bus, pins, persistence, faults — on one page:
[um/fb-programming-model.md](um/fb-programming-model.md).

FBs compose: a *composite* FB is wired from smaller FBs in config; the developer
writes only *leaf* FBs (logic) and the wiring (`ecu.toml`).

## Reading & writing signals

An FB's handler receives a generated **Inputs** snapshot and an **Outputs**
struct; it reads/writes them as plain fields. The Loom snapshots all inputs before
the call and publishes all outputs after — inputs do not change while the handler runs
(each is read whole; values that must belong together go in one multi-field signal).

```v
// app/speed_monitor.v — written by the developer
module app
import ports

pub struct SpeedMonitor {  // private state only
pub mut:
	over_limit bool
}

pub fn (mut fb SpeedMonitor) on_10ms(inp ports.SpeedMonitorIn, mut out ports.SpeedMonitorOut) {
	fb.over_limit = inp.vehicle_speed.status == .ok && inp.vehicle_speed.kph > 120
	out.warn_lamp.on = fb.over_limit
}
// (parameter is `inp`, not `in` — `in` is a V keyword)
```

```v
// ports/ports_gen.v — GENERATED from ecu.toml (do not edit)
module ports

import sig

pub struct SpeedMonitorIn {
pub mut:
	// signal "VehicleSpeed" — physical km/h
	//   from: CAN can0 / DBC Powertrain.VehicleSpeed  frame 0x100  bits 16|12 (x0.1)
	//   path: COM -> IOC -> app
	vehicle_speed sig.VehicleSpeed
}
pub struct SpeedMonitorOut {
pub mut:
	// signal "WarnLamp" -> CAN can0 / LampFrame 0x101 (bit 0)
	warn_lamp sig.WarnLamp
}
```

```v
// gen/loom_gen.v — GENERATED glue (do not edit)
fn app_app_speed_monitor_on_10ms() {
	unsafe {
		mut p := &g_appmem_app.ports.speed_monitor_on_10ms
		g_appmem_app.speed_monitor.on_10ms(p.inp, mut p.outp)
	}
}

fn handler_app_speed_monitor_on_10ms(_ voidptr) {
	mut p := unsafe { &g_appmem_app.ports.speed_monitor_on_10ms }
	p.inp = ports.SpeedMonitorIn{}
	mut inp := &p.inp
	C.iocb_get(vehicle_speed_ch, &inp.vehicle_speed)
	p.outp = ports.SpeedMonitorOut{}
	mut outp := &p.outp
	loom.app_call(app_app_speed_monitor_on_10ms)
	C.iocb_pub(warn_lamp_ch, &outp.warn_lamp)
}
```

`g_appmem_app` holds the FBs of the thread `app` and the ports of the handler that is running, and
`loom.app_call` is the one way into application code
([memory-protection.md](memory-protection.md#application-memory)).

Why grouped `In`/`Out` structs (not positional params): adding a signal is a
config change + a new (annotated) field — **the handler signature never changes**,
and an FB with many signals stays readable. Field access is as easy as it gets.

### Modules per example (no cycle, clean separation)

Each example (`examples/<name>/`) splits into modules so generated never mixes
with hand-written, and app never mixes with platform:

```
sig    (gen)   signal value types    ← from each [[signal]].fields
ports  (gen)   In/Out structs        ← imported by app, gen
app    (hand)  FBs                    ← imported by gen
gen    (gen)   glue/tables/codec + COM bus bridge + run()
main.v (platform) thin entry: open the CAN channel, call gen.run
```

The only hand-written code in an example is the **FBs** (`app/`) and a **thin
entry** (`main.v`: open the CAN channel, then `gen.run`). Signal types, port
structs, codec, tables, glue, **and the COM bus bridge** are generated from
`ecu.toml` (+ the DBC). An endpoint that names a `[bus.*]` is *external* (the
bridge rx-decodes / tx-encodes it); both-partition signals are *internal* —
so internal-vs-external is explicit, not inferred.

The dependency chain `sig ← ports ← app ← gen` has no cycle. Imports are short
(`import sig`, `import ports`) and not coupled to the example name — V's `-path`
resolves the example's own modules plus the shared framework. See
`examples/README.md`.

## Signal traceability — "follow a signal"

The signal **name** is the single thread you pull. It is used identically in FB
code, in `ecu.toml`, and is mapped to its DBC signal:

```
in.vehicle_speed   (FB code)
  └─ "VehicleSpeed" (ecu.toml signal + IOC channel)
       └─ DBC Powertrain.VehicleSpeed  (frame 0x100, bits 16|12, x0.1 km/h)
```

You follow it two ways, both **generated** (so always accurate):

1. **Inline** — go-to-definition on `in.vehicle_speed` lands on the generated
   field, whose doc comment states the DBC signal, frame, bit layout, scaling and
   path (see the `sig` struct above). One hop from FB code to DBC definition.
2. **A signal map** — `make trace` generates `docs/signal-map.md`:

   | Signal | Unit | Source | DBC signal | Frame | Layout | Scaling | Path | Consumers |
   |--------|------|--------|------------|-------|--------|---------|------|-----------|
   | VehicleSpeed | km/h | CAN can0 | Powertrain.VehicleSpeed | 0x100 | 16\|12 | x0.1 | COM→IOC→app | SpeedMonitor |
   | WarnLamp | bool | app | LampFrame | 0x101 | 0\|1 | — | app→IOC→COM | (CAN tx) |

## Scaling & transformers — scaling at the boundary; other transforms FB code until declared

**Decision: FBs work in physical engineering units; raw↔physical scaling lives at
the communication boundary (COM). Other transforms are meant to become declared,
generated steps on the connection — until they exist (below), they are FB code.**

- **Bus scaling (raw ↔ physical)** is the DBC `factor`/`offset`, applied in the
  generated COM codec (`dbc2cfg` emits `*_phys()`, `*_phys32()`, `*_raw()`), so a signal read from CAN
  arrives already in km/h, °C, … The FB never sees raw bits.
- **Other transforms** (unit conversion, range clamp, rate limit) are **planned** as
  declared steps on the signal/connection, emitted into the generated path where the
  signal crosses a boundary, so every consumer sees the transformed value. None is
  built yet: today such a conversion is FB code. (End-to-end protection, the one that
  exists, is declared on the frame — `[[frame]] e2e`.) What the field type does to a
  decoded value, and that sent values are rounded but not clamped:
  [um/fb-programming-model.md](um/fb-programming-model.md).

Rationale: keep FBs free of representation concerns — portable across ECUs and bus
matrices, testable with plain physical values, unaffected when a DBC scaling changes
(and, once declared transforms exist, when a transform changes — today a transform is
FB code, so changing one changes the FB).

```toml
[[signal]]
name = "VehicleSpeed"   # physical km/h after COM scaling
fields = { kph = "u16", status = "RxStatus" }
from = "can0"           # external: the bus
to   = "app"
# transform = "clamp:0..350"   # PLANNED, not built: declared, generated; FB still just reads km/h
```

## Signal validity

A received signal can carry its receive status: `status = "RxStatus"`, owned by the
bridge — `never_received`, `ok`, `timeout` or `integrity`. An IOC channel never written
reads back as the zero value, which is `never_received`, so "not yet received" is never
mistaken for healthy. FBs decide what each status means for them — as `SpeedMonitor` does
by acting only on `.ok` (a substitute value and a safety reaction are different responses).

## Worked example — FB → FB chaining

A filter FB sits between the bus and the monitor. `SpeedMonitor` is **unchanged** —
it doesn't know its input now comes from another FB instead of the bus.

```v
// app/speed_filter.v
pub struct SpeedFilter {
pub mut:
	last u16
}
pub fn (mut fb SpeedFilter) on_10ms(inp ports.SpeedFilterIn, mut out ports.SpeedFilterOut) {
	fb.last = (fb.last * 3 + inp.vehicle_speed_raw.kph) / 4 // simple IIR
	out.vehicle_speed = sig.VehicleSpeed{ kph: fb.last, status: inp.vehicle_speed_raw.status } // forwarded
}
```

```toml
# ecu.toml: chain bus -> SpeedFilter -> SpeedMonitor
[[signal]]
name = "VehicleSpeedRaw"; fields = { kph = "u16", status = "RxStatus" }
from = "can0"; to = "app"      # external (bus rx)
[[signal]]
name = "VehicleSpeed";    fields = { kph = "u16", status = "RxStatus" }
from = "app";  to = "app"      # internal FB->FB
[[signal]]
name = "WarnLamp";        fields = { on = "bool" }
from = "app";  to = "can0"     # external (bus tx)

[[fb]]
name = "SpeedFilter"; partition = "app"
  [[fb.handler]]
  name = "on_10ms"; period_ms = 10; reads = ["VehicleSpeedRaw"]; writes = ["VehicleSpeed"]

[[fb]]
name = "SpeedMonitor"; partition = "app"
  [[fb.handler]]
  name = "on_10ms"; period_ms = 10; reads = ["VehicleSpeed"]; writes = ["WarnLamp"]
```

Re-sourcing `VehicleSpeed` from the bus instead of `SpeedFilter` is a one-line
config edit; neither FB changes.

## Communication topology — all transparent to the FB

The FB always just reads/writes a named signal. **Where** it lives is config,
resolved in the generated glue:

| Signal connects… | Generated glue uses | FB code |
|---|---|---|
| FB → FB, same partition | a local cell (direct memory, no sync) | identical |
| FB → FB, different cores | IOC channel (between the H755's cores, `xioc`) | identical |
| FB ↔ communication bus | COM codec + driver (CAN/LIN/…) | identical |

Because the FB code is identical in all three cases, you can move an FB to another
core, or re-source a signal from the bus instead of another FB, **without touching
the FB** — only `ecu.toml` changes.

## Decisions (resolved)

- **Name**: **Function Block (FB)** — config `[[fb]]`. Avoids the ISO 26262
  unit/component overload and the AUTOSAR application-component connotation;
  composes natively.
- **Signal API**: grouped, annotated `In`/`Out` port structs (stable signatures,
  field access, built-in traceability).
- **Scaling/transforms**: scaling at the COM boundary, generated; other transforms
  planned as declared connection steps, FB code until then.
- **Traceability**: signal name is the key; inline provenance on generated fields +
  a generated `signal-map`.

## Implemented

- **Done**: FBs with grouped `In`/`Out` port structs; config `[[fb]]`; signal types
  + generated `*In`/`*Out` in the `ports` module; the snapshot glue via `loom2v`;
  scaling at the COM boundary (`dbc2cfg`); provenance comments on generated port
  fields + the `make trace` signal map (`docs/signal-map.md`); queued (event) signals and the
  handlers that run on them ([communication.md](communication.md), "Queued signals").
- **Still to come**: mode management; E2E / SecOC on the ThreadX target (the host has both, per frame);
  declared connection transforms (clamp/unit);
  multiple signal-bearing handlers per FB (today one). See
  [autosar-comparison.md](autosar-comparison.md) for how these map to the AUTOSAR
  RTE/COM patterns, what we keep, and what we deliberately skip.
