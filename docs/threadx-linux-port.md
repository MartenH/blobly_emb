# ThreadX on Linux with real cores

`osal/txport_linux` is a ThreadX port for a Linux PC, and `boards/linux` a board that uses it: each core of
a node is a process on a CPU of its own, with its own ThreadX kernel, its preemptive threads and its
interrupts. The cores run at the same time and share only the memory that the chip's cores share.

```sh
make -C examples/linux_two_core test   # a node with two cores, checked from its bus
make -C examples/linux_two_core run    # the same node on vcan0 and vcan1 (make vcan), or on BLOB_CAN0 and BLOB_CAN1
make -C examples/linux_eth test        # a node with CAN and Ethernet, SOME/IP and DoIP
make tap && make -C examples/linux_eth run   # the same node on tap0, where any program on the PC reaches it
make -C examples/system_full/nodes/domain linux   # a board's node, checked by its bench tests (make deps-blobly-net deps-blobly-py first)
make demo-threadx                      # the Loom demo, a kernel per core
make threadx-cores                     # two cores with several threads each, checked for lost ticks and torn records
make -C tools/threadx_amp asan         # AddressSanitizer in ThreadX threads
make threadx-bench                     # what a switch and a period cost
```

ThreadX comes from `make deps`. `boards/linux` also needs a 32-bit C library (Debian and Ubuntu:
`gcc-multilib`).

## Why a port of our own

ThreadX's `ports/linux/gnu` makes every ThreadX thread a pthread and lets one run at a time, by a mutex and
signals. A switch then goes through the kernel twice, and a tick is a sleep in yet another pthread. Its
`ports_smp/linux` has the same design. A process per core already gave us parallel kernels on that port
([threadx-amp.md](threadx-amp.md)), so what needed replacing was the inside of a core.

| x86-64, 1000 ticks a second, both at `-O2` | the pthread port | this port |
|---|---|---|
| semaphore put and get, no switch | 76 to 80 ns | 6 ns |
| semaphore round trip, two switches | 35.7 µs | 0.09 µs |
| a 1 ms period over a busy thread, average | 1.073 ms | 1.000 ms |
| the longest of 1000 such periods | 50 ms | 1.01 to 1.12 ms |

One machine with four CPUs, 2026-12-25: `make threadx-bench`, and `make -C tools/threadx_amp bench-stock` for
the other column. How long the longest period is depends on what else the PC does, since Linux gives no bound.

Linux's own context API was the other candidate, and is what the port uses on CPUs other than x86. A bare switch by `swapcontext` takes 214 ns on that machine,
because it makes a system call to save the signal mask; the port's takes 14 ns. The port handles the mask itself, below.

## How it works

A core is a process, pinned to a CPU, so its kernel's globals and its RAM are its own. A ThreadX thread is a stack, and all of
a core's threads run on the process's one Linux thread. An interrupt is a signal, and preemption is a switch made inside its
handler. Masking interrupts is a flag, without a system call, which is where most of the speed comes from.

