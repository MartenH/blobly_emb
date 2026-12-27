/* crash.c — a processor fault is recorded and the ECU restarts (docs/lifecycle.md "A crash").
 *
 * Every fault handler, and every interrupt without one, branches to crash_entry: the ThreadX images'
 * from tx_initialize_low_level.S, the bare images' from startup.c. The watchdog's judge goes there too, from
 * the tick (watch.c). It writes this core's record (crash.h) and resets the chip; the next start reports it
 * ([[fault]] on = "crash") and drops it.
 *
 * With a debugger connected (DHCSR.C_DEBUGEN) the core stops at the breakpoint below instead, with
 * the stack as the fault left it; `continue` records and resets.
 *
 * What the record's writer can rely on is little: the stack may be gone, and any pointer may be
 * wrong. So it runs with FAULTMASK set and CCR.BFHFNMIGN on, where a data access that faults is
 * ignored instead of locking the core up; it starts the main stack afresh, since it never returns;
 * and it is compiled without the FPU, whose lazily saved registers would be written through the
 * crashed thread's stack at the first FPU instruction.
 *
 * On the Linux board a fault is a signal, and boards/linux/crash_signal.c is the entry; the record is
 * written here all the same. */
#include "bootmap.h"
#include "crash.h"

#ifndef CRASH_ADDR
#error "crash.c: this board's bootmap.h names no crash record (CRASH_ADDR)"
#endif

#if defined(CORE_CM4) || defined(BOARD_SATELLITE)
#define CRASH_CORE 1u
#else
#define CRASH_CORE 0u
#endif
#define CRASH_SECOND 1u /* the second core, whose record this one writes when that core is silent */

#ifdef BLOB_LINUX
#define CRASH_DSB() __atomic_thread_fence(__ATOMIC_SEQ_CST)
#define NO_FPU
#else
#define CRASH_DSB() __asm__ volatile("dsb" ::: "memory")
#define NO_FPU __attribute__((target("general-regs-only")))
#endif

#define CRASH_REC(core) ((volatile uint32_t *)CRASH_ADDR + (core) * CRASH_WORDS)

/* gen_crash.v reserves an entry as four words */
_Static_assert(sizeof(struct crash_thread) == 4 * sizeof(void *), "struct crash_thread is four words");

static const struct crash_thread *g_crash_threads;

void crash_bind(struct crash_thread *t, const void *tcb, uint32_t id, const volatile uint32_t *running) {
	t->tcb = tcb;
	t->id = id;
	t->running = running;
	t->next = g_crash_threads;
	g_crash_threads = t;
}

uint32_t crash_read(uint32_t core, uint32_t *w) {
	if (core >= CRASH_CORES) return 0;
	const volatile uint32_t *r = CRASH_REC(core);
	if (!crash_valid(r)) return 0;
	for (uint32_t i = 0; i < CRASH_WORDS; i++) w[i] = r[i];
	return 1;
}

/* the check word of the record an earlier run left of the second core, 0 = none */
static uint32_t g_second_old;

void crash_second_starts(void) {
	const volatile uint32_t *r = CRASH_REC(CRASH_SECOND);
	g_second_old = crash_valid(r) ? r[CRASH_W_CHECK] : 0u;
}

void crash_clear(uint32_t core) {
	if (core >= CRASH_CORES) return;
	CRASH_REC(core)[CRASH_W_MAGIC] = 0;
	CRASH_DSB();
	if (core == CRASH_SECOND) g_second_old = 0;
}

/* the thread ThreadX is running: absent (address 0) in an image without it */
extern void *_tx_thread_current_ptr __attribute__((weak));

#define CFSR_MMARVALID (1u << 7)
/* MSTKERR, STKERR: the processor could not push the frame, so what lies where it belongs is not one. A
 * stack that ran into its guard (mpu.h) ends this way */
#define CFSR_NO_FRAME ((1u << 4) | (1u << 12))

/* past the threads any node has: a list a wild write bent into a ring ends here */
#define CRASH_THREADS_MAX 64u

/* the exception being handled */
NO_FPU static uint32_t crash_exception(void) {
#ifdef BLOB_LINUX
	return 3u; /* every signal is what a HardFault is on a board */
#else
	uint32_t ipsr;
	__asm__ volatile("mrs %0, ipsr" : "=r"(ipsr));
	return ipsr & 0x1FFu;
#endif
}

