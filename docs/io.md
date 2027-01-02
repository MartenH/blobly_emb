# Signal ↔ IO — design

> Status: GPIO, ADC and PWM points are built, for FBs on any core of the node (P1–P3 below):
> the `driver/io` port (host file mirror, STM32 registers), the generator
> (`tools/loom2v/gen_io.v`), and examples `io` (all three, on the PC), `h755_io_analog` (an ADC
> input, a PWM and a GPIO output on the H755, the first two checked by its `bench_test.sh`) and
> `system_full` (h723_node's button, headlamp and PWM; h755_node's analog input and two PWM outputs, checked
> by `nodes/h755_node/io_regs_bench.sh`). GPIO was first verified on the
> H755, in emb#150. What is marked
> not built below — fan-out to several consumers,
> the io side of sleep and the transceiver port (P4), irq handlers (P5) — is still design.
> Requirements: `requirements/io.toml` (draft, deriving from SYS-REQ-IO-001).
> (AUTOSAR-comparison note: this is the territory IoHwAb + MCAL drivers occupy —
> blobly's version is signal endpoints + the boards layer, no new abstraction.)

## The one idea

An IO point is a **signal endpoint**, exactly as a bus or a partition is one. The
application never sees hardware — it reads `inp.pot_volt` and writes `outp.fan_duty`
like any other port field; the generator emits the sampling/driving glue; the boards
layer owns pins, timers, ADCs. Adding an IO point is config, not code — the same
absorption move the model has made twice already (bus endpoints → COM codec,
cross-core endpoints → xioc slots).

```toml
# PotVolt: an analog input publishing the [[signal]] of the same name.
# period_ms = the publish cadence (conversion free-runs; see below).
# NOTE: comments never go INSIDE a nested [[io.*]] block — V's TOML parser
# drops the key that follows one (the ecucheck-guarded nested-comment bug).
[[io.adc]]
name      = "PotVolt"
pin       = "PA3"
period_ms = 10

# UserButton: a digital input; direction comes from the signal's flow.
[[io.gpio]]
name      = "UserButton"
pin       = "PC13"
period_ms = 10

# LedGreen: an output (an FB writes it). period_ms = apply cadence — every
# point declares one. init is REQUIRED on outputs: the pre-publication state.
[[io.gpio]]
name      = "LedGreen"
pin       = "PB0"
period_ms = 10
init      = false

# FanDuty: PWM duty from the signal value (0..1000 permille); init = duty
# before the first publication.
[[io.pwm]]
name      = "FanDuty"
pin       = "PE9"
period_ms = 10
freq_hz   = 20000
init      = 0
```

`period_ms` is mandatory on every point, outputs included — it is the io
thread's contract for that point (publish inputs / apply outputs at this
cadence). The io thread runs at the fastest configured period and serves each
point on its own multiple; without this an output-only ECU would have no
defined cadence at all.

The io thread's **home core** is config: an optional top-level `[io]` table
with `core = N`, defaulting to the IO core (core 0 — where the bus bridges
already live, the comm-thread precedent). On a target it is the owner image's
core, whose platform partition maps the pins' registers.

Each `[[io.*]]` entry names a `[[signal]]`; the signal's `from`/`to` gains a third
endpoint class, **io** (next to partition and bus): `from = "io"` = an input the
platform publishes, `to = "io"` = an output the platform drives. Direction is
therefore declared once, on the signal, and the generator cross-checks it against
the io kind (an `[[io.adc]]` bound to a `to = "io"` signal is a config error).
`io` becomes a **reserved endpoint name**: ecucheck rejects a partition, thread,
or bus named `io` (endpoints resolve by name, so a user `io` partition would be
ambiguous against this class — same rule family as the TOML nested-comment guard).
ecucheck also validates the **binding, shape, and transport** of an io-bound
signal:

- **one-to-one binding**: every `from/to = "io"` signal has exactly ONE matching
  `[[io.*]]` entry, and every io point names exactly one such signal — an
  unmatched io signal would otherwise silently resolve as a phantom endpoint
  with no physical producer, and duplicates would be an ambiguous pin binding;
