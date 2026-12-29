/* tx_linux.c — the ThreadX port for Linux: context switch, interrupts, tick, idle
 * (docs/threadx-linux-port.md).
 *
 * One process is one core and its ThreadX threads all run on the process's one Linux thread, each on
 * a stack of its own, so exactly one runs, as on the core. An interrupt is a signal:
 *
 *   the tick      a POSIX timer, TX_TIMER_TICKS_PER_SECOND
 *   a doorbell    tx_linux_irq_raise, from another core's process
 *   a device      a file descriptor with something to read (tx_linux_irq_fd)
 *   a timer       a POSIX timer of its own (tx_linux_timer)
 *
 * A signal handler runs on the stack of the thread it interrupts, and the kernel has put that thread's
 * registers there. So preemption is an ordinary switch made from inside the handler: the thread is left
 * with its handler unfinished, and when it is switched back in, the handler returns and Linux restores
 * the registers. A preempted thread and one that waits are therefore switched the same way.
 *
 * The rules that hold it together:
 *   - _tx_linux_int_off is the core's interrupt mask. Every switch is made with it set, and
 *     whoever is switched in clears it, taking what became pending meanwhile (int_on).
 *   - a handler first records its interrupt, then acts on it if the mask is clear. So a thread
 *     switched out inside a handler takes no interrupt along with it.
 *   - the signals are blocked while a handler runs. They are unblocked before a switch, since the
 *     thread switched to may not be inside a handler, whose return would do it, and while an ISR runs
 *     that a more urgent one may interrupt.
 *   - priorities are the port's own: a signal says that something came, and next_irq which ISR runs. */
#ifndef _GNU_SOURCE
#  define _GNU_SOURCE
#endif
#define TX_SOURCE_CODE
#include "tx_api.h"
#include "tx_initialize.h"
#include "tx_thread.h"
#include "tx_timer.h"
#include "tx_linux.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

/* -DTX_LINUX_SWAPCONTEXT takes the switch of every other CPU on x86 too */
#if !defined(__x86_64__) && !defined(__i386__) && !defined(TX_LINUX_SWAPCONTEXT)
#define TX_LINUX_SWAPCONTEXT
#endif
#ifdef TX_LINUX_SWAPCONTEXT
#include <ucontext.h>
#endif

/* gdb passes these on without stopping, and an unhandled SIGURG is ignored */
#define SIG_TICK SIGALRM
#define SIG_BELL SIGURG
#define SIG_FD   SIGIO

#define GUARD 4096
#define BARRIER() __asm__ volatile("" ::: "memory")

#if defined(TX_ENABLE_EXECUTION_CHANGE_NOTIFY) || defined(TX_EXECUTION_PROFILE_ENABLE)
extern VOID _tx_execution_thread_enter(VOID);
extern VOID _tx_execution_thread_exit(VOID);
extern VOID _tx_execution_isr_enter(VOID);
extern VOID _tx_execution_isr_exit(VOID);
#define NOTIFY(what) _tx_execution_##what()
#else
#define NOTIFY(what) ((void)0)
#endif

#ifdef TX_LINUX_TICK_HOOK /* ThreadX's regression tests run their ISR in the tick */
extern VOID TX_LINUX_TICK_HOOK(VOID);
#endif

VOID _tx_timer_interrupt(VOID);

#if defined(__has_feature)
#  if __has_feature(address_sanitizer)
#    define TX_LINUX_ASAN
#  endif
#endif
#if defined(__SANITIZE_ADDRESS__) && !defined(TX_LINUX_ASAN)
#  define TX_LINUX_ASAN
#endif

/* ---- the switch ---- */

/* Save the callee-saved registers and the floating-point control words on this stack, its pointer in *save, and
 * go on where `sp` was saved. The caller-saved ones the compiler has spilled at the call. */
VOID _tx_linux_switch(VOID **save, VOID *sp);

#ifdef TX_LINUX_SWAPCONTEXT
/* What the C library saves is in a ucontext_t at the top of the thread's mapping, and "its stack pointer" is
 * where that is, always. It holds the signal mask too, which costs a system call. All switches are made with the
 * signals unblocked (switch_out), so the mask that comes back is the right one, inside a handler as well. */
#define CONTEXT_SIZE ((sizeof(ucontext_t) + 63u) & ~(size_t)63u)