**[The port's README](../osal/txport_linux/README.md)** explains each of these, and how to use them: the context switch, signals as
interrupts and their priorities, timers and devices, several cores, the hooks at a thread switch, and what the port cannot do.

## The board

A node on this board is generated and built as a node on any other two-core board is: an image for each core, from
one `ecu.toml` with `[target] kind = "threadx"`. `examples/linux_two_core` is one, and `examples/linux_eth` a node
with one core and Ethernet. The images are 32-bit programs, so
their data has the sizes it has on a Cortex-M, and `boards/linux/xcore.h` and `bootmap.h` say at which addresses
the shared memory and the data flash are.

`chip` (`chip.c`) is what a chip would be: it makes the shared RAM and the data flash, starts the cores, and starts them
again when a tester asks for a reset, when a core crashes or hangs, and when core 0 stops feeding the watchdog, which `chip` plays too. The flash is a file, `build/flash.bin` under `make run`, so the journal is still
there next time.

| As on any board | This board's |
|---|---|
| every generated file, both cores' FB threads, the communication thread | the CAN driver: SocketCAN, or a socket a test holds (`driver/can/can_linux.c`) |
| the signal cells, queues and pools within a core and between them | the receive interrupt (`comm_glue_linux.c`) |
| ThreadX and its thread priorities | ThreadX's port |
| the start of the second core, the lifecycle between them | clocks and the chip's start-up (`board.c`) |
| TCP/IP: NetX Duo, its driver, SOME/IP and DoIP on it | the Ethernet controller: a TAP interface (`eth.c`) |
| ISO-TP, UDS, the shell, the trace, the NvM journal, network management | flash (`flash_linux.c`), the random numbers of a seed (`diag_board.c`) |
| the crash record and what the next start reports of it ([lifecycle.md](lifecycle.md) "A crash") | what a processor fault is: a signal (`crash_signal.c`) |
| the [watchdog](watchdog.md)'s judge, one in each core, and core 0's watch over core 1 | the hardware watchdog behind it (`watchdog.c`): `chip`, which no core can stop, and which does not count while a debugger or Ctrl-Z holds core 0. Ticks that Linux held back are not judged (`tick.c`). Core 1 held alone is a silent core: core 0 restarts the node |

**Memory.** An image's own `.text`, `.rodata`, `.data` and `.bss` are loaded by Linux as any program's, with no linker script, and are
private to its core. `board.c` maps the rest where the generated code expects it:

| Address | What | Who can reach it |
|---|---|---|
| `0x40000000`, 64 KB | the RAM the cores share (`xcore.h`) | both cores read all of it, each writes its own half |
| `0x40010000`, 4 KB | the crash records, which outlive a reset | both cores |
| `0x50000000`, 256 KB | the data flash, a file | core 0 |

**Memory protection.** The shared window is two halves, one for each core to write
([xcore.md](xcore.md#the-shared-window)), and `board.c` maps the other core's half read-only in both. A write there is a crash
of the core that made it, which prints where it was, and the node restarts. Within a core,
nothing separates the application threads' memory, and handlers run with the platform's rights: how a board takes them away
(`boards/common/app_call.c`) is Arm's, so every partition here says `trusted = true`, or the image does
not link. A board's own node built for the PC (below) needs no such line.

`BLOB_CAN0` names the bus: a CAN interface (`vcan0` when it is unset), or `unix:<path>` for a datagram
socket on which each datagram is SocketCAN's `struct can_frame` or `canfd_frame`. The second is what
`examples/linux_two_core/test/bus_test.py` uses, so the test needs no CAN driver in the kernel. `BLOB_CAN1` and
`BLOB_CAN2` are the others. A bus is held by the core that drives it, core 1's process too
([multi-image.md](multi-image.md) "A bus on the second core").

## Ethernet

A node with an eth bus or `[doip]` runs the boards' TCP/IP: NetX Duo, the driver that connects it to a board
(`net/nx_driver_eth.c`), and the SOME/IP and DoIP seams on it (`driver/eth`). Only the controller below them is the PC's own.
`boards/linux/eth.c` has the functions of an STM32H7 board's, and the wire is a **TAP interface**: a network
interface of Linux whose other end is a file. What the PC sends to it the node reads as Ethernet frames, and the reverse.

```text
 any program on the PC            the node's process
   |                                SOME/IP, DoIP            driver/eth
 Linux's TCP/IP, 10.77.0.1          NetX Duo, 10.77.0.50
   |                                nx_driver_eth.c          net
 tap0  ---- Ethernet frames ----  eth.c                      boards/linux
```

`make tap` makes `tap0`, owned by you, with the address 10.77.0.1/24 (`scripts/setup_tap.sh [interface]
[address/prefix]` for others). It needs `sudo` once, and the node then needs no privileges. `BLOB_ETH0` names
another interface. The PC is then a machine on the node's network: `ping 10.77.0.50`, a DoIP tester, a SOME/IP
peer at 10.77.0.1 and Wireshark on `tap0` work as with a board on a cable.

- **Sending and receiving do not block.** A frame that comes raises an interrupt, as the CAN socket does, whose ISR
  wakes NetX's thread, as the ISR of the STM32H7's controller does. A frame the PC does not take is dropped.
- **The link** is up while `tap0` is. `sudo ip link set tap0 down` pulls the cable. The node looks at it as often as at a
  PHY, once a second, and starts without it, or before `tap0` exists.
- **The MAC address** is made from the PC's name and the interface's, so it is the same at every start.
- **Several nodes on one segment** each have an interface, all ports of one bridge, which has the PC's address:

  ```sh
  sudo ip link add br0 type bridge
  sudo ip addr add 10.77.0.1/24 dev br0
  sudo ip link set br0 up
  for t in tap0 tap1; do scripts/setup_tap.sh $t ""; sudo ip link set $t master br0; done
  ```

**The test** of `examples/linux_eth` is in Python. Blobly Net's package is its tester on Ethernet, for SOME/IP and DoIP
(`make deps-blobly-py` fetches it; `make test PYTHON=<python>` for another Python that has it). Its CAN bus is the datagram socket above. It runs in a network namespace, so it changes nothing in the PC's
network. As a user it needs a user namespace too. Where those are restricted, as on a default Ubuntu, use
`make test NETNS="sudo unshare --net"`.

It does not show what the controller does on a chip: descriptor rings, DMA and its memory, the PHY, or what a busy network costs.

## A board's node, and its bench tests

`make linux` in the directory of two of `system_full`'s nodes builds the node for this board and tests it.

In `examples/system_full/nodes/domain` it builds both images of an STM32H755's node and runs
the bench's suites against them, unchanged: the signals between the cores, diagnostics, control of its outputs,
the chain through 30 load FBs, and the shell. The C generated for each core is first compared with the C its H755 image
is made from. `nodes/domain/test/test_blocks.py` then looks into the memory of both cores: every block that core 1 fills
in the pool they share reaches the service on core 0 once and whole, or is counted as dropped, also when it comes as fast
as the cores can, when one of them stands still and when one crashes. It needs `gdb`, to find a variable in an image.

```sh
make deps-blobly-net deps-blobly-py                         # the tester, Blobly Net, and its Python package, both pinned
make -C examples/system_full/nodes/domain linux             # needs no CAN in the kernel
make -C examples/system_full/nodes/domain linux CAN=vcan0   # on a CAN interface (make vcan), as CI runs it
```

`boards/linux/bench.py` gives each suite a node of its own with an erased flash, and runs Blobly Net's own runner on
the project a Lua suite names, or pytest on the one a Python suite's `pytest.ini` names. A node that crashes or stops
fails the suite, whatever its tests found. Without `CAN`, Blobly Net is
on its software bus, UDP multicast on this machine, and `bench.py` passes frames between that and the node's socket.

Four things differ from the board. The handlers run with the platform's rights, though on the board they do not: what
the memory protection stops there is not stopped here. A `[boot]` node is built without a boot manager, so `0x10 02` is refused. An IO point is a word
of memory (`driver/io/io_sim.c`) that no pin drives. And the node's own C must have no Arm in it where this board
builds it, as `domain`'s has not (`target_ext.c`, `domain_m4/m4_glue.c`).

**`telem`**, an STM32H723's node on Ethernet, runs the same way in a network namespace, as `examples/linux_eth`'s test does:

```sh
make -C examples/system_full/nodes/telem linux
```

The PC has the addresses of `telem`'s two partners, the tester and `sysnode`. The bench's Lua suite checks E2E on what `telem`
receives. The tests in Python (`nodes/telem/test`) start the node with its cable out, and check the calls that `bench_test.sh` makes,
that the cyclic event goes on meanwhile, that `sysnode`'s power mode arrives through its multicast group, and that the
[watchdog](watchdog.md) has both threads and restarts neither.

## AddressSanitizer

`make -C examples/linux_two_core run ASAN=1` (or `test`, or `linux_eth`) builds the images with AddressSanitizer. V is told not to check
array bounds in an image, and here such an error stops the node with a report that names the Function Block's function and its line in the
`.v` file, and the calls that led there. `chip` then ends with status 1.

`make linux ASAN=1` does the same for `domain` and `telem`.

It checks the threads' stacks and each core's globals. It does not check the shared window or the data flash, which are at fixed addresses
outside the program. A wild pointer is still a crash that is recorded and restarts the node, as without it.

The images are about three times as large and run slower. Build without `ASAN=1` afterwards to have the ordinary ones back.

## Limits

- **Time is the PC's.** It shows order, preemption and races between cores. It does not show how long the code takes on
  the target, and a loaded PC delays a core by milliseconds.
- **x86 orders memory more strictly than Arm.** A barrier missing between two cores can pass here and fail on the chip.
- **The port's own limits** are in its [README](../osal/txport_linux/README.md): blocking calls, the C library's locks and
  stack use as the shell's `ps` reports it, which means nothing here. The images on `boards/linux` are for x86.
- **No boot manager or display** yet.

## Checks

`scripts/threadx_linux_test.sh` runs ThreadX's own regression suite on the port, `-m32` for the 32-bit one: 96 of
96 pass in 32 bits and 95 of 95 in 64. The 96th, `threadx_thread_basic_execution_test`, passes a pointer through a
32-bit `ULONG` and crashes in 64 bits on ThreadX's port too. A test that fails gets one more try, as in ThreadX's
own runner, since several expect an exact tick.

`make -C tools/threadx_amp cores` and `asan` take `M=-m32`, `SWAPCONTEXT=1` for the switch of other CPUs, and `CROSS=` with
`RUN=` to run on another CPU under QEMU. `cores` has the hooks at a switch (`tx_hooks.c`), a core that Linux stops for 200 ms, ISRs that
the tick interrupts and timers beside doorbells (`tx_late.c`), interrupt priorities (`tx_prio.c`), and two busy cores (`tx_cores.c`). `asan` first has a program with
known errors, each of which must be reported, and correct ones, which must not (`tx_asan.c`).

CI runs `cores` both ways, `asan`, `demo-threadx`, both examples' tests with and without AddressSanitizer, and the bench tests of `domain` and `telem`. The regression suite takes about four minutes and is
run by hand when the port changes; it passes with `TXDEFS=-DTX_LINUX_SWAPCONTEXT` too.