- **the other endpoint is the application**: an io signal's non-io side must be
  a partition/thread — `from = "can0", to = "io"` (a bus value driving a pin
  with no FB in between) and `io`-to-`io` are config errors; REQ-IO-002 says
  outputs are written BY the application, and the freshness gate presumes a
  producing FB. For an OUTPUT, EXACTLY one handler must list the signal in its
  `writes` — two would publish into one channel as dual producers (breaking
  SPSC), and ZERO would leave the pin at `init` forever behind a config that
  looks valid; ecucheck counts writers per io output and rejects anything but
  exactly one;
- **shape per kind**: exactly one field, an aligned scalar of at most 32 bits
  (a single atomic load in the latest-value handoff), AND the type fits the
  kind — gpio: `bool`; adc: `u16`/`u32`; pwm: `u16`/`u32` (a `u8` cannot carry
  0..1000 permille, an `f32` has no defined digital-level meaning);
- **the crossing is topology-derived, not chosen**: an FB on the io thread's core reads and
  writes the one-word cell every io signal fits in (`boards/common/ioc.h`), on the PC as
  on a board. An FB in a satellite image has a word in the shared window instead, as any
  signal between the cores ([multi-image.md](multi-image.md)): the io thread writes an
  input's down and reads an output's up, so the pin and its registers stay the owner's
  whatever core the FB is on. Moving the FB is its `thread` line. Two rules on a target:
  `[io].core` is the owner image's core, and a hand-written satellite (`external = true`)
  has no io point, since no channel is generated for it;
- **periods harmonic**: every `period_ms` is at least 1 ms, the Loom tick (zero
  or negative would make "fastest" divide-by-zero; it is not checked against
  `[target].tick_ms`), and
  an integer multiple of the fastest configured io period — the io thread runs
  at the fastest and serves each point on its own multiple, so a non-divisible
  cadence (7 ms vs 10 ms) would silently publish off-spec; ecucheck rejects it
  instead;
- **pins are exclusive**: two io points naming the same `pin` — even one input
  and one output with distinct signals — is a config error: one physical pad
  cannot serve two contracts, and whichever configured last would silently win.
  The boards-layer pin table extends the same rule to PLATFORM-owned pads: an
  io point that names a pad the board has assigned to CAN, transceiver control,
  or the ETH PHY is refused by the driver when the point is declared at boot
  (`board_io_pin_reserved`) — counted in `io_startup_faults`, and an output
  refused there stops the ECU before application dispatch. ecucheck knows the
  config's pins, only the board knows which pads the platform already owns;
- **PWM carriers are sane**: `freq_hz` must be positive (a zero carrier is a
  zero timer divisor) and a PWM `init` must be a valid permille (0..1000) —
  the clamp governs the signal path, but `init` reaches the pin through
  `blob_io_init()` before any signal exists; whether the frequency is ACHIEVABLE on the bound timer
  is checked by the driver at that init against the board's PWM map (`board_io_pwm_map`),
  with the same outcome as a refused pad —
  ecucheck knows config, the board knows silicon. That same check refuses
  two points on one timer channel, and points sharing one hardware timer unless
  they come out at the SAME carrier (prescaler and period): channels
  share the prescaler/period registers, so a second carrier would silently
  retune the first actuator.

## Derived glue

