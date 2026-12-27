# ThreadX on Linux

A ThreadX port for a Linux PC: `tx_port.h` and `tx_linux.c` replace ThreadX's `ports/linux/gnu`, and `tx_linux.h`
is what the port adds to ThreadX's API. ThreadX's own sources are unchanged. A program has one kernel for each core,
each in a process of its own, so the cores run at the same time.

Build ThreadX's `common/src/*.c` (without `tx_misra.c`) and `tx_linux.c` with this directory on the include path, and link
with `-lrt`. `tools/threadx_amp` has programs that use it, and [threadx-linux-port.md](../../docs/threadx-linux-port.md)
says why it exists and what blobly_emb does with it.

## Threads and the context switch

**A thread is a stack.** All ThreadX threads of a core run on the process's one Linux thread, so exactly one runs, as on
the core. `tx_thread_create` maps 256 KB for the thread with a guard page below it. The stack it is given is a target's
size, too small for Linux, and stays unused.

**On x86 the switch is a few instructions of assembly**, `_tx_linux_switch(save, sp)`:

1. Push the registers a C function must preserve, and the floating-point control words, on the running thread's stack.
2. Store the stack pointer in that thread's control block.
3. Load the next thread's.
4. Pop its registers and return, to where that thread called the same function.

A new thread's stack is made by hand to look as if it had called the function too, so the first switch to it returns into its
start.

**On other CPUs the C library's `swapcontext` does the same.** `-DTX_LINUX_SWAPCONTEXT` selects it on x86. It also saves the
signal mask, which is a system call: 218 ns for a switch against 16 ns. A semaphore round trip, with two switches and
the kernel's work, takes 0.86 µs against 0.09. A C library without it (musl) needs a switch of its own here.

**Preemption is the same switch, made inside a signal handler.** Linux stores all registers of the interrupted thread on that
thread's stack before it calls the handler. So the handler can switch to another thread and leave the interrupted one with its
handler unfinished. When that thread is switched back in, its handler returns and Linux restores the registers.

## Signals as interrupts

| Interrupt | Linux signal | Set up by |
|---|---|---|
| the tick | `SIGALRM`, from a POSIX timer | the port, when the kernel starts |
| lines 0 to 31, raised by any core | `SIGURG` | `tx_linux_irq_attach`, `tx_linux_irq_raise` |
| lines 0 to 31, raised by a timer | `SIGURG` | `tx_linux_irq_attach`, `tx_linux_timer` |
| lines 0 to 31, raised by a file descriptor | `SIGIO` | `tx_linux_irq_attach`, `tx_linux_irq_fd` |

Each core has its own tick and its own 32 lines (`TX_LINUX_IRQS`), on up to 8 cores (`TX_LINUX_CORES`).

The signal handler records what came. If interrupts are masked it returns, and `TX_RESTORE` takes what was recorded.
Otherwise it runs the ISR, then those of the other interrupts that wait, and if one of them made a higher thread ready it
switches to that thread at once. Masking is a flag in the process, so `TX_DISABLE` and `TX_RESTORE` make no system call.

An ISR is an ordinary function that may call what ThreadX allows in an ISR. The port has done the
`_tx_thread_context_save` part before it.

Two things differ from the interrupts of a chip:

- **Linux decides when.** A signal takes microseconds as a rule, and nothing bounds it.
- **A line has no enable bit.** One with nothing attached drops what comes.

Two raises of a line before its ISR has begun are one, as with an interrupt controller's pending bit. Ticks are counted instead: when Linux
holds a core up, the ones it missed are taken one after another, so ThreadX's clock stays right and no timer loses time.

A program that has to know how long its threads have really been running defines `tx_linux_tick_notify`. The port calls it
in the tick's ISR, only at a tick that has just come and not at one it catches up on, and says what the tick interrupted.
blobly_emb's watchdog judges its threads there.

The port owns the three signals. A handler of your own for another signal must block them while it runs (`sa_mask`), so
that no switch is made inside it, and may do nothing with ThreadX but call `tx_linux_irq_raise`.

### Priorities

Every line has a priority, 0 to 15, and so has the tick. 0 is the most urgent. A more urgent interrupt interrupts the ISR of a less urgent
one; an equal or less urgent one waits until that ISR is done. All start at 8, so no ISR is interrupted until a program asks
for it:

```c
tx_linux_irq_priority(CAN_IRQ, 4);            /* may interrupt the tick and every line left at 8 */
tx_linux_irq_priority(SAMPLE_IRQ, 12);        /* the tick and the others may interrupt this one's ISR */
tx_linux_irq_priority(TX_LINUX_IRQ_TICK, 6);
```

- **Of those that wait**, the most urgent goes first. Among equals the lowest line does, and the tick last.
- **An ISR that must not be interrupted** for a moment masks interrupts, as a thread does: `TX_DISABLE` or `tx_interrupt_control`.
- **Threads** come after all ISRs. One that an inner ISR wakes runs when the outermost is done.
- **The hooks** of an inner ISR (below) come between those of the outer one.

Linux has no priority levels for signals, but a handler can block other signals while it runs (`sa_mask`), so a signal for each
priority would give the same nesting. What comes while interrupts are masked would still have to be sorted here, since
that mask is a flag Linux does not know. So the port does both in one place: a signal only says that something came, and the
port picks the ISR. While one runs that a more urgent interrupt could interrupt, the signals are unblocked.

That takes two system calls, about 0.3 µs beside the 2 µs of raising a line and running its ISR. An ISR that nothing in use
can interrupt runs without them. A line raised in the middle of a less urgent ISR is in its own after 1.5 µs, as from a
thread.

## A timer

