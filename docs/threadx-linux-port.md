# ThreadX on Linux with real cores

`osal/txport_linux` is a ThreadX port for a Linux PC, and `boards/linux` a board that uses it: each core of
a node is a process on a CPU of its own, with its own ThreadX kernel, its preemptive threads and its
interrupts. The cores run at the same time and share only the memory that the chip's cores share.

```sh
make -C examples/linux_two_core test   # a node with two cores, checked from its bus
make -C examples/linux_two_core run    # the same node on vcan0 (make vcan), or on BLOB_CAN0
make demo-threadx                      # the Loom demo, a kernel per core
make threadx-cores                     # two cores with several threads each, checked for lost ticks and torn records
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

Linux's own context API was the other candidate. A bare switch by `swapcontext` takes 214 ns on that machine,
because it makes a system call to save the signal mask; the port's takes 14 ns. The port handles the mask itself, below.

## How it works

**A core is a process**, so its kernel's globals and its RAM are its own, and a stray pointer in one
core cannot reach another's. The processes are pinned, one to a CPU.

**A thread is a stack.** All of a core's ThreadX threads run on the process's one Linux thread, so
exactly one runs. A switch saves the callee-saved registers and changes the stack pointer.

**An interrupt is a signal.** The tick is a POSIX timer, another core's doorbell a `tgkill`, and a device
a file descriptor with something to read (`tx_linux_irq_fd`, on which the CAN socket is). The handler runs
the ISR. If that made a higher thread ready, the handler switches to it there and then: Linux has put the
interrupted thread's registers on that thread's stack, so it is simply left with its handler unfinished, and
the handler returns when the thread is switched back in.

**Masking interrupts is a flag.** `TX_DISABLE` sets it and a handler that finds it set only records what came.
`TX_RESTORE` takes what was recorded. No system call is made, which is where most of the speed comes from.

**Late ticks are made up.** When Linux holds a core up, the ticks it missed are taken at once afterwards, each
with the timers it sets off. ThreadX's clock agrees with the machine's again, and no timer has lost time.

`tx_linux.c` states the rules that hold this together at its top.

## The board

A node on this board is generated and built as a node on any other two-core board is: an image for each core, from
one `ecu.toml` with `[target] kind = "threadx"`. `examples/linux_two_core` is one. The images are 32-bit programs, so
their data has the sizes it has on a Cortex-M, and `boards/linux/xcore.h` and `bootmap.h` say at which addresses
the shared memory and the data flash are.

`chip` (`chip.c`) is what a chip would be: it makes the shared RAM and the data flash, starts the cores, and starts them
again when a tester asks for a reset or a core crashes. The flash is a file, `build/flash.bin` under `make run`, so the journal is still
there next time.

| As on any board | This board's |
|---|---|
| every generated file, both cores' FB threads, the communication thread | the CAN driver: SocketCAN, or a socket a test holds (`driver/can/can_linux.c`) |
| the signal cells, queues and pools within a core and between them | the receive interrupt (`comm_glue_linux.c`) |
| ThreadX and its thread priorities | ThreadX's port |
| the start of the second core, the lifecycle between them | clocks and the chip's start-up (`board.c`) |
| ISO-TP, UDS, the shell, the trace, the NvM journal, network management | flash (`flash_linux.c`), the random numbers of a seed (`diag_board.c`) |
| the crash record and what the next start reports of it ([lifecycle.md](lifecycle.md) "A crash") | what a processor fault is: a signal (`crash_signal.c`) |

**Memory protection.** Of the shared window, the two pages with a single writer are mapped read-only in the core
that only reads them (`board.c`); a write there is a crash of that core, which prints where it was, and the node restarts. The
rest of the window holds cells of both directions on the same pages, so it is writable from both. Within a core,
nothing separates the application threads' memory, and handlers run with the platform's rights: how a board takes them away
(`boards/common/app_call.c`) is Arm's, so every partition here says `trusted = true`.

`BLOB_CAN0` names the bus: a CAN interface (`vcan0` when it is unset), or `unix:<path>` for a datagram
socket on which each datagram is SocketCAN's `struct can_frame` or `canfd_frame`. The second is what
`examples/linux_two_core/test/bus_test.py` uses, so the test needs no CAN driver in the kernel. `BLOB_CAN1` and
`BLOB_CAN2` are the others.

## Limits

- **Time is the PC's.** It shows order, preemption and races between cores. It does not show how long the code takes on
  the target, and a loaded PC delays a core by milliseconds.
- **x86 orders memory more strictly than Arm.** A barrier missing between two cores can pass here and fail on the chip.
- **A blocking Linux call blocks the threads below it.** A higher thread still preempts it; those of its own
  priority or lower wait until it returns. Use `tx_linux_irq_fd`, or a helper pthread that calls `tx_linux_irq_raise`.
- **The C library's locks are not ThreadX's.** Two threads of one core may not both be inside `printf` or
  `malloc`: mask interrupts around them. Images on `boards/linux` use neither.
- **Stacks are the port's own**, 256 KB with a guard page under each, whatever `tx_thread_create` is given. Stack use as
  ThreadX reports it (the shell's `ps`) means nothing here.
- **x86-64 and i386 only.** Another CPU needs its own `_tx_linux_switch` and first stack frame. Shadow stacks
  (CET) must be off, as they are by default.
- **No boot manager**, so `[boot]` does not build. No Ethernet, display or IO points yet, and no doorbell for the
  buffer pools the cores share (`BOARD_DOORBELL`): a service that waits for one looks every 100 ms.

## Checks

`scripts/threadx_linux_test.sh` runs ThreadX's own regression suite on the port, `-m32` for the 32-bit one: 96 of
96 pass in 32 bits and 95 of 95 in 64. The 96th, `threadx_thread_basic_execution_test`, passes a pointer through a
32-bit `ULONG` and crashes in 64 bits on ThreadX's port too. A test that fails gets one more try, as in ThreadX's
own runner, since several expect an exact tick.

CI runs `threadx-cores` (with `tx_late.c`: a core Linux stops for 200 ms), `demo-threadx` and the example's test. The regression suite takes about four minutes and is
run by hand when the port changes.
