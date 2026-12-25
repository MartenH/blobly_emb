# io: pins as signals

A pin is a `[[signal]]` from or to `"io"`, and an FB reads or writes it like any other. This node has
one of each kind and no bus at all.

| point | pin | signal | FB |
|---|---|---|---|
| `[[io.gpio]]` in | PC13 | `UserButton` | `ButtonLamp` copies it to `LedGreen` |
| `[[io.gpio]]` out | PB0 | `LedGreen` | |
| `[[io.adc]]` in | PA3 | `PotVolt`, the raw count, 0 to 4095 | `Dimmer` turns it into `FanDuty`, and lights `LedHi` above half |
| `[[io.pwm]]` out | PE9, 20 kHz | `FanDuty`, in permille | |
| `[[io.gpio]]` out | PE1 | `LedHi` | |

`Dimmer` writes both outputs because an input has exactly one reading handler
([docs/io.md](../../docs/io.md)).

## Run it

On the PC each pin is a file under `io/` in the working directory. `tools/ioset` writes an input in
one step, so a reader never sees half a value:

```sh
make run                                                      # leave it running
# in another shell, in this directory:
../../tools/ioset UserButton 1; sleep 0.1; cat io/LedGreen    # 1
../../tools/ioset PotVolt 3000; sleep 0.1; cat io/FanDuty     # 732
```

Started with no input files, the node reports a startup fault and its FBs see each input's default
until the first write.

`e2e_test.v` does the same in CI. On a board the platform's io thread serves the same signals from the
pins: `examples/h755_io_analog` checks the analog input and the PWM output there, and system_full's
domain has both.