/* the vector of an interrupt in progress, from the interrupt controller: the lowest, where several are */
NO_FPU static uint32_t crash_active(void) {
	const volatile uint32_t *iabr = (const volatile uint32_t *)0xE000E300u;
	uint32_t shcsr = *(const volatile uint32_t *)0xE000ED24u;
	for (uint32_t i = 0; i < 8; i++) {
		if (iabr[i] != 0) return 16u + 32u * i + (uint32_t)__builtin_ctz(iabr[i]);
	}
	return shcsr & (1u << 11) ? 15u : shcsr & (1u << 10) ? 14u : 11u; /* SysTick, PendSV, else SVC */
}

NO_FPU static const struct crash_thread *crash_thread(const void *tcb) {
	const struct crash_thread *t = g_crash_threads;
	for (uint32_t i = 0; t != 0 && i < CRASH_THREADS_MAX; i++, t = t->next) {
		if (t->tcb == tcb) return t;
	}
	return 0;
}

uint32_t crash_thread_id(const void *tcb) {
	const struct crash_thread *t = crash_thread(tcb);
	return t != 0 ? t->id : 0u;
}

NO_FPU static void crash_where(volatile uint32_t *r) {
	r[CRASH_W_THREAD] = CRASH_NO_THREAD;
	r[CRASH_W_HANDLER] = CRASH_NO_HANDLER;
	if (r[CRASH_W_VECTOR] != 0 || &_tx_thread_current_ptr == 0 || _tx_thread_current_ptr == 0) return;
	r[CRASH_W_THREAD] = CRASH_UNNAMED;
	const struct crash_thread *t = crash_thread(_tx_thread_current_ptr);
	if (t == 0) return;
	uint32_t running = t->running != 0 ? *t->running : 0u;
	r[CRASH_W_THREAD] = t->id;
	if (running != 0) r[CRASH_W_HANDLER] = running - 1u;
}

/* A record is not one while it is written: its magic goes first and comes last */
NO_FPU static void record_open(volatile uint32_t *r) {
	r[CRASH_W_MAGIC] = 0;
	CRASH_DSB();
}

NO_FPU static void record_close(volatile uint32_t *r) {
	r[CRASH_W_CHECK] = crash_check(r);
	CRASH_DSB();
	r[CRASH_W_MAGIC] = CRASH_MAGIC;
	CRASH_DSB();
}

/* one more crash in a row, over the record of the one before it */
NO_FPU static void record_next(volatile uint32_t *r) {
	uint32_t before = crash_valid(r) ? r[CRASH_W_COUNT] : 0u;
	record_open(r);
	r[CRASH_W_COUNT] = before < CRASH_COUNT_MAX ? before + 1u : CRASH_COUNT_MAX;
	r[CRASH_W_NEW] = 1u;
}

/* a record with nothing of the program in it */
NO_FPU static void record_bare(uint32_t core, uint32_t exception, uint32_t address, uint32_t hfsr) {
	volatile uint32_t *r = CRASH_REC(core);
	record_next(r);
	for (uint32_t i = CRASH_W_EXCEPTION; i < CRASH_W_NEW; i++) r[i] = 0;
	r[CRASH_W_EXCEPTION] = exception;
	r[CRASH_W_HANDLER] = CRASH_NO_HANDLER;
	r[CRASH_W_ADDRESS] = address;
	r[CRASH_W_HFSR] = hfsr;
	record_close(r);
}

void crash_refused(uint32_t core, uint32_t address, uint32_t access) {
	if (core < CRASH_CORES) record_bare(core, CRASH_REFUSED, address, access);
}

void crash_watchdog(void) {
	record_bare(CRASH_CORE, CRASH_WATCHDOG, 0u, 0u);
}

int crash_ended_the_run(void) {
	int ended = 0;
	for (uint32_t core = 0; core < CRASH_CORES; core++) {
		volatile uint32_t *r = CRASH_REC(core);
		if (!crash_valid(r) || r[CRASH_W_NEW] == 0u) continue;
		record_open(r);
		r[CRASH_W_NEW] = 0;
		record_close(r);
		ended = 1;
	}
	return ended;
}

