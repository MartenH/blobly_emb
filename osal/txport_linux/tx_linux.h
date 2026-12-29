/* tx_linux.h — what the Linux port adds to ThreadX's API: the cores' processes and the interrupts one
 * raises on another (docs/threadx-linux-port.md). */
#ifndef TX_LINUX_H
#define TX_LINUX_H

#define TX_LINUX_CORES 8
#define TX_LINUX_IRQS  32

/* Once, before the first fork: the interrupt lines between the cores, in shared memory. A single
 * core needs neither call. */
int tx_linux_cores_init(void);

/* The same for cores that share no parent to fork from: each gives a mapping of one shared, zeroed
 * TX_LINUX_LINES_SIZE bytes. */
#define TX_LINUX_LINES_SIZE 4096
void tx_linux_cores_at(void *shared);

/* In a core's process, before tx_kernel_enter: which core it is. */
void tx_linux_core_set(int core);

/* What runs on this core when interrupt `irq` (0..31) is raised on it: an ISR, with the ThreadX
 * calls an ISR may make. Attach it from tx_application_define or a thread. An interrupt with
 * nothing attached is dropped. */
void tx_linux_irq_attach(int irq, void (*isr)(int irq));

/* How urgent a line of this core is, or the tick (TX_LINUX_IRQ_TICK): 0 the most, 15 the least. A more urgent one
 * interrupts the ISR of a less urgent one; an equal or less urgent one waits until that is done. All start at
 * TX_LINUX_IRQ_PRIORITY_DEFAULT, where no ISR is interrupted. From tx_application_define or a thread, and it counts from
 * the next ISR on. 0, or -1 for a line or a priority that does not exist. */
#define TX_LINUX_IRQ_TICK             (-1)
#define TX_LINUX_IRQ_PRIORITIES       16
#define TX_LINUX_IRQ_PRIORITY_DEFAULT 8
int tx_linux_irq_priority(int irq, unsigned priority);

/* Raise interrupt `irq` on `core`, from a thread or ISR of any core or from an ordinary pthread (a
 * helper that waits in a blocking call, say). Raises that come before the ISR has run are one. One raised
 * before the core's kernel started is taken when it starts. */
void tx_linux_irq_raise(int core, int irq);

/* Let a file descriptor raise `irq` on this core when it has something to read, from a running
 * thread, after tx_linux_irq_attach: a socket is then a device with an interrupt. It becomes non-blocking. The ISR
 * may also run when nothing came. 0, or -1 where the descriptor cannot (it must take O_ASYNC:
 * sockets, pipes, terminals and TAP interfaces do, a timerfd or an eventfd does not). */
int tx_linux_irq_fd(int irq, int fd);

/* A timer that raises `irq` on this core every `period_us` microseconds, for what a tick is too coarse for; 0
 * stops it. From a running thread, after tx_linux_irq_attach. One to an irq: a second call sets the period anew. Expiries that come
 * before the ISR has run are one, as with any interrupt. 0, or -1, also for a period under the minimum: signals that
 * come faster than they are handled leave the threads no time. */
#define TX_LINUX_TIMER_MIN_US 20
int tx_linux_timer(int irq, unsigned period_us);

/* The program may define this: called at a tick that has just come, after the kernel's part of it, in the tick's
 * ISR. Not at one the machine was late with, so no time counts here in which this core did not run. `interrupted`
 * is what the tick interrupted, numbered as below, and `context` its ucontext_t; NULL when the tick was taken where
 * the core had nothing to run, or had its interrupts off until then. */
void tx_linux_tick_notify(int interrupted, const void *context) __attribute__((weak));

/* The ISR running, as a Cortex-M numbers it: 15 the tick, 16 + irq; 0 in a thread. */
extern volatile int _tx_linux_vector;

#endif