For whole ticks use `tx_timer_create`. For something finer, `tx_linux_timer` raises a line every so many microseconds,
20 or more, since signals that come faster than they are handled leave the threads no time:

```c
#define SAMPLE_IRQ 5

static void sample_isr(int irq) { tx_semaphore_put(&g_sample); }

/* in a thread */
tx_linux_irq_attach(SAMPLE_IRQ, sample_isr);
tx_linux_timer(SAMPLE_IRQ, 250); /* every 250 µs; 0 stops it */
```

## A device

A socket, a pipe, a terminal or a TAP network interface is a device with a receive interrupt:

```c
tx_linux_irq_attach(CAN_IRQ, can_isr);
tx_linux_irq_fd(CAN_IRQ, sock); /* becomes non-blocking */
```

The ISR, or a thread it wakes, reads until there is nothing left, because one interrupt may stand for several messages. Descriptors that Linux
sends no `SIGIO` for, a `timerfd` for instance, are refused with -1. For anything else that blocks, use a helper pthread that
waits and calls `tx_linux_irq_raise`.

## Several cores

Each core is a forked process that runs `tx_kernel_enter`:

```c
tx_linux_cores_init();            /* before the first fork */
for (int core = 0; core < 2; core++) {
	if (fork() == 0) {
		tx_linux_core_set(core);
		tx_kernel_enter();
	}
}
```

- **Data** goes through memory the processes share, `mmap` with `MAP_SHARED` before the fork. ThreadX's own objects
  belong to one core and cannot be used from another.
- **A doorbell** tells another core to look: `tx_linux_irq_raise(core, irq)` sets the line's bit in shared memory and sends that
  core's process a signal. From one core to the other and back, waking a thread on each, takes about 40 µs.
- **Protection** comes with the processes. A core cannot reach another's memory, and `mprotect` makes a shared page read-only
  in the cores that may not write it. A forbidden write stops the core that made it.

### Memory

`.text`, `.rodata`, `.data` and `.bss` need nothing: Linux loads them, code and constants read-only, and each core's process has its
own `.data` and `.bss`. There is no start-up code to write and no linker script. Only memory that cores share is mapped, in
one of two ways.

**The cores are forks of one program.** Map the memory before the fork and keep a pointer to it, or put variables in a section of their own
and map that. GNU ld and lld define `__start_` and `__stop_` symbols for a section whose name is a C identifier:

```c
/* whole pages, or the mapping takes a neighbour along */
__attribute__((section("shared_ram"), aligned(4096))) struct { int speed; char fill[4092]; } g_shared;
extern char __start_shared_ram[], __stop_shared_ram[];

/* before the fork; it starts as zeros, whatever its initialiser says */
mmap(__start_shared_ram, __stop_shared_ram - __start_shared_ram, PROT_READ | PROT_WRITE,
     MAP_SHARED | MAP_FIXED | MAP_ANONYMOUS, -1, 0);
```

Every core has it at the same address, so a pointer into it holds in all of them. A pointer to anything else reads the
core's own copy, without a fault.

**The cores are different programs**, as the images of a chip are. A launcher makes the memory with `memfd_create` and starts the programs, and
each maps it at the same fixed address, with `MAP_FIXED_NOREPLACE` so that a clash is an error. The kernel's interrupt
lines are given to `tx_linux_cores_at` from such a mapping. `boards/linux` works this way.

### Between the threads of a core

Within a core all threads can reach all memory, as without an MPU. Only the guard page under each stack is protected.
Separating them would take a change of page protection in the hooks below, and data laid out in pages by thread.

## The hooks at a thread switch

With `TX_ENABLE_EXECUTION_CHANGE_NOTIFY` the kernel calls the same hooks as on a Cortex-M:
`_tx_execution_thread_enter` and `_exit`, and `_tx_execution_isr_enter` and `_exit`. A thread's enter and exit take turns, and
`_tx_thread_current_ptr` is the thread that comes or goes in both. ThreadX's Cortex-M port differs in two places:

- It calls the enter hook with interrupts enabled. Here they are masked in every hook, so a race between that hook and an
  interrupt does not show on the PC.
- It calls the exit hook also when the core leaves idle and no thread has run. Here that call does not come.

## AddressSanitizer

Compile ThreadX, the port and the application with `-fsanitize=address -fno-omit-frame-pointer`, and an error in any thread or
ISR stops the program with a report: a write past an array on a stack, a global or a `malloc` block, use of freed memory, and,
with `ASAN_OPTIONS=detect_stack_use_after_return=1`, use of a local after its function returned. A used-up stack hits its guard
page and is reported as `stack-overflow`. The port tells the sanitizer of each switch, so it knows whose stack is in use.

It does not see an overflow from one member of a struct into the next, or inside a ThreadX byte or block pool, whose memory is
one array to it. Nor does it check memory shared through `mmap`. A ThreadX stack passed to `tx_thread_create` is unused, so an
overflow of the target's size does not show either. A program with a `SIGSEGV` of its own needs `ASAN_OPTIONS=handle_segv=0`.

## Limits

- **A blocking Linux call blocks the threads below it.** A higher thread still preempts it; those of its own
  priority or lower wait until it returns.
- **The C library's locks are not ThreadX's.** Two threads of one core may not both be inside `printf` or
  `malloc`: mask interrupts around them.
- **Stack use as ThreadX reports it** means nothing, since the stacks are the port's own.
- **Shadow stacks (CET) must be off** on x86, as they are by default.
- **CPUs:** x86-64 and i386 are tested in full. Arm64 and RISC-V (64 bits) pass this repo's checks under QEMU's user
  emulation; neither has run on a real one. Emulated RISC-V loses a signal between two cores in about one run of fifty, which
  x86 never did.