VOID _tx_linux_switch(VOID **save, VOID *sp) {
#ifdef TX_LINUX_ASAN
	/* the sanitizer's own swapcontext warns that it knows no stack switches; it is told of ours */
	volatile int back = 0;
	if (getcontext(*save) != 0) abort();
	if (back) return;
	back = 1;
	setcontext(sp);
#else
	if (swapcontext(*save, sp) == 0) return;
#endif
	abort();
}
#elif defined(__x86_64__)
__asm__(".text\n.p2align 4\n.globl _tx_linux_switch\n.type _tx_linux_switch,@function\n"
        "_tx_linux_switch:\n"
        ".cfi_startproc\n"
        "	pushq %rbp\n	.cfi_adjust_cfa_offset 8\n	.cfi_rel_offset rbp,0\n"
        "	pushq %rbx\n	.cfi_adjust_cfa_offset 8\n	.cfi_rel_offset rbx,0\n"
        "	pushq %r12\n	.cfi_adjust_cfa_offset 8\n	.cfi_rel_offset r12,0\n"
        "	pushq %r13\n	.cfi_adjust_cfa_offset 8\n	.cfi_rel_offset r13,0\n"
        "	pushq %r14\n	.cfi_adjust_cfa_offset 8\n	.cfi_rel_offset r14,0\n"
        "	pushq %r15\n	.cfi_adjust_cfa_offset 8\n	.cfi_rel_offset r15,0\n"
        "	subq $8,%rsp\n	.cfi_adjust_cfa_offset 8\n"
        "	stmxcsr (%rsp)\n	fnstcw 4(%rsp)\n"
        "	movq %rsp,(%rdi)\n"
        "	movq %rsi,%rsp\n"
        "	ldmxcsr (%rsp)\n	fldcw 4(%rsp)\n"
        "	addq $8,%rsp\n	.cfi_adjust_cfa_offset -8\n"
        "	popq %r15\n	.cfi_adjust_cfa_offset -8\n	.cfi_restore r15\n"
        "	popq %r14\n	.cfi_adjust_cfa_offset -8\n	.cfi_restore r14\n"
        "	popq %r13\n	.cfi_adjust_cfa_offset -8\n	.cfi_restore r13\n"
        "	popq %r12\n	.cfi_adjust_cfa_offset -8\n	.cfi_restore r12\n"
        "	popq %rbx\n	.cfi_adjust_cfa_offset -8\n	.cfi_restore rbx\n"
        "	popq %rbp\n	.cfi_adjust_cfa_offset -8\n	.cfi_restore rbp\n"
        "	ret\n"
        ".cfi_endproc\n.size _tx_linux_switch,.-_tx_linux_switch\n");
#define SAVED_REGS 6
#else
#ifdef __SSE__
#define SSE_SAVE "	stmxcsr (%esp)\n"
#define SSE_LOAD "	ldmxcsr (%esp)\n"
#else
#define SSE_SAVE
#define SSE_LOAD
#endif
__asm__(".text\n.p2align 4\n.globl _tx_linux_switch\n.type _tx_linux_switch,@function\n"
        "_tx_linux_switch:\n"
        ".cfi_startproc\n"
        "	movl 4(%esp),%eax\n	movl 8(%esp),%edx\n"
        "	pushl %ebp\n	.cfi_adjust_cfa_offset 4\n	.cfi_rel_offset ebp,0\n"
        "	pushl %ebx\n	.cfi_adjust_cfa_offset 4\n	.cfi_rel_offset ebx,0\n"
        "	pushl %esi\n	.cfi_adjust_cfa_offset 4\n	.cfi_rel_offset esi,0\n"
        "	pushl %edi\n	.cfi_adjust_cfa_offset 4\n	.cfi_rel_offset edi,0\n"
        "	subl $8,%esp\n	.cfi_adjust_cfa_offset 8\n" SSE_SAVE
        "	fnstcw 4(%esp)\n"
        "	movl %esp,(%eax)\n"
        "	movl %edx,%esp\n" SSE_LOAD
        "	fldcw 4(%esp)\n"
        "	addl $8,%esp\n	.cfi_adjust_cfa_offset -8\n"
        "	popl %edi\n	.cfi_adjust_cfa_offset -4\n	.cfi_restore edi\n"
        "	popl %esi\n	.cfi_adjust_cfa_offset -4\n	.cfi_restore esi\n"
        "	popl %ebx\n	.cfi_adjust_cfa_offset -4\n	.cfi_restore ebx\n"
        "	popl %ebp\n	.cfi_adjust_cfa_offset -4\n	.cfi_restore ebp\n"
        "	ret\n"
        ".cfi_endproc\n.size _tx_linux_switch,.-_tx_linux_switch\n");
