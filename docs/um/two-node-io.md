# How do I wire a signal across two ECUs? (the button→lamp demo)

Press a button on one board, and a lamp that another board commands stays lit. It is the
smallest thing in [`examples/system_full`](../../examples/system_full) that goes all the way —
GPIO in → FB → CAN → gateway → FB → CAN → gateway → FB → GPIO out — across images that are
generated apart, and every piece is config. One `system.toml` declares the shared signals, and each
node's `ecu.toml` holds that node's own pins and FBs; nothing here is hand-written wiring. Design:
[../io.md](../io.md), [add-a-signal.md](add-a-signal.md),
[system-from-nodes.md](system-from-nodes.md).

## The nodes

| | `h723_node` | `h735_node` | `h755_node` |
|---|---|---|---|
| board | NUCLEO-H723ZG | STM32H735G-DK | NUCLEO-H755ZI-Q |
| bus | canfd_net | canfd_net and can_net | can_net |
| in | B1 user button `PC13` → `SteerLimiter` | | `SteeringAngle` 0x125 → `PowertrainCtrl` |
| forwards | | `SteeringAngle` 0x132 → 0x125, `HeadlightCmd` 0x123 → 0x131 | |
| out | `HeadlightCmd` 0x131 → LD1 green (`PB0`) | | `HeadlightCmd` 0x123 |

A pressed button makes `SteerLimiter` report a hard steer, 180 degrees. `PowertrainCtrl`, on the
other board, switches the headlights on above 90, and the command comes back to `h723_node`'s lamp:

```v
// nodes/h723_node/app/front_zone.v
if inp.user_button.pressed {
	deg = 180
}
out.steering_angle.deg = deg
// ...
lit := inp.headlight_cmd.mode != 0
out.headlight_led.on = lit

// nodes/h755_node/app/powertrain.v
out.headlight_cmd.mode = if inp.steering_angle.deg > 90 { u32(1) } else { u32(0) }
```

Neither FB knows the other exists. `h723_node` reads a pin and writes a signal, `h755_node` reads a
signal and writes another, and which frame carries them, through which gateway, is `system.toml`'s:

```toml
[[signal]]
name     = "SteeringAngle"
fields   = { deg = "u32" }
producer = "h723_node"
bus      = "canfd_net"
frame    = "SteeringFrame"
cycle_ms = 50

[[route]]
gateway = "h735_node"
signal  = "SteeringAngle"
from    = "canfd_net"
to      = "can_net"
```

## The pins

A pin is an `[[io.gpio]]` point plus a signal whose other end is `io`, in the node's own
`ecu.toml` ([`nodes/h723_node/ecu.toml`](../../examples/system_full/nodes/h723_node/ecu.toml)):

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
```

`BreathLed` on the same node is the PWM form of it (`[[io.pwm]]`): the level `h755_node` sends as
`LedLevel` is the red LED's brightness.

**Polarity belongs to the point, not to the app (REQ-IO-017).** This board's LEDs are active-high,
so they declare nothing. The STM32H735G-DK's LED on `PC3` is wired the other way: the pad sinks the
LED, so a low pad lights it. Without saying so, `init = false` would drive the pad low and the lamp
would sit lit at idle and go dark on a press, which is how this was found. Such a point says so:

```toml
[[io.gpio]]
name       = "LedRemote"
pin        = "PC3"
period_ms  = 10
init       = false
active_low = true
```

Every value above the driver stays **logical** (`true` = asserted = lit); the driver inverts on
reads, writes and the init level alike.

## Build, flash, run

```sh
make deps deps-lvgl                       # once: ThreadX, CMSIS and LVGL (h735_node has a display)
make -C examples/system_full nodes        # gen-system, then every node image
```

Flash each board by its ST-Link's serial (`st-info --probe` lists them). `make flash` writes the
node's bootloader and its application; the H755 has a second image, for its other core:

```sh
make -C examples/system_full/nodes/h723_node    flash SERIAL=<H723-serial>
make -C examples/system_full/nodes/h735_node   flash SERIAL=<H735-serial>
make -C examples/system_full/nodes/h755_node    flash SERIAL=<H755-serial>
make -C examples/system_full/nodes/h755_node_m4 flash SERIAL=<H755-serial>
```

can_net is classic CAN at 500 kbit/s, canfd_net is CAN-FD, so they are two pairs of wires and two
channels of the adapter:

```sh
sudo ip link set can0 up type can bitrate 500000                          # can_net
sudo ip link set can1 up type can bitrate 500000 dbitrate 2000000 fd on   # canfd_net
candump can0,125:7FF,123:7FF can1,132:7FF,131:7FF
```

The car goes to sleep a few seconds after power-on and the frames stop with it
([../vehicle-power.md](../vehicle-power.md)), so start it first: touch **Start** on the System tab
of the H735's screen, or send the request from the PC as
[`test/power_modes.lua`](../../examples/system_full/test/power_modes.lua) does (`PowerInput`
0x113, open and then push). Ignition keeps both buses awake until **Stop**.

The steering angle sweeps by itself (0 to 355 degrees in 3.6 s), so the lamp follows it: dark for
about a second in every sweep, while the angle is 90 or less, and lit for the rest. **Hold B1 on
the H723** and 0x132 stays at 180 (`B4 00 00 00`), 0x125 follows it on the other bus, and the lamp
stays lit.

## What this proves

- A signal crossing a bus is the same declaration as one crossing a thread — the
  generator derives the transport (a cell, COM encode/decode or a GPIO pad)
  from the endpoints ([add-a-signal.md](add-a-signal.md)). `PowertrainCtrl` would not change if
  `h723_node` moved to can_net; the route would go.
- Board wiring (pad polarity, which LED, active-high vs -low) lives in the point
  declaration and the boards layer — never in the application signal.
- Images built from separate `ecu.toml`s interoperate on nothing but shared
  frame ids, exactly as a real vehicle bus does.