The generator assigns each io point a channel index and declares it in the generated
code through `io.cfg` (channel, name, pin, direction, init, polarity, kind, and the kind's
parameter: a PWM carrier, an ADC's full scale); the
contract is the driver io port header, `driver/io/io_port.h`. The V side passes the pin
name through and never touches pins or peripherals:

- **The platform io thread owns every pin touch.** Peripheral registers belong to
  the platform partition — on the MPU target an application partition has no
  peripheral region (docs/memory-protection.md), so app threads can neither sample
  inputs nor apply outputs themselves. The generator therefore emits a first-class
  **io thread** (the comm-thread precedent, [[platform-scheduling-comm-thread]]):
  each period it samples the due input points and publishes them, and acquires
  output points and applies them. App threads only ever see signal cells.
- **Fan-out stays SPSC.** The io thread is the single producer of every input
  signal; a point consumed by several threads gets **one generated channel per
  consumer edge** (the io thread publishes the same sample into each), because
  a triple buffer has a single reader — fan-out by channel
  multiplication, never by multi-reader channels or re-sampling the pin. One
  hardware sample per period, every consumer sees the same value, wait-free on
  both sides. **Representation**: today a signal's `to` is a single endpoint,
  so multi-consumer fan-out is not yet expressible in config — it arrives as a
  `to = ["a", "b"]` list form in the phase that first needs it, and the P1
  generator/ecucheck REJECT a second consumer rather than half-support it.
- **Inputs**: sampled wait-free. The ADC is configured ONCE at init — continuous
  scan mode over the configured channels, circular DMA into a latest-value array —
  and free-runs from then on; no timers, no conversion interrupts, no per-sample
  management (the IOC philosophy applied to the pin: the io thread READS, never
  waits). GPIO reads are direct. Two cadences, deliberately decoupled: conversions
  free-run (hardware's business), while `period_ms` is the PUBLISH cadence — the
  io thread's copy from latest-value array into the signal channels. Values are
  ≤32-bit aligned scalars (ADC counts, levels, permille), so the DMA-array read
  is a single atomic load. Equidistant sampling would only matter for
  signal-processing use — which is a non-goal below. (NM footnote: stopping the
  free-running ADC/DMA at sleep-entry is platform lifecycle, the same hook family
  as the transceiver — P4.)
- **Outputs**: the io thread acquires each output signal's channel and applies it —
  GPIO write / PWM compare-register update, both near-free — **gated on
  freshness**: until the producing FB has published at least once, the io thread
  keeps applying the configured `init`, never the channel's zero-initialized
  unread value (the host IOC API reports freshness, and the target's IOC cell an
  ever-published flag, `ioc_get_ever`). The STARTUP gate needs
  nothing new: the existing acquire already distinguishes never-published
  (empty) from published, which is exactly the boot case. The WAKE re-arm is
  stronger — a triple-buffer acquire happily returns the retained pre-sleep
  value forever — so it is specified as a **publication counter** on the
  channel: the io thread latches the count at wake and holds `init` until it
  ADVANCES. That counter does not exist in the IOC today (host or target); it
  is an osal extension that lands WITH the sleep phase (P4) — the gate is
  specified here so the P4 implementation has its contract, not because P1
  can ship it. PWM signal value =
  duty in permille (0..1000), **clamped to 1000** above range — a u16 can carry
  1001..65535 and the clamp makes the out-of-range policy deterministic across
  timer backends instead of backend-dependent wrap/saturate. The carrier
  `freq_hz` is config, not data.
  **Before the first publication** (startup, a disabled FB, a delayed first
  activation) the pin holds its configured `init` value — every output point
  declares one (`init = false` level, `init = 0` duty), established by
  `blob_io_init()` at DRIVER init, in the same board bring-up step that muxes the
  pin (configure the output register to `init` BEFORE switching the pin from
  its reset state to output mode — no reset-to-thread window, no glitch
  through a floating pin into an active-high actuator). The io thread starts
  later and only ever re-applies.
  **After the last one** the pin holds the last value, whichever core its FB is on. An FB
  that has stopped is the watchdog's to find, and its reset brings the pin back to `init`.
- **Startup ordering — inputs too**: the generated start-up code (`run()` on the
  host, `tx_application_define` on target) publishes ONE initial sample of every
  input before any application thread exists, so the first activation
  never reads an empty channel's zero as if it were a hardware sample. Where an FB in a
  satellite image uses a point, `boot()` sets the points up and samples the inputs instead,
  before it releases the satellite: an output that does not reach its `init` stops the start
  before either core's FBs run. The watchdog starts first there, so a reset ends that stop
  too. The
  ADC's first-conversion wait is BOUNDED (a fixed spin count in the backend):
  a silent converter must not hang deterministic startup — on timeout
  the start-up code publishes NOTHING for that point (no fabricated sample: an
  all-zero DMA word is not a measurement, and REQ-IO-003 promises only real
  published samples), bumps a startup-fault counter, and lets the ECU start. "Observable" is
  defined bottom-up: the counter is always an exported symbol (SWD/bench
  readable even on a services-less build) — the requirement never silently
  depends on an optional service; carrying it on telemetry or the shell is not
  built. Consumers of the failed point see
  their port's declared default — an input point MAY declare `default = <v>`
  (the generated port field's initial value; absent means the type's zero,
  which for a 0-can-be-valid quantity is exactly why `default` exists)
  — until the converter recovers and a real sample publishes — degraded, observable, and honest; plausibility handling beyond
  that is application logic, not io glue. REQ-IO-009 carries this exception
  explicitly (initial-sample-before-dispatch OR the bounded-timeout fault
  path), so the degraded start is inside the requirement, not a violation the
  trace would miss. Same ordering rule the deterministic start-up chain already imposes
  (SYS-REQ-LIFE-001): platform first, app after.
- The C implementations (`blob_io_adc_read(ch)`, `blob_io_gpio_read/write(ch)`,
  `blob_io_pwm_write(ch, permille)`) live behind a **driver io port** (`driver/io`,
  the same seam as `driver/can`): a platform-independent port header with a
  host backend (the sim's file mirror) and target backends that own the
  registers, fed by the board's pin table. Generated code calls the port and
  nothing else — C interop stays behind the OSAL/driver boundary (AGENTS.md);
  boards/example glue never surface functions into generated code. Two explicit
  port-contract clauses for the latest-value handoff: (1) the DMA region must
  be **non-cacheable or cache-maintained by the backend** — an aligned load
  alone does not guarantee freshness through a data cache (today's H7 boards
  run D-cache off by policy, which satisfies it trivially); (2) the backend
  must write each sample **single-copy-atomically at the signal's width** and
  the CPU accessor must be **volatile** — a DMA that beats a u32 out in bytes,
  or a compiler that caches the load, can serve a torn or stale value through
  a perfectly aligned address.
- **Management plane**: the io thread is a platform thread like the comm
  thread — it appears in the manifest and trace by name, and the watchdog
  watches it like any other, so a stuck io thread resets the ECU instead of
  leaving stale actuator values behind ([watchdog.md](watchdog.md)). Not built: it is to
  take the quiesce/resume mode events (P4): at sleep-entry it stops the free-running
  ADC/DMA, drives outputs to their `init` values, and parks; wake restarts
  the sampling before the app resumes (the NM/NvM in-sleep pattern;
  REQ-IO-009/015/016 make this choreography traceable evidence, not a hope).

Pins are named in ecu.toml because an example is already board-specific (it selects
`BOARD` in its Makefile); the driver checks each pin against the board's tables when the
point is declared at boot. Moving a point to another pad is that one
line (REQ-IO-004), for a digital point to any free pad. An analog or PWM point needs one its table has:
`adc_channel_of` in `driver/io/io_stm32.c`, or the board's `board_io_pwm_map`. If a
second board ever runs the same ecu.toml, pin mapping moves into the boards layer —
a relocation, not a redesign.

## Observability: the thread, and each point

The io thread publishes its whole serve pass twice over. `io_exec_add` is the **thread-level
sum**: `run_profiled_excl` subtracts it per FB handler, so io preemption is never charged to
application code, and `load_pub_slot` carries the same bracket into the CpuLoad frame as the io
thread's own load slot.

With `[trace] level = "all"` each **point** is bracketed too and pushed as its own trace record
(#263, REQ-IO-025). Ids continue the global handler numbering and `gen/trace-manifest.csv` gains
a row per point, so a dump names the point that cost the time rather than showing one io block —
a slow ADC conversion or a pin that has begun misbehaving is visible in the very trace it
delays. The thread-level sum is unchanged by this, so the exclusion above stays exact.

Not yet per point: the **load** figure, which remains one slot for the whole thread.

## The two classes of pins (do not mix them)

**Application IO points** (above): pins whose *values* are the app's business.

**Platform pins**: pins whose *lifecycle* belongs to a platform unit — the CAN
transceiver's STB/EN, an Ethernet PHY's reset/power-down, a click board's CS. These
are NOT signals, never appear in `[[io.*]]`, and never reach the application. The
boards layer owns the pin; the owning platform module owns the WHEN:

- **CAN transceiver ← NM** (P4, not built). The transceiver mode pin follows the network state
  machine: normal while awake, standby on bus_sleep, and (where wired) the
  transceiver's wake output is a wake source. Seam: a **driver-port call**
  (`blob_can_xcvr_mode(bus, mode)` in the CAN driver port, beside open/send/recv
  — NOT a bare boards hook: generated/NM code must stay behind the driver
  boundary like all C interop). The default backend is a no-op (today's bench
  transceivers strap STB to GND, i.e. permanently normal — the port makes that
  a board property, not a design assumption); a target backend drives the
  board's pin table. **The comm thread makes the call, not NM directly**: the
  comm thread exclusively owns the bus driver (docs/architecture.md), and on
  the dedicated-mode-thread topology NM runs elsewhere — so NM emits its state
  transition as a mode event and the comm-thread owner applies the transceiver
  mode through the port, on transitions and ONCE at init to establish the
  configured initial state (NM starts in `bus_sleep` without a transition, and
  a transceiver that powers up in normal mode must not stay awake while NM
  reports sleep). Nothing else touches it.
- **Ethernet PHY ← the net stack.** NetX Duo's driver calls PHY hooks
  (reset, link poll; a power-down is not built) that the boards layer provides. Same shape.
- Litmus test for which class a pin is: *would an FB ever read or write it?* If the
  answer needs the word "mode" or "power", it's a platform pin.

## What this deliberately is NOT

- **Not a hard-real-time IO path.** Loom ticks are 1 ms; a multi-kHz control loop
  does not fit. The seam is already reserved — `[[fb.handler]] irq` (rejected today)
  becomes an interrupt-triggered handler when a use case earns it. Until then, io
  points are for signals that live happily at >= 1 ms cadence.
- **Not filtering/scaling/calibration.** An io signal carries the raw sampled value
  (ADC counts, permille duty); conditioning is FB work — visible, testable,
  traceable like all app logic.
- **Not event capture.** A button EDGE between samples is missable by design at
  P1-P3 (sampled inputs); edge/capture IO arrives with the irq-handler phase.

## Sim story (sim-first, as always)

Host examples back io points with **files** (the boot_sim flash.bin move): an input
point reads its value from `io/<name>`, an output writes there — a shell/GUI pokes
inputs and watches outputs with zero target hardware. The FlashOps precedent says
this is enough to develop the whole layer dry. **The io thread makes this safe by
construction**: on host, the same platform io thread does the file work in both
directions — it polls `io/<name>` into its latest-value array (tolerating a
mid-`echo` torn read; the next poll heals it) and writes output files after
applying (the hardware's compare-register write becomes an `io/<name>` write).
App threads never touch a file: values cross on the same generated SPSC channels
as on target, which is also what makes the handoff race-free — no plain shared
array between threads, no C-level data race. A blocking or truncated filesystem
op can delay the io thread's next period, never an app loop; the wait-free /
latest-complete-sample contract (REQ-IO-003) holds identically in both worlds.
One subtlety: a bare `echo 100 > io/PotVolt` is not atomic — a mid-write read
could see `1`, syntactically valid but never a supplied value. The update
protocol is therefore write-then-rename (`io/.PotVolt.tmp` → `io/PotVolt`,
atomic on POSIX; a two-line `ioset` helper ships with the sim) — and the io
thread's own OUTPUT writes use the same temp-and-rename, so a GUI or test
reading an actuator file never observes a truncated value either. The reader
keeps the LAST-GOOD value whenever a read is empty or unparsable — a partial
supplied value can still slip through a non-conforming writer, which is the
sim's documented cost of file transparency, not a violation the target can hit.

## Phasing (each rung gated; bench when silicon is back)

1. **P1 — GPIO** in/out on the H755 ✅ (user LED + button are on-board: button →
   LED and CAN frame — observable with nothing but the bench; examples/io on the PC,
   and the same FB on the H755, bench-verified in emb#150; today h723_node of `system_full` has the
   button and the lamp, on the H723). Model + generator + the `driver/io` port + boards glue.
2. **P2 — ADC** inputs ✅ (continuous-scan + circular-DMA latest-value, no timers —
   the free-running model above; the wait-free contract). `[[io.adc]]`, u16/u32
   count, sim-proven (examples/io); the H7 ADC1+DMA path runs on the H755
   (examples/h755_io_analog, checked on the board by its `bench_test.sh`).
3. **P3 — PWM** outputs ✅ (`[[io.pwm]]`, duty permille + freq_hz carrier; sim-proven
   (examples/io); the timer compare-register write runs on the H755, checked by
   the same `bench_test.sh`).
4. **P4 — io lifecycle + NM transceiver port**: the transceiver port
   (`blob_can_xcvr_mode`) + wake source, AND the io side of sleep — io-thread
   quiesce/resume, outputs-to-init at sleep entry, ADC/DMA stop/restart, the
   IOC publication counter, and the wake freshness re-arm (REQ-IO-015/016).
   Needs a board
   with a controllable transceiver on the bench.
5. **P5 — irq-triggered handlers** (the reserved trigger) when a real use case
   demands sub-tick latency.