#define SAVED_REGS 4
#endif

/* ---- AddressSanitizer ----
 *
 * It keeps a shadow of every stack and must know which one the program runs on, so each switch is
 * announced before and after. Both are made with the mask set: a signal in between records its
 * interrupt and returns. */
/* where the scheduler's own context was switched out */
#ifdef TX_LINUX_SWAPCONTEXT
static ucontext_t g_idle_context;
static VOID *g_idle_sp = &g_idle_context;
#else
static VOID *g_idle_sp;
#endif

#ifdef TX_LINUX_ASAN
#include <sanitizer/asan_interface.h>
#include <sanitizer/common_interface_defs.h>
static const VOID *g_idle_stack; /* the scheduler's: the process's own, which the first switch leaves */
static size_t g_idle_stack_size;

static VOID *g_idle_frames;

/* What it holds of a context's locals (detect_stack_use_after_return) is kept here while that is switched out. */
static VOID **frames_of(TX_THREAD *t) {
	return t ? &t->tx_thread_linux_frames : &g_idle_frames;
}

/* the switch to `t`, or to the scheduler (NULL), begins; `keep` NULL: what is held for the one that leaves goes */
static VOID announce(VOID **keep, TX_THREAD *t) {
	if (t) __sanitizer_start_switch_fiber(keep, (CHAR *)t->tx_thread_linux_stack + GUARD, TX_LINUX_STACK_SIZE);
	else __sanitizer_start_switch_fiber(keep, g_idle_stack, g_idle_stack_size);
}

/* and is done: `self` runs */
static VOID switched(TX_THREAD *self) {
	const VOID *from;
	size_t size;
	VOID *frames = *frames_of(self);
	*frames_of(self) = NULL;
	__sanitizer_finish_switch_fiber(frames, &from, &size);
	if (!g_idle_stack) {
		g_idle_stack = from;
		g_idle_stack_size = size;
	}
}

static VOID switch_to(VOID **save, TX_THREAD *self, TX_THREAD *next) {
	/* a thread at its end is not switched back in */
	int ends = self && (self->tx_thread_state == TX_COMPLETED || self->tx_thread_state == TX_TERMINATED);
	announce(ends ? NULL : frames_of(self), next);
	_tx_linux_switch(save, next ? next->tx_thread_linux_sp : g_idle_sp);
	switched(self);
}

/* `t` was switched out and will not go on: a switch to it and back, without leaving this stack, lets go of its locals */
static VOID frames_drop(TX_THREAD *t) {
	if (!t->tx_thread_linux_frames) return;
	TX_INTERRUPT_SAVE_AREA
	TX_DISABLE
	TX_THREAD *self = _tx_thread_current_ptr;
	announce(frames_of(self), t);
	switched(t);
	announce(NULL, self);
	switched(self);
	TX_RESTORE
}

/* no trace of the frames a stack held when its thread was terminated */
#define STACK_CLEAN(m) __asan_unpoison_memory_region((CHAR *)(m) + GUARD, TX_LINUX_STACK_SIZE)
#else
#define switched(self) ((void)0)
#define frames_drop(t) ((void)0)
#define switch_to(save, self, next) _tx_linux_switch(save, (next) ? (next)->tx_thread_linux_sp : g_idle_sp)
#define STACK_CLEAN(m) ((void)0)
#endif

/* ---- state ---- */

volatile UINT _tx_linux_int_off = 1; /* the core's interrupt mask */
volatile UINT _tx_linux_pending;     /* ticks waiting, and two flags: */
#define BELL 0x80000000u /* look at the interrupt lines */
#define TICK 0x40000000u /* a tick has just come; the other ones waiting are late */
#define LATE (TICK - 1u)
volatile UINT _tx_linux_sigs_blocked; /* the signals are blocked now */
volatile int _tx_linux_vector;       /* the ISR running, numbered as on a Cortex-M: 15 the tick, 16 + irq */
static const VOID *g_context;        /* the ucontext_t of what the signal handler running here interrupted, else NULL */

static sigset_t g_sigs;
static pid_t g_pid, g_tid;

