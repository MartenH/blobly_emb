# How do I add another core?

One `ecu.toml` describes the whole node; a second core is a partition whose image the
generator emits elsewhere. Design: [../multi-image.md](../multi-image.md). Reference
pair: `examples/system_full/nodes/h755_node` (owner, CM7) + `nodes/h755_node_m4` (satellite, CM4). The
S32K358's is `examples/s32k358_threadx` (CM7_0) + `examples/s32k358_cm7_2_app` (CM7_2), which
carries no hand-written glue at all.

## 1. Declare the partition with `image =`

In the OWNER's ecu.toml:

```toml
[[partition]]
name  = "dynamics"
core  = 1
image = "nodes/h755_node_m4"      # emit this partition's image into that directory

  [[partition.thread]]
  name     = "model"
  priority = 11

[[fb]]
name   = "DynamicsModel"
thread = "model"

  [[fb.handler]]
  name      = "on_5ms"
  period_ms = 5
  writes    = ["TorqueEstimate"]

[[signal]]
name   = "TorqueEstimate"      # cross-core: its reader, PowertrainCtrl, is on the CM7
fields = { nm = "u32" }
```

The signal names no partition: it follows the FBs that write and read it, so moving an FB to the
other core is its `thread` line alone. (`image` is relative to the ecu.toml that is generated from:
`examples/system_full` for a node of a system, the example's own directory for a standalone one,
as in `examples/s32k358_threadx`.)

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
  ([h755_node_m4/main.v](../../examples/system_full/nodes/h755_node_m4/main.v) is one).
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
  (`MCU_SAT`, ThreadX `ports/cortex_m4/gnu`, `TRACE_SWITCHES` where the node traces),
  `-I` the owner's `gen/` (for `xcore_gen.h`), `$(LOOM_GLUE_SRCS)` in its sources,
  `boards/common/trace_hooks.c`, and a gen dependency on the owner:

  ```make
  gen/loom_gen.v:
  	$(MAKE) -C ../h755_node gen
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
cd examples/system_full/nodes
make -C h755_node_m4 flash SERIAL=<H755-serial>   # bank 2; builds it first (and the owner's gen)
make -C h755_node    flash SERIAL=<H755-serial>   # bank 1: the boot manager and the application
candump can0            # the satellite's frames appear (DynPtFrame 0x12A every 100 ms)
```

What you get for free on the new core: its own trace recorder (per-core ring, own
timebase) dumped through the owner as extra self-describing blocks — the GUI swimlane
grows a lane set for the core with named threads/handlers
([record-a-trace.md](record-a-trace.md)); per-handler ids in the shared manifest; and
its load beside the owner's in the shell's `ps`.
