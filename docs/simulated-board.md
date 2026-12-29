# The simulated board: a node's image on the PC

`boards/sim_m7` is a board that is a PC. It is QEMU's `mps2-an500` machine, a Cortex-M7, and a node
built for it is the image the board runs: the same generated threads on the same ThreadX port, from
the same compiler with the same optimisation. So a test on the PC runs the code that ships, not a second
implementation of it.

```sh
make -C examples/system_full/nodes/h723_node sim     # build, compare, run, check: needs qemu-system-arm
```

`make sim` builds h723_node twice, for its own board (h723) and for the simulated one, and **compares the
generated C of the two, byte for byte**, the application's and the boot manager's. Then
`sim_test.py` starts the boot manager and the application in QEMU and plays the rest of canfd_net,
and `sim_crash_test.py` crashes the application on purpose ([below](#crashing-it-on-purpose)) and hangs it
([below](#hanging-it-on-purpose)), until the boot manager holds it back ([below](#an-application-that-cannot-start)). CI runs
both in the cross job, and a node with four threads of application code besides
([below](#application-code-that-misbehaves)).

## What runs, and what stands in

| The board's own | A stand-in |
|---|---|
| every generated file, and the C it becomes | the CAN driver: frames over a UART (`driver/can/can_sim.c`) |
| the communication thread and the FBs' threads | the receive interrupt that wakes the thread (`comm_glue_sim.c`) |
| the signal cells (`boards/common/ioc.h`, `ioc_pool.c`, `iocb.c`) | IO: a word of memory for each point (`driver/io/io_sim.c`) |
| ThreadX, its Cortex-M7 port, the tick | flash: memory that is programmed once after an erase and outlives a reset (`flash_sim.c`) |
| E2E, ISO-TP, UDS, fault memory, the NvM journal, network management | the random numbers a seed is made of, which are the same every run (`diag_board.c`) |
| the boot manager, the hand-over to it and back | clocks and the start-up of a chip |
| the watchdog's judge in the tick (`boards/common/watch.c`) | the hardware watchdog behind it: the machine's own (`watchdog.c`) |

What it does not show:

- **Timing.** QEMU counts no cycles, and the DWT counter reads 0. The trace and the load figures
  come from the machine's 25 MHz counter and say how busy the PC is.
- **The chip.** Its CAN controller, caches, DMA, write buffers, flash controller and pins. A board
  driver is still proven on the board.
- **A second core.** A node with a satellite (`h755_node`) does not build for it, and neither does one
  with Ethernet or a display. `h755_node` runs on the [Linux board](threadx-linux-port.md#a-boards-node-and-its-bench-tests)
  instead.

## The wire

Each CAN bus is one of the machine's UARTs, which QEMU hands to the test as a socket. A frame is

```
0xB5 | flags | length | identifier, 4 bytes little-endian | data | checksum
```

with flag bit 0 for CAN-FD and bit 1 for a 29-bit identifier, and the checksum the sum of every byte
between the sync byte and itself. The driver keeps the rules of a controller: a frame that arrives
with its receive queue full is lost and counted, a classic bus receives no FD frame, and an FD
payload is padded up to a length a controller can send.

`boards/sim_m7/sim_m7.py` starts a node and gives a test its buses: `send`, `cyclic`, `wait` for a
frame, `uds` for a diagnostic request and `shell` for a line to the node's shell.

## Crashing it on purpose

`sim_crash_test.py` starts the node with QEMU's debugger port open (`Node.debugger()`), stops the
processor at a function of its choosing, changes registers and lets go: a pointer that leads nowhere,
a program counter that does, a stack pointer that does, a write to the program, a jump into data, and a
stack with no room left, in a handler, in the comm thread and in an interrupt. What follows is the image's own doing. It
records the crash and resets ([lifecycle.md](lifecycle.md) "A crash"), QEMU restarts it, and the test
reads the DTC and the crash's data identifier over UDS.

The memory protection unit is the processor's own ([memory-protection.md](memory-protection.md#the-map)).
QEMU gives this machine 8 regions unless told otherwise, and `sim_m7.py` asks for the 16 a Cortex-M7 on
the boards has.

Two things differ from a board:

- QEMU does not say in DHCSR that a debugger is attached, so the breakpoint a board stops at first is
  passed over.
- QEMU does not model `CCR.BFHFNMIGN`. Where a board ignores the crash code's own read of a stack that
  is not there, QEMU gives up (`Lockup: can't escalate 3 to HardFault`). A crash with the stack
  pointer outside every memory is therefore on the list of board tests, not in this one.

## Hanging it on purpose

The same way `sim_crash_test.py` hangs the node: it sends a thread into a loop, or into a wait of 50 days, and
lets go. The [watchdog](watchdog.md) finds it, records it and resets, and the test reads who was late and what
ran over UDS after the restart, and how many ticks it took.

| what hangs | found by | after |
|---|---|---|
| a handler never ends | the tick: its thread is late, and it is what ran | 100 ms |
| its thread waits for something that never comes | the tick: its thread is late, and nothing ran | 100 ms |
| the comm thread waits for something that never comes | the tick | 1 s |
| the comm thread never ends, above every other | the tick: the threads below it are late, and it is what ran | 100 ms |
| a handler never ends in its first call | the tick: its thread's first pass is late | 1 s |
| the comm thread turns the interrupts off and never ends | the hardware watchdog | its warning |
| the CAN interrupt never ends | the hardware watchdog | its warning |

The machine's watchdog warns with an interrupt that nothing masks, so the last two records say what ran. An
STM32H7's does not warn: there the record says no more than that it was the watchdog.

## An application that cannot start

`sim_crash_test.py` ends as many starts in a row as it takes for the boot manager to stay
([bootloader.md](bootloader.md#an-application-that-cannot-start-req-boot-021)): by a crash, by a hang, and by a crash
before the threads run. It asks the boot manager over UDS what it holds back, keeps a session open over the minute, lets
the next start fail too, and then one succeed. Nobody waits for that minute: `Node.pass_time()` moves the counter behind
`board_now_us()` on.

The test's other crashes and hangs come faster than a real ECU's, so it says after each restart that the application ran
well (`Node.ran_well()`), as the application says itself after 10 s.

## Application code that misbehaves

h723_node's handlers run without privileges on this board ([memory-protection.md](memory-protection.md#the-call)),
so `sim_crash_test.py` also plays an application with a bug. It loads `boards/sim_m7/misdeeds.c` into the
RAM of the stopped machine, opens that for execution, and turns one call of a handler to a function there.
That function runs where the handler would have: without privileges, on the application's stack. The image
itself is the one that ships.

- **It is stopped**, and the memory it aimed at is as it was, when it writes to the platform's memory, to
  the words on either side of its own, to the stack its thread's platform code uses, to the program, to a
  peripheral, or to the registers that reset the chip and turn the protection off; when it reads the
  platform's memory; when it asks for privileges first; when it makes a system call; when its stack runs
  over; and when its stack pointer is in another thread's stack as an interrupt comes. Each is recorded
  with the thread and the handler, most with the address too, and the node restarts.
- **It does no harm**, and the node goes on, when it asks for privileges and does no more, when it is
  interrupted and switched out in the middle, also with its stack full, and when it ends with every
  register spoiled.

`scripts/app_threads_check.sh` runs what no node in the repo has: four threads with application code of
their own. It builds h723_node for this board with the two FBs and the two services of `scripts/app_threads/`,
and `check.py` lets one FB interrupt the other inside a handler. Both keep their registers, and neither
reaches the other's memory even then. The services pass blocks through a pool all the while, each whole and
in order. Then they misuse it: one has the platform copy the platform's memory into its buffer, or a block
over an FB's memory, one asks for the other's end, for a call its side does not have, or for an end there
is none of, and an FB that is no service asks for one. Each is recorded and the node restarts, with nothing
copied.

## The helper core's fence

The H755's Cortex-M4 has [one fixed memory map around its whole image](memory-protection.md#the-helper-core).
QEMU has no H755, but it has a board with a Cortex-M4 and 8 MPU regions, `mps2-an386`.
`scripts/fence_check.sh` builds system_full's `h755_node_m4` for it: a scratch copy of the tree in which
the H755's addresses and its clock are changed to that machine's, and nothing else. The memory it shares
with the Cortex-M7 is plain RAM there, and `scripts/fence/check.py` plays the owner: it opens the window
and releases the core.

- **Inside**, the image runs: it takes the release, answers the layout request, publishes its signals and
  its blocks and goes on.
- **It may** read the owner's half of the shared memory, write its own half, and ring the owner.
- **It is stopped** when it writes the owner's half, its own program, a peripheral or the clocks it could
  reach before the fence, and when it reads the parameter journal, the other core's program or RAM, or
  address 0. Each is recorded with the address, and the core restarts.

What this cannot say is that the H755's own registers lie where the map has them: that is checked against
the reference manual (`tools/mpumap`), and on the board.

## Another node

A ThreadX node of one Cortex-M7 core with only CAN buses builds with

```sh
make BOARD=sim_m7 BUILD=build/sim all image
```

when its Makefile takes the board's defines by name (`$(CAN_DEFS)`, `$(IO_DEFS)`). Its build
directory is its own, so the board's build stays as it was. At most three CAN buses, one for each
UART the machine has to spare.