/* the cores' interrupt lines: `raised` is written by every core, the rest by its own */
typedef struct {
	unsigned raised;
	pid_t pid, tid; /* tid 0: not started */
} __attribute__((aligned(64))) line_t;
static line_t g_own_line[1];
static line_t *g_lines = g_own_line;
static int g_n_lines = 1;
static int g_core;
static void (*volatile g_isr[TX_LINUX_IRQS])(int irq);
static unsigned g_attached;  /* the lines that have one */
static volatile unsigned g_waiting; /* raised, and their ISR has not begun: touched with the mask set */
static unsigned g_fd_irqs;   /* the lines a file descriptor raises */
static unsigned g_own_raised; /* raised by those and by the timers: this process's own, so not in the shared line */
static timer_t g_timer[TX_LINUX_IRQS];
static unsigned g_timers; /* the lines that have one */

/* interrupt priorities, 0 the most urgent; [0] is the tick's, then the lines' */
#define PRIORITY(irq) g_priority[(irq) - TX_LINUX_IRQ_TICK]
#define NO_ISR TX_LINUX_IRQ_PRIORITIES /* what a thread runs at: every interrupt is more urgent */
static UCHAR g_priority[1 + TX_LINUX_IRQS] = {[0 ... TX_LINUX_IRQS] = TX_LINUX_IRQ_PRIORITY_DEFAULT};
static UINT g_most_urgent = TX_LINUX_IRQ_PRIORITY_DEFAULT; /* of the tick and the attached lines */
static volatile UINT g_running = NO_ISR;                   /* of the ISR running */

static VOID fatal(const char *what) {
	perror(what);
	_exit(1);
}

static VOID sigs_unblock(VOID) {
	if (_tx_linux_sigs_blocked) {
		_tx_linux_sigs_blocked = 0; /* before: a handler taken in the call sets and clears it itself */
		BARRIER();
		sigprocmask(SIG_UNBLOCK, &g_sigs, NULL);
	}
}

static VOID sigs_block(VOID) {
	sigprocmask(SIG_BLOCK, &g_sigs, NULL);
	_tx_linux_sigs_blocked = 1; /* after: a handler taken before it leaves this 0 */
}

/* ---- scheduling: all of it with the mask set ---- */

/* Leave the context whose stack pointer goes in *save, `self` or the scheduler (NULL), for the thread the
 * kernel has chosen, or for the scheduler when there is none. Returns when this context is chosen again. */
static VOID switch_out(TX_THREAD *self) {
	VOID **save = self ? &self->tx_thread_linux_sp : &g_idle_sp;
	int e = errno; /* the process's, so a thread's own only if it is kept here */
	const VOID *context = g_context; /* so is this */
	sigs_unblock();
	TX_THREAD *next = _tx_thread_execute_ptr;
	if (next) {
		_tx_thread_current_ptr = next;
		next->tx_thread_run_count++;
		_tx_timer_time_slice = next->tx_thread_time_slice;
		NOTIFY(thread_enter);
		if (next != self) switch_to(save, self, next);
	} else {
		switch_to(save, self, (TX_THREAD *)NULL);
	}
	g_context = context;
	errno = e;
}

/* the running thread stops running: what every ThreadX port does to its bookkeeping */
static VOID thread_out(TX_THREAD *self) {
	NOTIFY(thread_exit);
	if (_tx_timer_time_slice) {
		self->tx_thread_time_slice = _tx_timer_time_slice;
		_tx_timer_time_slice = 0;
	}
	_tx_thread_current_ptr = TX_NULL;
	switch_out(self);
}

/* The timer thread has the timers of an earlier tick still to do. */
static int timers_busy(VOID) {
#ifdef TX_TIMER_PROCESS_IN_ISR
	return 0;
#else
	return _tx_timer_expired || _tx_timer_thread.tx_thread_state == TX_READY;
#endif
}

/* Is there a tick to take now? When the machine was late, the ticks it owes are taken one
 * after another, each once the timer thread is done with the one before, as if they had come in time:
 * ThreadX's clock and every timer are then right again before any thread runs, and a thread that one
 * of them woke finds it later than it asked. A tick that has just come waits for nothing, since a thread
 * that keeps the timer thread from running still sees the clock advance. */
static int tick_waits(VOID) {
	UINT p = _tx_linux_pending;
	return PRIORITY(TX_LINUX_IRQ_TICK) < g_running && ((p & TICK) || ((p & LATE) && !timers_busy()));
}

/* The interrupt to take now, the most urgent one of those more urgent than what runs: a line, TX_LINUX_IRQ_TICK, or
 * NO_IRQ. Among equals the lowest line goes first, and the tick last. */
