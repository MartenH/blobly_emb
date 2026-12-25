# gateway: every kind of route, on one ECU

One ECU on three CAN buses. Beside an ordinary FB (`SpeedMonitor`: `VehicleSpeed` in on `can0`, a
warning lamp out on `can1`) it has each kind of `[[route]]` the generator can make. The user guide,
[docs/um/gateway-a-frame.md](../../docs/um/gateway-a-frame.md), says when to use which.

| route | from `can0` | to | what it shows | test |
|---|---|---|---|---|
| frame | `WheelSpeeds` 0x300 | the same frame on `can1` | the bytes forwarded, never decoded | `route.lua` |
| frame | `ExtDiag` 0x10FD0500 | the same frame on `can1` | a 29-bit id stays 29-bit | `route_extid.lua` |
| signal | `EngineData.Speed` | `ClusterSpeed` 0x220 | another bit position, scale (×0.1 to ×1) and cycle (20 ms to 100 ms) | `route_signal.lua` |
| signal | `EngineData.Rpm` | `ClusterRpm` 0x18FF0200 | into a frame with a 29-bit id | `route_signal.lua` |
| signal | `EngineData.Speed` | `E2eSpeed` 0x221 | the gateway's own E2E counter and CRC | `route_e2e.lua` |
| signal | `EngineData.Rpm` | `SecuredRpm` 0x222 | SecOC: a freshness byte and a truncated AES-CMAC | `route_e2e.lua` |
| signal | `EngineData.Speed` | `E2eSecuredSpeed` 0x223 | both, on disjoint bytes (REQ-E2E-004) | `route_e2e.lua` |
| signal | `BrakeSpeed.Speed` | `VerifiedSpeed` 0x224 | an E2E-protected source, routed only when its check passes | `route_srcverify.lua` |
| signal | `EngineData.Speed` | `RemoteSpeed` 0x225 on `can2` | a bus on another core: the value crosses in a signal cell | `route_xcore.lua` |

## Run it

```sh
sudo make vcan                        # from the root, once: vcan0..vcan7
cd examples/gateway && make all       # generate + host build
./bin/app vcan0 vcan1 vcan2 &
candump vcan1 &
cansend vcan0 120#6400D00700000000    # EngineData: Speed 10.0 km/h, Rpm 2000
#   220       00 0A 00 00 00 00 00 00   ClusterSpeed: 10 km/h
#   18FF0200  D0 07 00 00 00 00 00 00   ClusterRpm: 2000
#   221       00 0A 00 00 00 00 7F 00   E2eSpeed: CRC, counter
#   222       00 00 B8 12 26 60 D0 07   SecuredRpm: freshness, MAC, Rpm
#   223       0A 00 0C 00 00 C2 A6 4D   E2eSecuredSpeed: Speed, CRC, counter, freshness, MAC
```

One `EngineData` gives each routed frame once. The value counts as lost 60 ms after the last one,
three of its 20 ms cycles, and `ClusterSpeed` is next due at 100 ms: a source that falls silent, or
whose check fails, takes its destination off the bus, so a receiver sees the loss. Send it every
20 ms and the routed frames go out at their own cycles.

Every script in `test/` runs with `make test BLOBLY_NET=/path/to/blobly_net`. `route_e2e.lua`
recomputes the CRC (AUTOSAR E2E Profile 1) and the MAC (AES-128-CMAC, in Lua, checked first against
RFC 4493's vector), so a MAC it accepts is one a receiver accepts.

## How a signal route works

The source bus's bridge decodes the physical value when the frame arrives and stores it with a
time stamp. The destination frame has its own producer, as any sent frame has: it takes the latest
value at its own cycle, encodes it, and stamps its own protection. Several routes into one frame
fill it together. For `can2`, which another core owns, the value goes through a signal cell to that
core's bridge, which does the encoding and sending on its own channel (REQ-TOPO-010).

## Limits

- Every signal of a destination frame must be routed, protection fields aside: the generator
  refuses a frame it would send with zeros in the rest.
- A protected source is checked once per frame, so it feeds one signal route and no local consumer
  beside it.
- A frame route needs the same id width on both buses, and both buses on one core.
- A remote frame is dropped.
- A ThreadX board forwards only what keeps its bytes: a signal route whose two frames have the same
  layout and cycle and no protection. The others are host-only and refused for a board.
- [`system_fw`](../system_fw) has a gateway generated from a `system.toml` instead.
