/* crash_signal.c — a processor fault on the PC's board (boards/common/crash.c, docs/lifecycle.md "A crash"):
 * Linux makes it a signal, whose handler here writes the core's record and resets the chip, as crash_entry
 * does on a Cortex-M. A debugger sees the signal first.
 *
 * The handler has a stack of its own, so a thread that ran off the end of its stack is recorded too. The
 * reason is given in the bits CFSR and HFSR have for it, so a tester reads this board's record as any other's. */
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <ucontext.h>
#include <unistd.h>
#include "crash.h"
#include "tx_linux.h"

#define CFSR_DACCVIOL    (1u << 1)
#define CFSR_MMARVALID   (1u << 7)
#define CFSR_PRECISERR   (1u << 9)
#define CFSR_BFARVALID   (1u << 15)
#define CFSR_UNDEFINSTR  (1u << 16)
#define CFSR_DIVBYZERO   (1u << 25)
#define HFSR_FORCED      (1u << 30)

static const int g_faults[] = {SIGSEGV, SIGBUS, SIGILL, SIGFPE};
static unsigned char g_stack[65536] __attribute__((aligned(16)));
static int g_core;

static void on_fault(int sig, siginfo_t *si, void *context) {
	const greg_t *reg = ((const ucontext_t *)context)->uc_mcontext.gregs;
	struct crash_regs f = {
	    .hfsr = HFSR_FORCED,
	    .sp = (uint32_t)reg[REG_ESP],
	    .pc = (uint32_t)reg[REG_EIP],
	    .psr = (uint32_t)_tx_linux_vector,
	};
	/* si_code > 0: the processor's own, not a signal somebody sent. SI_KERNEL: it gives no address */
	int known = si->si_code > 0 && si->si_code != SI_KERNEL;
	uint32_t at = known ? (uint32_t)(uintptr_t)si->si_addr : 0u;
	switch (sig) {
	case SIGSEGV:
		f.cfsr = CFSR_DACCVIOL | (known ? CFSR_MMARVALID : 0u);
		f.mmfar = at;
		break;
	case SIGBUS:
		f.cfsr = CFSR_PRECISERR | (known ? CFSR_BFARVALID : 0u);
		f.bfar = at;
		break;
	case SIGILL:
		f.cfsr = CFSR_UNDEFINSTR;
		break;
	default:
		f.cfsr = CFSR_DIVBYZERO;
		break;
	}
	dprintf(2, "board: core %d crashed: %s, instruction 0x%x, address 0x%x\n", g_core, strsignal(sig), (unsigned)f.pc,
	        (unsigned)(sig == SIGSEGV || sig == SIGBUS ? at : 0u));
	crash_record(&f);
}

void crash_signals(int core) {
	g_core = core;
	stack_t stack = {.ss_sp = g_stack, .ss_size = sizeof(g_stack)};
	struct sigaction sa;
	memset(&sa, 0, sizeof(sa));
	sa.sa_sigaction = on_fault;
	sa.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_RESETHAND; /* a fault in the handler ends the process */
	sigfillset(&sa.sa_mask);
	int bad = sigaltstack(&stack, NULL);
	for (unsigned i = 0; i < sizeof(g_faults) / sizeof(g_faults[0]); i++) bad |= sigaction(g_faults[i], &sa, NULL);
	if (bad) {
		perror("board: the fault signals");
		_exit(1);
	}
}
