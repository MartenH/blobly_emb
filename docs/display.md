# Display — a local screen on a node

The H735-DK carries a 4.3" 480×272 touch LCD. With `[display]` in its `ecu.toml`, a ThreadX node
drives it from **one more thread** that owns the LCD, the touch panel and the graphics library
([LVGL](https://lvgl.io), v9.6.0). This is the "HMI" of the system node (docs/multi-node.md, P4).
`examples/system_full/nodes/h735_node` is the first node with one.

```toml
[display]
ui     = "display_ui.c"    # the node's screen: ui_create() and ui_update(), C, beside its ecu.toml
reads  = ["PowerMode"]     # optional: the signals the screen shows
writes = ["PowerButton"]   # optional: the signals the screen writes for FBs (a button's press)
nm     = true              # optional: each NM network's state, requesters and the frames heard on it
```

```
make -C <repo> deps-lvgl     # once: LVGL is optional in `make deps`; about 33 MB, sparse and pinned
make flash                   # in the node's directory, as before
```

## How it fits

| piece | where | does |
|---|---|---|
| the thread | generated (`tools/loom2v/gen_display.v`) | `display_thread_create(prio)` in `tx_application_define`, at a priority **below every other thread** of the image, the DoIP threads included |
| the platform | `boards/h735dk/display.c` | LVGL, the double buffering, touch polling; calls the node's `ui_create` once and `ui_update` every pass (at most 20 ms apart) |
| the drivers | `boards/h735dk/lcd.c`, `touch.c`, `hyperram.c`, `audio.c` | the LTDC, the FT5336/GT911 touch controller over I2C4, the 16 MB HyperRAM on OCTOSPI2, the WM8994 audio codec ([Sound](#sound)): register-level, no HAL, pins and timings from ST's `stm32h735g-dk-bsp` |
| the build | `boards/h735dk/display.mk`, included by `gen/loom_build.mk` | LVGL as a pinned archive (`-O2`), the sources above, the node's `ui` file, as `LOOM_DISPLAY_SRCS` and `LOOM_DISPLAY_DEFS`. Only an image with `[display]` gets them, and only the Makefiles of a board with a `display.mk` (today the H735-DK's) list them |
| the screen | the node (`ui = …`) | hand-written C against LVGL's API |

**Only the display thread calls LVGL.** It reads what the node already publishes: single-writer
words and read-only registers. h735_node's screen has four tabs:
- **System:** the power mode with a **Start** and a **Stop** button (below), what the system as a
  whole is doing ("waiting for H755 on can_net", "All systems ready", "Systems offline", and in a
  parked mode the reasons that keep it awake), and per NM network,
  can_net and canfd_net, its state and the nodes requesting it, or, asleep, how long it has been silent.
  A frame heard on a network that is asleep turns it red, "6 msgs heard while asleep, last 12 min ago": the
  boards cannot power off on the bench (their transceivers stay powered), so this is how the bench
  shows that everything went quiet, or did not. Frames of the network's first half second of sleep do not
  count: the nodes fall asleep some milliseconds apart, and the last one awake sends its last round.
- **Overview:** uptime, the whole core's CPU, and the display's frame rate.
- **Threads:** every ThreadX thread with its priority and last-second CPU, busiest first, plus the
  interrupts.
- **Buses:** both FDCANs' state and error counters side by side, and the Ethernet link and DoIP
  state; eth_net, the Ethernet segment, has no NM.

Every tab but Threads fits the screen in any state; the Threads table scrolls.

Along the bottom of every tab runs an **LED chaser strip**: two rows of dots with a comet hopping
one dot per tick at 10 Hz, can_net → canfd_net on top and canfd_net → can_net below. Motion meant to be
discrete reads well at 10 Hz, where a gliding one stutters.

Two **chimes** ([Sound](#sound), [vehicle-power.md](vehicle-power.md)) tell the same without a look at it:
- a bright rising one as the System tab comes to read "All systems ready": the car in Ignition or above
  and every node it needs requesting its network, h735_node and h755_node on can_net, h735_node and
  h723_node on canfd_net;
- a lower, falling one as it comes to read "Systems offline": after the car was in use, both networks
  have been asleep for two seconds and nothing was heard on either. If something was, there is none, and the
  System tab shows which network talked. There is none at power-on.

**Start and Stop** run the car from the screen, so the system can be brought up and put to sleep
with nothing else on the bench. Start goes to Ignition: an unlock, then a start press. Stop goes to a
parked mode: a start press, then a lock. Once no stay-awake reason is held (the System tab shows
any), the master's after-run ends in ParkedSleep and the networks fall asleep. The power master makes the requests, one transition per step
(`ecu/power`'s `Button`), the same requests the bench's PowerInput frame makes
([vehicle-power.md](vehicle-power.md)). Start is offered below Ignition. Stop is offered in Comfort
and Ignition, and in Driving neither is: the car stops first.

**A signal reaches the screen through a cell of its own** (`reads`). An IOC cell has one reader,
so loom2v allocates one more cell per signal named, the FB that writes the signal publishes there
too, and the generated `gen/display_gen.h` gives the screen the cell's index as `DISPLAY_SIG_<NAME>`:

```c
#include "display_gen.h"
void ioc_get(int i, unsigned *a, unsigned *b);   /* boards/common/comm_glue.c */

unsigned mode, unused;
ioc_get(DISPLAY_SIG_POWER_MODE, &mode, &unused);  /* 0 until its first publish */
```

**A signal the screen writes reaches its FBs through a cell of its own** (`writes`). It is a
node-internal signal of one u32 field that FBs of one thread read and none writes. The screen is
its one writer, and `gen/display_gen.h` gives the cell's index as `DISPLAY_OUT_<NAME>`. h735_node's
buttons write PowerButton: the press (1 Start, 2 Stop) in bits 0..7 and a count of presses in bits
8..31, so two presses of one button are two.

```c
void ioc_pub(int i, unsigned a, unsigned b);     /* boards/common/comm_glue.c */

ioc_pub(DISPLAY_OUT_POWER_BUTTON, count << 8 | press, 0);
```

**The NM networks reach the screen through cells of their own** (`nm = true`, which needs
`[nm]`). The comm thread publishes two cells per NM instance, `[nm]`'s and then each
`[[nm_bus]]`'s, every pass, after that instance's NM work:
- the nodes requesting the network, a bit per NM node id (ids 0..31 in the first word, 32..63 in
  the second), this node included while it requests it;
- the NM state in bits 0..7; in bits 8..31 the frames the instance's channel has received since the
  pass the network fell asleep, 0 while it is awake; and the last received frame's id in the second
  word, bit 31 set for a 29-bit one (`can.Channel.rx_seen`). The comm thread counts them, so a frame
  that falls between two of the screen's reads still counts.

`gen/display_gen.h` names them: `DISPLAY_NM_N`, `DISPLAY_NM_BUSES`, `DISPLAY_NM_REQ_CELLS`,
`DISPLAY_NM_STATE_CELLS` (arrays in instance order) and the states, `DISPLAY_NM_BUS_SLEEP` (0) to
`DISPLAY_NM_PREPARE_BUS_SLEEP` (4). A count above 0 is a frame heard on a network that is asleep.
An NM frame that wakes the network does not count as one: it is published with the state it woke.

A signal the screen reads has one field (a bool, u8, u16 or u32) and is written by FBs on one
thread of the image; anything else is refused by name. A received signal is not one yet. The
screen gets the value as the FB wrote it: a 0x2F control of the signal, and the saturation to its
frame's range, apply on the way to the bus and do not reach the screen.

**CPU is sampled** (`boards/h735dk/cpuprof.c`). TIM7 interrupts ~9973 times a second, at the
highest priority, and records what the core was doing at that instant:
- **a thread:** ThreadX's current-thread pointer says which one;
- **an interrupt:** the interrupted handler's own exception number (in its stacked xPSR) says so;
- **idle:** ThreadX's idle wait, which on this port spins inside PendSV with no current thread.

The rate is deliberately not a multiple of the 1 kHz tick, so periodic work cannot alias with it.
Over a second that is ~10 000 samples, which gives each thread's share to about 0.01% at about 0.1%
CPU overhead. The display thread differences the counters once a second into `display_cpu_pm`
(the whole core) and `display_loads()` (per thread).
- **Why not the Loom load cells:** they measure FB handler time only. On a gateway, whose work is
  in its comm, network and display threads, they read about 0%.
- **Why not ThreadX's own hooks:** they run at every thread switch, which is the path to keep short:
  they move the guard under the stack (`tx_switch.c`) and record a trace where a node has one. `TX_LOW_POWER` needs the kernel rebuilt, and its `WFI` sleep stops
  the DWT counter `board_now_us` runs on.
- **TIM7** is the profiler's (the io PWM map uses TIM1/TIM2). `weak_irq.c` gives its vector an
  empty default in every image without a display.

**Which board can drive a display is the board's to say.** loom2v does not know the part. The
generated build includes `boards/$(BOARD)/display.mk`, and a board without one stops the build with
`[display]: board … has no display`.

**Refused for now:**
- **With `[trace]`:** the display thread is not yet in the trace manifest, which fixes every
  thread's id and caps their number. Nothing deeper conflicts, since the profiler does not use the
  trace hooks. Adding a manifest row and a `trace_bind_thread` call is the follow-up.
- **On a non-ThreadX target**, and **on a node with a satellite image**.

## Sound

The board's audio codec plays a chime on the **green jack** (CN10), a headphone-level output:
headphones or a powered speaker. A screen calls three functions (`boards/h735dk/audio.h`), all
from the display thread, since the codec shares I2C4 with the touch controller:

```c
#include "audio.h"
audio_init();                 /* codec and audio interface up, about 0.4 s */
audio_chime(notes, n);        /* n notes, returns as the sound starts */
audio_off();                  /* codec powered down, the interface's clocks stopped, until audio_init */
```

A chime is a few notes, each a pitch, when it is struck, how fast it dies away and how strong it is
(`boards/h735dk/chime.h`). `audio_chime` computes its 1.2 s of samples, 16-bit mono at 16 kHz, into a
buffer in the AXI SRAM and starts a DMA transfer from there; nothing is recorded in the image. A chime started while another
plays replaces it. The notes are plain arithmetic, which `tools/chime` runs on the PC. h735_node's screen powers the codec
from the car's use until its end: up as the mode reaches Comfort, well before all systems are ready;
down once both networks have been asleep for two seconds and the falling chime, if due, has played. It brings the
codec up once at start too, whatever a reset left it in, so its power-down always runs on a known
codec. `audio_codec_pm1`, read over SWD, is the codec's power
register as last set: 0x0303 up, 0 down.

A node that calls `audio_init` uses SAI1 on PF6..PF9, pins the board also brings out on STMod+
pins 1-4, Pmod pins 1-4 and Arduino D10-D13: nothing may be connected there, and an image with a
display refuses an io point on them. A node that does not call it links none of the driver.

## Memory

| what | where | why |
|---|---|---|
| two framebuffers, 255 KB each | HyperRAM, 0x70000000 / 0x70040000 | double buffering; the AXI SRAM holds one at most |
| the thread's stack (16 KB) and LVGL's pool (128 KB) | AXI SRAM, `.axisram` (`threadx.ld`) | out of the DTCM the real-time threads use. The pool is a fixed static array LVGL allocates from itself, owned by the one display thread: the bounded-pool exception in docs/no-alloc.md, not a heap |
| the chime's samples (37.5 KB) | AXI SRAM, `.axisram` | DMA2 does not reach the DTCM |
| LVGL code and fonts | flash, about 360 KB | h735_node went from 87 KB to 448 KB of its ~894 KB app slot |

If the HyperRAM fails its self-test at start, the display thread leaves the panel off and reports
`display_state = DISPLAY_NO_RAM`. The rest of the node runs unaffected.

## Double buffering

LVGL draws (in DIRECT mode) into the buffer not on screen. The frame's last flush points the LTDC
at it **at the next vertical blanking** (`lcd_show`, an LTDC vertical-blanking reload), and LVGL is
released only once that switch has happened. LVGL then copies the frame's dirty areas into the
other buffer itself. The wait sleeps, so it is not counted as CPU. With one buffer the panel
visibly tore, because LVGL drew into the buffer being scanned out.

## What it costs (measured on the bench, 2026-10-06)

The figures below are the display thread's share from a demonstrator screen: an animated speed
gauge redrawn at up to 50 fps, averaged over a 20 s cycle. They were read over SWD as
`display_load_pm`, the wall time of the thread's passes less the swap wait. That figure includes
any time the thread spent preempted, so it is an upper bound; on the idle bus it was measured on,
the two agree.

| configuration | CPU avg / peak |
|---|---|
| double buffered in HyperRAM, LVGL `-O2` (**as built**) | 26.5% / 33.5% |
| one framebuffer in AXI SRAM, LVGL `-O2` (tears) | 18.7% / 26% |
| one framebuffer, LVGL `-Os` | 21.5% / 29% |

- **Where the cost is:** almost all of it is software rendering of what changes. A moving needle
  invalidates most of a gauge, so the gauge is redrawn every frame.
- **Double buffering's cost:** about 8 points. The two configurations differ in both buffer count
  and memory (two in HyperRAM against one in AXI SRAM), so the cost is not split between them. Two
  things contribute: each frame's dirty areas are copied into the other buffer (a HyperRAM read and
  write), and HyperRAM writes are about 7× slower than on-chip ones (the table below).
- **Frame rate:** the refresh is capped at **30 fps** (`LV_DEF_REFR_PERIOD` 33 ms).
- **h735_node on the Overview tab, chaser strip running:** the whole core reads **7.6%** at about
  12 fps, with no bus traffic.
- **Large animated backgrounds are expensive:** three drifting circles behind the cards cost 51%
  (71% peak) at 30 fps, because everything they cross is re-blended every frame.
- **A full-face gauge redrawn continuously** (a needle sweeping at 30 fps, tried on h735_node and
  removed) cost the whole core 19%, peaking at 21%, at 27.5 fps.

## DMA2D: measured, not used

LVGL's DMA2D draw backend (`LV_USE_DRAW_DMA2D`, register-level, no HAL) was tried on h735_node on
2026-10-06 and left off (`lv_conf.h` says why). It worked: the DMA2D's registers showed LVGL's
plain fills going through it. But a full-screen redraw took **14.9 ms against 14.8 ms** without it,
and the steady load stayed at 7.5%.

Bandwidth, measured on the board (64 KiB each, **D-cache off**, as on this board — board.c):

| | HyperRAM | on-chip AXI SRAM |
|---|---|---|
| DMA2D fill (write) | 174 MB/s | 549 MB/s |
| CPU write | 159 MB/s | 1080 MB/s |
| CPU read, 16 bits at a time (as a blend reads) | 81 MB/s | 84 MB/s |

- **The read row is CPU-bound** (about 13 cycles a load for both). It shows only that HyperRAM reads
  keep up with a pixel-by-pixel blend loop, not what either memory can deliver.
- **Rendering is CPU-bound, not memory-bound.** A whole-screen write is about 1.5 ms of the 14.8.
- **The rest is CPU rendering DMA2D cannot take:** anti-aliased text, rounded corners, circles,
  lines. The draw backend takes only plain, unrounded, ungradiented rectangles and image copies,
  a small share of this UI.
- **No CPU freed:** with `LV_OS_NONE` LVGL waits for each transfer, so even the fills it takes free
  nothing.

**The lever left:** the double-buffer **sync copy**. In DIRECT mode with two buffers, LVGL copies
each frame's dirty areas into the other buffer with the CPU (`lv_draw_buf_copy`), unless the
display has a `sync_cb`. A `sync_cb` could hand that copy to the DMA2D (memory-to-memory),
independent of the draw backend and of `LV_USE_OS`. It is not worth it for the steady screen,
where the copy is the strip (about 21 KB a frame). It is worth it for a UI that changes large areas
every frame.

**When to revisit the draw backend:** a UI made of large plain rectangles or images. An OS
integration (`LV_USE_OS`) would let transfers overlap rendering, but it is not a free switch: LVGL
then starts its own render threads (`lv_draw_sw.c`). That breaks the one-display-thread design, the
LVGL pool's "owned by one thread" basis (docs/no-alloc.md), and the trace manifest's fixed thread
ids.

**Interrupt caveat:** enabling the backend enables `DMA2D_IRQn` in the NVIC, which this board's
vector table routes to `__tx_BadHandler` (IRQ90).
- `LV_USE_DRAW_DMA2D_INTERRUPT 1` sets the transfer-complete interrupt (`DMA2D_CR_TCIE`) **even
  under `LV_OS_NONE`**, despite LVGL's own "no effect" warning. That combination hangs the node on
  the first transfer.
- Any setting of that flag to 1 needs a `DMA2D_IRQHandler` in the vector table first.

## Bench notes

- **One animated object, not many:** LVGL tracks at most 32 dirty areas per frame
  (`LV_INV_BUF_SIZE`); past that it redraws the **whole screen**.
  - The chaser strip first changed 92 dot objects per tick, and cost 30% of the core.
  - As one object that draws its own dots (`LV_EVENT_DRAW_MAIN`, one dirty area per tick) it costs
    a quarter of that.
  - The profile pointed straight at it: 42% of the display thread's samples were in
    `lv_draw_sw_blend_color_to_rgb565`, LVGL filling full-screen rectangles in software.

- **Theme:** use a light one (dark text on white). The panel's contrast and viewing angle make
  light text on a dark background hard to read, and LVGL's default theme gives a card's labels
  dark text, which vanished on dark cards.

- **HyperRAM clock:** OCTOSPI2 is clocked from HCLK3 / 3 = 91.7 MHz. ST's BSP uses PLL2, which is
  this board's FDCAN clock.
- **HyperRAM delay block:** the OCTOSPI delay block must stay in the read path. Bypassed, every
  odd byte read back with bits stuck at 1.
- **Touch, idle reports:** this board's touch controller is an FT5336. When idle it reports 0xFF
  in every byte, so a finger count past 5 means "no touch", as ST's driver reads it.
- **Touch, axes:** the FT5336's axes are swapped against the panel (its X is the panel's Y), with
  no mirroring.
- **Touch, other revisions:** a GT911 board revision is read unswapped and is untested.
- **A codec that does not answer:** `audio_codec_id` reads 0 over SWD and there is no sound, while the
  touch controller on the same bus works. Seen once (2026-12-31); a reset did not help. Take the board's
  power away for a few seconds: the chimes were back after that.
- **Clocks:** the LCD pixel clock is PLL3_R = 9.64 MHz (PLL3 was unused).
- **Pins:** the LCD's 28 pins are on ports A–H, and none is shared with FDCAN1/2, RMII or SWD.
