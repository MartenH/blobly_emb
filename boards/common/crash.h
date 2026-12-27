/* crash.h — the crash record (docs/lifecycle.md "A crash"): what a processor fault leaves for the
 * next start, in RAM a system reset does not touch (CRASH_ADDR in the board's bootmap.h). One
 * record per core, CRASH_WORDS words each, core 0's first: each core writes its own, and core 0 the
 * second's where that core cannot; the node's core 0 reads both. crash.c writes and reads it; the layout is here so the host test and a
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
	                      handler was linked for; CRASH_REFUSED = the chip refused an access; CRASH_HUNG,
	                      CRASH_WATCHDOG and CRASH_SILENT = the watchdog's */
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
	CRASH_W_HFSR,      /* the processor's HardFault Status Register; with CRASH_REFUSED, the refused access;
	                      with CRASH_HUNG, the late threads */
	CRASH_W_EXC_RETURN,
	CRASH_W_NEW,       /* 1 until a boot manager has asked for it (crash_ended_the_run) */
	CRASH_W_CHECK
};

#define CRASH_NO_THREAD 0u
#define CRASH_UNNAMED 0xFFu
#define CRASH_NO_HANDLER 0xFFFFu
#define CRASH_COUNT_MAX 255u /* the count stops there */

/* The chip itself refused an access, on a board where it checks every bus master
 * (docs/memory-protection.md "Outside the cores"): no processor's exception, whose numbers leave 13 out.
 * ADDRESS is where to, whatever CFSR says, and the word HFSR holds in other records is how: bits 3..0
 * whose access (0 or 1 that core's, 2 a DMA controller's or another master's, 3 the security core's), bit
 * 11 set for a write; the rest is the controller's own. Such a record has the program's place where a
 * core took a bus fault for the access, else zeros. */
#define CRASH_REFUSED 13u
/* No fault at all: the watchdog ended the run (watch.h, docs/watchdog.md). The exception numbers are ones the
 * processor leaves out. HUNG: a thread made no pass for longer than it may. The word HFSR holds in other
 * records has a bit for each thread that was late, id n at bit n - 1; THREAD, HANDLER and PC are what ran when
 * that was found, which is the late thread where it loops, and nothing (no thread, PC 0) where it waits.
 * WATCHDOG: the hardware watchdog was not fed, so not even the tick ran. Such a record says what ran on a chip
 * that interrupts before it resets, else it is written at the next start and says nothing more. SILENT: the
 * second core stopped, its record, which the main core writes: nothing else is known of it. */
#define CRASH_HUNG 8u
#define CRASH_WATCHDOG 9u
#define CRASH_SILENT 10u
#define CRASH_ACCESS_WHO 0xFu
#define CRASH_ACCESS_WRITE (1u << 11)

/* the check word: over every word before it, the magic as CRASH_MAGIC */
static inline uint32_t crash_check(const volatile uint32_t *r) {
	uint32_t c = CRASH_MAGIC;
	for (uint32_t i = CRASH_W_MAGIC + 1u; i < CRASH_W_CHECK; i++) c = (c << 5 | c >> 27) ^ r[i];
	return ~c;
}

static inline int crash_valid(const volatile uint32_t *r) {
	return r[CRASH_W_MAGIC] == CRASH_MAGIC && r[CRASH_W_CHECK] == crash_check(r);
}

/* The bus faults in CFSR, and its bit that says BFAR holds the address of one */
#define CRASH_BUS_FAULTS 0x3F00u
#define CRASH_BFAR_VALID (1u << 15)

/* crash_as_refused: a record's words, if it is of a bus fault, say that the chip refused the access. What they
 * say of the program stays. Where the core knows the address of its fault, only a refusal in that cache line is
 * the reason: a core reads ahead by itself, in its fault handler with its MPU off, and that may be refused too.
 * Else the first refusal it is given is taken. */
static inline void crash_as_refused(volatile uint32_t *r, uint32_t address, uint32_t access) {
	if ((r[CRASH_W_CFSR] & CRASH_BUS_FAULTS) == 0u || r[CRASH_W_EXCEPTION] == CRASH_REFUSED) return;
	if ((r[CRASH_W_CFSR] & CRASH_BFAR_VALID) != 0u && (r[CRASH_W_ADDRESS] ^ address) >= 32u) return;
	r[CRASH_W_EXCEPTION] = CRASH_REFUSED;
	r[CRASH_W_ADDRESS] = address;
	r[CRASH_W_HFSR] = access;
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
/* crash_second_starts: the second core's record, if there is one, is of an earlier run. Called at the start of a
 * main core that watches that core (watch.h). */
void crash_second_starts(void);
/* crash_refused writes core's record of an access that the chip refused and no core took a fault for.
 * crash_name_refused adds the refusal to the record that core has just written of its own fault. Neither
 * resets the chip. */
void crash_refused(uint32_t core, uint32_t address, uint32_t access);
void crash_name_refused(uint32_t core, uint32_t address, uint32_t access);
/* crash_watchdog writes this core's record of a run the hardware watchdog ended without a word. At a start. */
void crash_watchdog(void);
/* crash_ended_the_run: 1 = the run before this start ended in a record, of either core. Asked once a start, by the
 * boot manager; the records stay for the application to report. */
int crash_ended_the_run(void);
/* crash_thread_id: the id crash_bind gave the thread of `tcb`; 0 = none. */
uint32_t crash_thread_id(const void *tcb);
/* The board's, where its chip keeps such a log: crash_record asks it to complete the record with
 * crash_as_refused. Like all that crash_record calls, compiled without the FPU. */
void crash_log(volatile uint32_t *record) __attribute__((weak));
/* The watchdog's (watch.c), in an image that has it: the record is made its own where the judge or the
 * hardware's warning is what led here. Compiled without the FPU too. */
void watch_record(volatile uint32_t *record) __attribute__((weak));
/* ... and 1 = the judge found the second core silent, no fault of this one: the record is that core's. */
int watch_core_silent(void) __attribute__((weak));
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