#define NO_IRQ (TX_LINUX_IRQ_TICK - 1)
static int next_irq(VOID) {
	if ((_tx_linux_pending & BELL) && (__atomic_fetch_and(&_tx_linux_pending, ~BELL, __ATOMIC_RELAXED) & BELL)) {
		unsigned raised = __atomic_exchange_n(&g_lines[g_core].raised, 0u, __ATOMIC_SEQ_CST);
		raised |= __atomic_exchange_n(&g_own_raised, 0u, __ATOMIC_RELAXED);
		g_waiting |= raised & g_attached;
	}
	int first = NO_IRQ;
	UINT priority = g_running;
	for (unsigned w = g_waiting; w; w &= w - 1u) {
		int irq = __builtin_ctz(w);
		if (PRIORITY(irq) < priority) {
			first = irq;
			priority = PRIORITY(irq);
		}
	}
	return tick_waits() && PRIORITY(TX_LINUX_IRQ_TICK) < priority ? TX_LINUX_IRQ_TICK : first;
}

static VOID tick_isr(int interrupted) {
	UINT came = __atomic_fetch_and(&_tx_linux_pending, ~TICK, __ATOMIC_RELAXED) & TICK;
	__atomic_fetch_sub(&_tx_linux_pending, 1u, __ATOMIC_RELAXED);
#ifdef TX_LINUX_TICK_HOOK
	TX_LINUX_TICK_HOOK();
#endif
	_tx_timer_interrupt();
	if (came && tx_linux_tick_notify) tx_linux_tick_notify(interrupted, g_context);
}

/* Run an interrupt's ISR: with the mask clear and the signals unblocked where a more urgent one could come, and
 * else with both as they are, which saves the two system calls. */
static VOID isr_run(int irq) {
	int interrupted = _tx_linux_vector;
	UINT outer = g_running, blocked = _tx_linux_sigs_blocked;
	void (*isr)(int) = NULL; /* the tick's */
	_tx_thread_system_state++;
	_tx_linux_vector = 16 + irq;
	NOTIFY(isr_enter);
	g_running = PRIORITY(irq);
	if (irq != TX_LINUX_IRQ_TICK) {
		g_waiting &= ~(1u << irq);
		isr = g_isr[irq];
	}
	if (g_most_urgent < g_running) _tx_linux_int_restore(0);
	if (isr) isr(irq);
	else tick_isr(interrupted);
	_tx_linux_int_off = 1;
	BARRIER();
	/* as it was, so that a signal handler ends with them blocked: else the next signal could come before it has
	 * returned, and the one after that, each on top of the last on this stack */
	if (blocked && !_tx_linux_sigs_blocked) sigs_block();
	g_running = outer;
	NOTIFY(isr_exit);
	_tx_linux_vector = interrupted;
	_tx_thread_system_state--;
}

static VOID take_pending(VOID) {
	for (int irq = next_irq(); irq != NO_IRQ; irq = next_irq()) {
		do isr_run(irq);
		while ((irq = next_irq()) != NO_IRQ);
		if (_tx_thread_system_state != 0) return; /* inside an ISR: the outermost one switches */
		TX_THREAD *self = _tx_thread_current_ptr;
		if (self && self != _tx_thread_execute_ptr && _tx_thread_preempt_disable == 0) thread_out(self);
	}
}

/* clear the mask, leaving nothing behind it that could be taken */
static VOID int_on(VOID) {
	for (;;) {
		take_pending();
		BARRIER();
		_tx_linux_int_off = 0;
		BARRIER();
		if (!(_tx_linux_pending & BELL) && !tick_waits()) return;
		_tx_linux_int_off = 1;
		BARRIER();
	}
}

/* TX_RESTORE found the mask clear, and something pending or the signals blocked: an ISR runs inside a handler, or
 * in the idle core's scheduler, and what comes from now on must reach it */
VOID _tx_linux_int_take(VOID) {
	_tx_linux_int_off = 1;
	const VOID *outer = g_context;
	g_context = NULL;
	BARRIER();
	sigs_unblock();
	int_on();
	g_context = outer;
}

VOID _tx_thread_system_return(VOID) {
	UINT was = _tx_linux_int_disable();
	thread_out(_tx_thread_current_ptr);
	if (was == 0) int_on(); /* else the mask is the thread's own: it stays */
}

UINT _tx_thread_interrupt_control(UINT new_posture) {
	UINT was = _tx_linux_int_disable();
	_tx_linux_int_restore(new_posture);
	return was;
}

/* ---- signals ---- */

