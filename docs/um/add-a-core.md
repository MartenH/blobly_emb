# How do I add another core?

One `ecu.toml` describes the whole node; a second core is a partition whose image the
generator emits elsewhere. Design: [../multi-image.md](../multi-image.md). Reference
pair: `examples/h755_threadx` (owner, CM7) + `examples/h755_m4_app` (satellite, CM4). The
S32K358's is `examples/s32k358_threadx` (CM7_0) + `examples/s32k358_cm7_2_app` (CM7_2), which
carries no hand-written glue at all.

## 1. Declare the partition with `image =`

In the OWNER example's ecu.toml:

```toml
[[partition]]
name  = "m4"
core  = 1
image = "../h755_m4_app"       # emit this partition's image into that example dir

  [[partition.thread]]
  name     = "m4_app"
  priority = 11

[[fb]]
name   = "M4Load"
thread = "m4_app"

[[fb.handler]]
name      = "on_10ms"
period_ms = 10
writes    = ["M4Count"]

[[signal]]
name   = "M4Count"             # cross-core: from a satellite partition
fields = { n = "u32", acc = "u32" }
from   = "m4"
to     = "can0"
```

`make gen` in the owner dir now also writes the satellite's `sig/`, `ports/`,
`gen/loom_gen.v`, and `gen/loom_build.mk`, plus `gen/xcore_gen.h` — the ONE cross-core
slot contract both images compile against. Cross-core signal rules are in
[add-a-signal.md](add-a-signal.md).

(`external = true` instead of `image =` declares a core whose image is hand-written —
identity only: manifest rows + handler ids, no generated code.)

## 2. The satellite example provides what every example provides

- **`main.v`** — a shim: `import gen` and `import osal.vrt as _` (V's builtin hooks on
  target), an `@[export: 'blob_entry'] fn entry() { gen.boot() }` that crt0 jumps to, and
  `fn main() { entry() }`, which V requires and never runs on target
  ([h755_m4_app/main.v](../../examples/h755_m4_app/main.v) is one).
- **No `app/` of its own.** A node's FBs are ONE `app` module, in the owner's folder; the
  satellite's Makefile resolves `app` there, after its own `gen`/`ports`/`sig` (`-path
  "…|$(MOD)|<owner dir>"`), and every image declares every FB's ports. So an FB moves between
  cores by its `thread` line, its source staying put (REQ-INV-007,
  [fb-placement.md](../fb-placement.md)); the linker drops the code of FBs an image does not host.
- **Glue C** (`m4_glue.c`) — what this core's image needs that is its own:
  `board_timebase_init` / `board_now_us` (this core's DWT µs), an ISR stub for any vector the
  shared table names but this core never enables, and the bulk producer where the node has a
  cross-core `[[bulk]]`. The cross-core functions the generated code calls — the wait for the
  owner's release, the xioc pool and the wide channels, the layout handshake, the trace
  handoff, the lifecycle cells — are not glue: they are shared C over the board's map
  (`boards/<board>/xcore.h`), `boards/common/xcore_owner.c` on the owner and `xcore_sat.c` on
  the satellite, linked automatically through `gen/loom_build.mk`'s `LOOM_GLUE_SRCS` when the
  generated code declares them.
- **`Makefile`** — the right kernel port + flags for the core's architecture
  (`MCU_SAT`, ThreadX `ports/cortex_m4/gnu`, `TX_ENABLE_EXECUTION_CHANGE_NOTIFY`),
  `-I` the owner's `gen/` (for `xcore_gen.h`), `$(LOOM_GLUE_SRCS)` in its sources,
  `boards/common/trace_hooks.c`, and a gen dependency on the owner:

  ```make
  gen/loom_gen.v:
  	$(MAKE) -C ../h755_threadx gen
  gen/loom_build.mk: gen/loom_gen.v ;
  -include gen/loom_build.mk
  ```

The boards layer owns everything silicon-specific: memory maps/linker scripts per core,
the shared-SRAM `xcore.h` map, boot handshake conventions. Nothing about the core's KIND
leaks into ecu.toml — a third core is another `[[partition]]` block.

## 3. Boot, flash, verify

The owner core owns clocks/pins/bus and releases the satellite via the clocks-ready
flag; the satellite runs from its own flash bank (H755: CM7 bank 1 @ 0x08000000, CM4
bank 2 @ 0x08100000, both auto-booted by option bytes). On the S32K358 the owner starts the
satellite's core after the release (`boards/s32k358frdm/xcore_release.c`), and
`make flash` in the owner's directory writes both images in one J-Link session.

```sh
(cd ../h755_m4_app  && make && st-flash write build/h755_m4_app.bin 0x08100000)
(cd ../h755_threadx && make && st-flash write build/h755_threadx.bin 0x08000000 && st-flash reset)
candump can0            # the satellite's frame appears, payload advancing at its FB rate
```

What you get for free on the new core: its own trace recorder (per-core ring, own
timebase) dumped through the owner as extra self-describing blocks — the GUI swimlane
grows a lane set for the core with named threads/handlers
([record-a-trace.md](record-a-trace.md)); per-handler ids in the shared manifest; xioc
health checkable from the owner's shell (the `iocx` pattern).
