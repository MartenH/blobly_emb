# The simulated board: a node's image on the PC

`boards/sim_m7` is a board that is a PC. It is QEMU's `mps2-an500` machine, a Cortex-M7, and a node
built for it is the image the board runs: the same generated threads on the same ThreadX port, from
the same compiler with the same optimisation. So a test on the PC runs the code that ships, not a second
implementation of it.

```sh
make -C examples/system_full/nodes/zone_a sim     # build, compare, run, check: needs qemu-system-arm
```

`make sim` builds zone_a twice, for its own board (h723) and for the simulated one, and **compares the
generated C of the two, byte for byte**, the application's and the boot manager's. Then
`sim_test.py` starts the boot manager and the application in QEMU and plays the rest of the edge bus.
CI runs it in the cross job.

## What runs, and what stands in

| The board's own | A stand-in |
|---|---|
| every generated file, and the C it becomes | the CAN driver: frames over a UART (`driver/can/can_sim.c`) |
| the communication thread and the FBs' threads | the receive interrupt that wakes the thread (`comm_glue_sim.c`) |
| the signal cells (`boards/common/ioc.h`, `ioc_pool.c`, `iocb.c`) | IO: a word of memory for each point (`driver/io/io_sim.c`) |
| ThreadX, its Cortex-M7 port, the tick | flash: memory that is programmed once after an erase and outlives a reset (`flash_sim.c`) |
| E2E, ISO-TP, UDS, fault memory, the NvM journal, network management | the random numbers a seed is made of, which are the same every run (`diag_board.c`) |
| the boot manager, the hand-over to it and back | clocks and the start-up of a chip |

What it does not show:

- **Timing.** QEMU counts no cycles, and the DWT counter reads 0. The trace and the load figures
  come from the machine's 25 MHz counter and say how busy the PC is.
- **The chip.** Its CAN controller, caches, DMA, write buffers, flash controller and pins. A board
  driver is still proven on the board.
- **A second core.** A node with a satellite (`domain`) does not build for it, and neither does one
  with Ethernet or a display.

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
frame, and `uds` for a diagnostic request.

## Another node

A ThreadX node of one Cortex-M7 core with only CAN buses builds with

```sh
make BOARD=sim_m7 BUILD=build/sim all image
```

when its Makefile takes the board's defines by name (`$(CAN_DEFS)`, `$(IO_DEFS)`). Its build
directory is its own, so the board's build stays as it was. At most three CAN buses, one for each
UART the machine has to spare.