static VOID note(const siginfo_t *si) {
	if (si->si_signo == SIG_BELL) {
		if (si->si_code == SI_TIMER) __atomic_fetch_or(&g_own_raised, 1u << si->si_value.sival_int, __ATOMIC_RELAXED);
		/* a timer's too: Linux keeps no doorbell's signal beside one that waits */
		__atomic_fetch_or(&_tx_linux_pending, BELL, __ATOMIC_RELAXED);
	} else if (si->si_signo == SIG_FD) {
		/* one signal may stand for several descriptors: each line's ISR runs and looks */
		__atomic_fetch_or(&g_own_raised, g_fd_irqs, __ATOMIC_RELAXED);
		__atomic_fetch_or(&_tx_linux_pending, BELL, __ATOMIC_RELAXED);
	} else if (si->si_code == SI_TIMER) {
		/* the expiries this signal stands for: ThreadX's clock keeps up with the machine's */
		__atomic_fetch_add(&_tx_linux_pending, 1u + (UINT)si->si_overrun, __ATOMIC_RELAXED);
		__atomic_fetch_or(&_tx_linux_pending, TICK, __ATOMIC_RELAXED);
	}
}

static void on_signal(int sig, siginfo_t *si, void *uc) {
	if ((pid_t)syscall(SYS_gettid) != g_tid) { /* sent to the process and taken by a helper thread */
		syscall(SYS_tgkill, g_pid, g_tid, sig);
		return;
	}
	note(si);
	if (_tx_linux_int_off) return;
	int e = errno;
	const VOID *outer = g_context;
	_tx_linux_int_off = 1;
	_tx_linux_sigs_blocked = 1;
	g_context = uc;
	BARRIER();
	int_on();
	g_context = outer;
	_tx_linux_sigs_blocked = 0; /* the return unblocks them, or something above has */
	errno = e;
}

/* ---- start, idle ---- */

static UCHAR g_memory[TX_LINUX_MEMORY_SIZE] __attribute__((aligned(16)));

VOID _tx_initialize_low_level(VOID) {
	_tx_linux_int_off = 1;
	_tx_initialize_unused_memory = g_memory;
}

/* a timer that sends `signo`, with `value`, to the core's own Linux thread */
static int timer_make(timer_t *timer, int signo, int value) {
	struct sigevent ev;
	memset(&ev, 0, sizeof(ev));
	ev.sigev_notify = SIGEV_THREAD_ID;
	ev.sigev_signo = signo;
	ev.sigev_value.sival_int = value;
#ifndef sigev_notify_thread_id
#define sigev_notify_thread_id _sigev_un._tid
#endif
	ev.sigev_notify_thread_id = g_tid;
	return timer_create(CLOCK_MONOTONIC, &ev, timer);
}

static int timer_every(timer_t timer, unsigned long long ns) {
	struct itimerspec every;
	every.it_interval.tv_sec = (time_t)(ns / 1000000000u);
	every.it_interval.tv_nsec = (long)(ns % 1000000000u);
	every.it_value = every.it_interval;
	return timer_settime(timer, 0, &every, NULL);
}

VOID _tx_linux_start_interrupts(VOID) {
	struct sigaction sa;
	timer_t tick;

	g_pid = getpid();
	g_tid = (pid_t)syscall(SYS_gettid);
	sigemptyset(&g_sigs);
	sigaddset(&g_sigs, SIG_TICK);
	sigaddset(&g_sigs, SIG_BELL);
	sigaddset(&g_sigs, SIG_FD);
	memset(&sa, 0, sizeof(sa));
	sa.sa_sigaction = on_signal;
	sa.sa_flags = SA_SIGINFO | SA_RESTART;
	sa.sa_mask = g_sigs;
	if (sigaction(SIG_TICK, &sa, NULL) != 0 || sigaction(SIG_BELL, &sa, NULL) != 0 || sigaction(SIG_FD, &sa, NULL) != 0)
		fatal("tx_linux: sigaction");
	sigprocmask(SIG_UNBLOCK, &g_sigs, NULL);

	/* the tid, then a look at what was raised before it stood there: tx_linux_irq_raise does the
	 * two the other way round, so one of them sees the other's */
	line_t *line = &g_lines[g_core];
	line->pid = g_pid;
	__atomic_store_n(&line->tid, g_tid, __ATOMIC_SEQ_CST);
	if (__atomic_load_n(&line->raised, __ATOMIC_SEQ_CST)) {
		__atomic_fetch_or(&_tx_linux_pending, BELL, __ATOMIC_RELAXED);
	}

	if (timer_make(&tick, SIG_TICK, 0) != 0) fatal("tx_linux: timer_create");
	if (timer_every(tick, 1000000000u / TX_TIMER_TICKS_PER_SECOND) != 0) fatal("tx_linux: timer_settime");
}

