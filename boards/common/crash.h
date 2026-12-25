/* crash.h — the crash record (docs/lifecycle.md "A crash"): what a processor fault leaves for the
 * next start, in RAM a system reset does not touch (CRASH_ADDR in the board's bootmap.h). One
 * record per core, CRASH_WORDS words each, core 0's first: each core writes its own, the node's
 * core 0 reads both. crash.c writes and reads it; the layout is here so the host test and a
 * debugger read the same one. */
#ifndef BLOBLY_CRASH_H
#define BLOBLY_CRASH_H
#include <stdint.h>

#define CRASH_CORES 2u
#define CRASH_WORDS 16u
#define CRASH_MAGIC 0x43524153u /* 'CRAS' */

/* the words of a record */
enum {
	CRASH_W_MAGIC,     /* CRASH_MAGIC, written last: a reset while the record is written leaves none */
	CRASH_W_COUNT,     /* how many crashes in a row, this one included, since a record was last taken */
	CRASH_W_EXCEPTION, /* the exception that ended it: 3 = HardFault, 2 = NMI, >= 16 an interrupt no
	                      handler was linked for */
	CRASH_W_VECTOR,    /* the interrupt it happened in (its vector number); 0 = not in an interrupt */
	CRASH_W_THREAD,    /* the thread it happened in, its id in gen/trace-manifest.csv; CRASH_NO_THREAD
	                      = in an interrupt or outside the kernel, CRASH_UNNAMED = a thread with no id */
	CRASH_W_HANDLER,   /* the FB handler that ran: its place among its thread's handlers, from 0;
	                      CRASH_NO_HANDLER = none */
	CRASH_W_PC,        /* the instruction; 0, as LR and PSR, where the stack had no room for the
	                      processor to say (CFSR's MSTKERR or STKERR) */
	CRASH_W_LR,
	CRASH_W_PSR,
	CRASH_W_SP,        /* the stack pointer, at the frame the processor pushed */
	CRASH_W_ADDRESS,   /* the address it tried to reach, where CFSR says it is known; else 0 */
	CRASH_W_CFSR,      /* why: the processor's Configurable Fault Status Register */
	CRASH_W_HFSR,
	CRASH_W_EXC_RETURN,
	CRASH_W_ZERO,
	CRASH_W_CHECK
};

#define CRASH_NO_THREAD 0u
#define CRASH_UNNAMED 0xFFu
#define CRASH_NO_HANDLER 0xFFFFu
#define CRASH_COUNT_MAX 255u /* the count stops there */

/* the check word: over every word before it, the magic as CRASH_MAGIC */
static inline uint32_t crash_check(const volatile uint32_t *r) {
	uint32_t c = CRASH_MAGIC;
	for (uint32_t i = CRASH_W_MAGIC + 1u; i < CRASH_W_CHECK; i++) c = (c << 5 | c >> 27) ^ r[i];
	return ~c;
}

static inline int crash_valid(const volatile uint32_t *r) {
	return r[CRASH_W_MAGIC] == CRASH_MAGIC && r[CRASH_W_CHECK] == crash_check(r);
}

/* A thread's entry in crash.c's list, in storage its caller gives it for good. */
struct crash_thread {
	const void *tcb;                  /* its TX_THREAD */
	uint32_t id;                      /* its id in the manifest */
	const volatile uint32_t *running; /* its scheduler's running handler, 1 + its index, 0 = none;
	                                     NULL for a thread with no scheduler */
	const struct crash_thread *next;
};

/* crash_bind names a thread; before the kernel runs, once per thread. */
void crash_bind(struct crash_thread *t, const void *tcb, uint32_t id, const volatile uint32_t *running);
/* crash_read copies core's record into w (CRASH_WORDS); 1 = there is one, 0 = none and w untouched. */
uint32_t crash_read(uint32_t core, uint32_t *w);
/* crash_clear drops core's record: it was reported, and the next crash counts from 1. */
void crash_clear(uint32_t core);
/* crash_entry is the handler of every processor fault and of every interrupt nobody handles. It
 * is jumped to, not called, and never returns. */
void crash_entry(void);
/* crash_record writes this core's record from what the entry found, and resets the chip. */
struct crash_regs {
	uint32_t pad, cfsr, hfsr, mmfar, bfar, sp, lr, pc, psr, exc_return; /* the order crash_entry pushes them in */
};
void crash_record(const struct crash_regs *f) __attribute__((noreturn));
/* diag_sys_reset (sys_reset.c): restarts the chip, every core of it. Never returns. */
void diag_sys_reset(void);

#endif
