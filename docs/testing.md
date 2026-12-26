# Testing: what is tested where, and why

A test belongs in **the cheapest place that can really show the fault**. A cheaper place answers sooner, can run on
every pull request and is easier to debug. Each place below is there for faults that the ones above it cannot show.

| Where | What is tested there | Why there | How | When |
|---|---|---|---|---|
| **PC, one module** | The stack's modules, the generators, the configuration rules, and the boards' C that is not tied to a chip (signal cells, the memory two cores share) | Fastest, and a failure names the function | `make unit` | Every PR |
| **PC, a whole node** | A generated node as a Linux program without ThreadX: FBs, COM, E2E, diagnostics, gateways, SOME/IP | The wiring is generated, so only a whole node shows that it is right | `v -cc cc -nocache -enable-globals test examples`; the Lua suites on `vcan`: `make test` in an example | Every PR for `service`, `io` and `host_someip`; the Lua suites by hand |
| **PC, ThreadX on real cores** | Both images of a two-core node: preemption, signals between the cores, start, reset, restart after a crash. A node on Ethernet: NetX Duo, SOME/IP, DoIP, the cable out and in ([threadx-linux-port.md](threadx-linux-port.md)) | The cores really run at the same time, so a race can show. The TCP/IP stack is the boards' own | `make -C examples/linux_two_core test`, `make -C examples/linux_eth test`, `make threadx-cores` | Every PR |
| **QEMU** | The Arm code of one core: memory protection, handlers without privileges, crashes, the hand-over to the boot manager ([simulated-board.md](simulated-board.md)) | It has a Cortex-M's MPU and privilege levels, which a Linux process lacks | `make -C examples/system_full/nodes/zone_a sim`, `scripts/app_threads_check.sh`, `scripts/fence_check.sh` | Every PR |
| **Board** | Clocks and timing, CAN controllers, flash, ADC and PWM, the Ethernet hardware, the order in which one core sees the other's writes | Only the chip has them | `make hwtest`. It does not run the examples' other scripts for the bus and the flash (`*_bench.sh`) or the Lua suites in `examples/system_full/test`: start those yourself | By hand, when a driver or a board's files change. Waiting for now |

CI also checks what running a test cannot prove: every board image builds, none can reach an allocator, and the
generated files are up to date.

## Three rules

1. **Do not repeat a test in a slower place** unless it can fail there for another reason.
2. **Write a node's bus tests once, through Blobly Net.** A test names a channel, and the project file says whether that is
   `vcan` or a CAN adapter, so the PC and the bench can run the same test. Blobly Net does the same from Lua and from Python
   (`pip install blobly`, with pytest). New tests are in Python, which can also start a node, make it crash and read its
   memory. The Lua suites stay as they are. `examples/linux_eth/test` is the first suite in Python. `make trace` does not
   read Python tests yet.
   In QEMU and on the Linux port the test's CAN bus is a socket Blobly Net does not speak, so those tests make their own CAN
   frames.
3. **When the bench finds a bug, add a check in the cheapest place that can catch it.** Four bench bugs of one kind gave
   us `scripts/lint_vinit.sh`, which stops the next one at build time.

A test names the requirement it checks with `@verifies`, and a bench run is recorded in
`requirements/verifications.toml` ([requirements/README.md](../requirements/README.md)).

## What is missing, in order

1. **The Lua suites are not in CI**, which has no `vcan` yet. What only they check, such as a gateway's routes on the
   bus, can break without failing a PR.
2. **`domain`, `system_full`'s two-core node, runs whole only on the bench.** Its tests belong on the Linux port.
3. **Memory protection has not run on a board** ([memory-protection.md](memory-protection.md)). It comes first when board
   tests start again.