/* The scheduler's context, on the process's own stack: it runs when no thread is ready. */
VOID _tx_thread_schedule(VOID) {
	_tx_linux_int_off = 1;
	for (;;) {
		take_pending();
		if (_tx_thread_execute_ptr) {
			switch_out(TX_NULL);
			continue;
		}
		if (!_tx_linux_sigs_blocked) {
			sigs_block();
			continue; /* one may have come just before: look again, then wait */
		}
		siginfo_t si;
		if (sigwaitinfo(&g_sigs, &si) > 0) note(&si);
	}
}

/* ---- a thread's stack ---- */

static VOID first_run(VOID) {
	switched(_tx_thread_current_ptr);
	g_context = NULL;
	int_on();
	_tx_thread_shell_entry();
}

VOID _tx_thread_stack_build(TX_THREAD *t, VOID (*function_ptr)(VOID)) {
	(VOID)function_ptr; /* always _tx_thread_shell_entry */
	frames_drop(t); /* of its last run, when it is reset */
	if (!t->tx_thread_linux_stack) {
		CHAR *m = mmap(NULL, GUARD + TX_LINUX_STACK_SIZE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
		if (m == MAP_FAILED || mprotect(m, GUARD, PROT_NONE) != 0) fatal("tx_linux: a thread's stack");
		t->tx_thread_linux_stack = m;
	}
	STACK_CLEAN(t->tx_thread_linux_stack);
#ifdef TX_LINUX_SWAPCONTEXT
	CHAR *low = (CHAR *)t->tx_thread_linux_stack + GUARD;
	ucontext_t *c = (ucontext_t *)(low + TX_LINUX_STACK_SIZE - CONTEXT_SIZE);
	if (getcontext(c) != 0) fatal("tx_linux: getcontext");
	/* this may be an ISR, which has them blocked */
	sigdelset(&c->uc_sigmask, SIG_TICK);
	sigdelset(&c->uc_sigmask, SIG_BELL);
	sigdelset(&c->uc_sigmask, SIG_FD);
	c->uc_link = NULL;
	c->uc_stack.ss_sp = low;
	c->uc_stack.ss_size = TX_LINUX_STACK_SIZE - CONTEXT_SIZE;
	makecontext(c, first_run, 0);
	t->tx_thread_linux_sp = c;
#else
	/* as if first_run's caller had called _tx_linux_switch: control words, registers, the
	 * return into first_run, and a null return address where a backtrace ends */
	uintptr_t *sp = (uintptr_t *)((CHAR *)t->tx_thread_linux_stack + GUARD + TX_LINUX_STACK_SIZE - 64);
	*--sp = 0;
	*--sp = (uintptr_t)first_run;
	for (int i = 0; i < SAVED_REGS; i++) *--sp = 0;
	UINT *fp = (UINT *)((UCHAR *)sp - 8);
	fp[0] = 0x1F80u; /* MXCSR and the x87 control word at process start */
	fp[1] = 0x037Fu;
	t->tx_thread_linux_sp = fp;
#endif

	/* the kernel's stack checks look at the caller's stack, where nothing runs */
	t->tx_thread_stack_ptr = (VOID *)((CHAR *)t->tx_thread_stack_end - 8);
	*((ULONG *)t->tx_thread_stack_ptr) = 0;
}

VOID _tx_linux_stack_free(TX_THREAD *t) {
	frames_drop(t);
	if (t->tx_thread_linux_stack) {
		STACK_CLEAN(t->tx_thread_linux_stack);
		munmap(t->tx_thread_linux_stack, GUARD + TX_LINUX_STACK_SIZE);
	}
	t->tx_thread_linux_stack = NULL;
}

/* ---- the tick ---- */

VOID _tx_timer_interrupt(VOID) {
	TX_INTERRUPT_SAVE_AREA
	TX_DISABLE /* a more urgent ISR may set a timer, or read the clock */
	_tx_timer_system_clock++;
	if (_tx_timer_time_slice && --_tx_timer_time_slice == 0) _tx_timer_expired_time_slice = TX_TRUE;
	if (*_tx_timer_current_ptr) {
		_tx_timer_expired = TX_TRUE;
	} else if (++_tx_timer_current_ptr == _tx_timer_list_end) {
		_tx_timer_current_ptr = _tx_timer_list_start;
	}
	TX_RESTORE
	if (_tx_timer_expired) _tx_timer_expiration_process();
	if (_tx_timer_expired_time_slice) _tx_thread_time_slice();
}

ULONG _tx_linux_time_stamp(VOID) {
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (ULONG)((uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec);
}

/* ---- the cores ---- */

int tx_linux_cores_init(void) {
	void *l = mmap(NULL, TX_LINUX_LINES_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	if (l == MAP_FAILED) return -1;
	tx_linux_cores_at(l);
	return 0;
}

_Static_assert(TX_LINUX_CORES * sizeof(line_t) <= TX_LINUX_LINES_SIZE, "TX_LINUX_LINES_SIZE");
void tx_linux_cores_at(void *shared) {
	g_lines = shared;
	g_n_lines = TX_LINUX_CORES;
}

void tx_linux_core_set(int core) {
	if (core >= 0 && core < g_n_lines) g_core = core;
}

/* the mask is set */
static VOID most_urgent_find(VOID) {
	UINT p = PRIORITY(TX_LINUX_IRQ_TICK);
	for (unsigned a = g_attached; a; a &= a - 1u) {
		int irq = __builtin_ctz(a);
		if (PRIORITY(irq) < p) p = PRIORITY(irq);
	}
	g_most_urgent = p;
}

void tx_linux_irq_attach(int irq, void (*isr)(int irq)) {
	if (irq < 0 || irq >= TX_LINUX_IRQS) return;
	unsigned bit = 1u << irq;
	TX_INTERRUPT_SAVE_AREA
	TX_DISABLE
	g_isr[irq] = isr;
	g_attached = isr ? g_attached | bit : g_attached & ~bit;
	g_waiting &= g_attached;
	most_urgent_find();
	TX_RESTORE
}

int tx_linux_irq_priority(int irq, unsigned priority) {
	if (irq < TX_LINUX_IRQ_TICK || irq >= TX_LINUX_IRQS || priority >= TX_LINUX_IRQ_PRIORITIES) return -1;
	TX_INTERRUPT_SAVE_AREA
	TX_DISABLE
	PRIORITY(irq) = (UCHAR)priority;
	most_urgent_find();
	TX_RESTORE
	return 0;
}

void tx_linux_irq_raise(int core, int irq) {
	if (core < 0 || core >= g_n_lines || irq < 0 || irq >= TX_LINUX_IRQS) return;
	line_t *line = &g_lines[core];
	/* A signal every time: whoever raised one that still stands may not have come to its own yet. */
	__atomic_fetch_or(&line->raised, 1u << irq, __ATOMIC_SEQ_CST);
	pid_t tid = __atomic_load_n(&line->tid, __ATOMIC_SEQ_CST);
	if (tid) {
		int e = errno;
		syscall(SYS_tgkill, line->pid, tid, SIG_BELL);
		errno = e;
	}
}

int tx_linux_irq_fd(int irq, int fd) {
	struct f_owner_ex to = {F_OWNER_TID, g_tid};
	if (irq < 0 || irq >= TX_LINUX_IRQS) return -1;
	int flags = fcntl(fd, F_GETFL);
	if (fcntl(fd, F_SETOWN_EX, &to) != 0 || fcntl(fd, F_SETFL, flags | O_ASYNC | O_NONBLOCK) != 0) return -1;
	if (!(fcntl(fd, F_GETFL) & O_ASYNC)) { /* Linux ignores it where it has no such signal to send */
		fcntl(fd, F_SETFL, flags);
		return -1;
	}
	g_fd_irqs |= 1u << irq;
	/* what arrived before this raised nothing */
	syscall(SYS_tgkill, g_pid, g_tid, SIG_FD);
	return 0;
}

int tx_linux_timer(int irq, unsigned period_us) {
	int ok = 0;
	if (irq < 0 || irq >= TX_LINUX_IRQS || !g_tid || (period_us && period_us < TX_LINUX_TIMER_MIN_US)) return -1;
	TX_INTERRUPT_SAVE_AREA
	TX_DISABLE /* two threads may set one */
	if (g_timers & 1u << irq) {
		ok = timer_every(g_timer[irq], period_us * 1000ull);
	} else if (period_us) {
		ok = timer_make(&g_timer[irq], SIG_BELL, irq);
		if (ok == 0) {
			g_timers |= 1u << irq;
			ok = timer_every(g_timer[irq], period_us * 1000ull);
		}
	}
	TX_RESTORE
	return ok;
}