void crash_name_refused(uint32_t core, uint32_t address, uint32_t access) {
	if (core >= CRASH_CORES) return;
	volatile uint32_t *r = CRASH_REC(core);
	if (!crash_valid(r)) return;
	record_open(r);
	crash_as_refused(r, address, access);
	record_close(r);
}

NO_FPU static void record_own(const struct crash_regs *f) {
	volatile uint32_t *r = CRASH_REC(CRASH_CORE);
	record_next(r);
	r[CRASH_W_EXCEPTION] = crash_exception();
	int framed = (f->cfsr & CFSR_NO_FRAME) == 0;
	int threaded = (f->exc_return & 8u) != 0; /* EXC_RETURN bit 3: back to a thread, or to boot */
	r[CRASH_W_VECTOR] = framed ? f->psr & 0x1FFu : threaded ? 0u : crash_active();
	r[CRASH_W_PC] = framed ? f->pc : 0u;
	r[CRASH_W_LR] = framed ? f->lr : 0u;
	r[CRASH_W_PSR] = framed ? f->psr : 0u;
	r[CRASH_W_SP] = f->sp;
	r[CRASH_W_ADDRESS] = f->cfsr & CFSR_MMARVALID ? f->mmfar : f->cfsr & CRASH_BFAR_VALID ? f->bfar : 0u;
	r[CRASH_W_CFSR] = f->cfsr;
	r[CRASH_W_HFSR] = f->hfsr;
	r[CRASH_W_EXC_RETURN] = f->exc_return;
	crash_where(r);
	if (crash_log != 0) crash_log(r);
	if (watch_record != 0) watch_record(r);
	record_close(r);
}

/* The second core fell silent. Where it recorded its own end in this run, and only its reset did not come, that
 * record says more and stays */
NO_FPU static void record_silent(void) {
	const volatile uint32_t *r = CRASH_REC(CRASH_SECOND);
	if (crash_valid(r) && r[CRASH_W_CHECK] != g_second_old) return;
	record_bare(CRASH_SECOND, CRASH_SILENT, 0u, 0u);
}

NO_FPU __attribute__((used)) void crash_record(const struct crash_regs *f) {
	if (watch_core_silent != 0 && watch_core_silent()) {
		record_silent();
	} else {
		record_own(f);
	}
	diag_sys_reset();
	for (;;) {
	}
}

#ifndef BLOB_LINUX
__attribute__((naked, used)) void crash_entry(void) {
	__asm__ volatile("cpsid i\n"
	                 "movw r2, #0xED00\n" /* the System Control Block */
	                 "movt r2, #0xE000\n"
	                 "ldr  r0, [r2, #0xF0]\n" /* DHCSR: is a debugger connected? */
	                 "lsls r0, r0, #31\n"
	                 "beq  1f\n"
	                 "bkpt #0\n" /* the code that crashed is one frame up */
	                 "1:\n"
	                 "ldr  r4, [r2, #0x28]\n" /* CFSR, HFSR, MMFAR, BFAR: before any access of ours */
	                 "ldr  r5, [r2, #0x2C]\n"
	                 "ldr  r6, [r2, #0x34]\n"
	                 "ldr  r7, [r2, #0x38]\n"
	                 "cpsid f\n"
	                 "ldr  r0, [r2, #0x14]\n" /* CCR.BFHFNMIGN */
	                 "orr  r0, r0, #0x100\n"
	                 "str  r0, [r2, #0x14]\n"
	                 "dsb\n"
	                 "isb\n"
	                 "tst  lr, #4\n" /* EXC_RETURN bit 2: the stack the frame is on */
	                 "ite  eq\n"
	                 "mrseq r8, msp\n"
	                 "mrsne r8, psp\n"
	                 "ldr  r9, [r8, #20]\n" /* the frame's LR, PC and xPSR */
	                 "ldr  r10, [r8, #24]\n"
	                 "ldr  r11, [r8, #28]\n"
	                 "mov  r12, lr\n"
	                 "ldr  r0, [r2, #0x08]\n" /* the main stack from its top: VTOR's first word */
	                 "ldr  r0, [r0]\n"
	                 "mov  sp, r0\n"
	                 "push {r3-r12}\n" /* struct crash_regs */
	                 "mov  r0, sp\n"
	                 "bl   crash_record\n");
}
#endif
