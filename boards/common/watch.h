/* watch.h — the watchdog (docs/watchdog.md): a thread that stops making its passes resets the ECU.
 *
 * Every thread counts its own passes in a word nobody else writes. The kernel tick, and nothing else,
 * keeps how long each has been silent, compares it with that thread's limit, and feeds the hardware
 * watchdog only while all are well. A thread over its limit is recorded as a crash is (crash.h,
 * CRASH_HUNG) and the ECU restarts at once. The hardware watchdog covers what the tick cannot see: a
 * core with its interrupts off, or one that takes no tick at all.
 *
 * Each core of a board judges its own threads. The second one feeds, in the hardware's place, a word that
 * the main core's tick watches as it does a thread (watch_core), so a second core that stops is found too.
 *
 * Linked only where the node's [watchdog] is on (gen/loom_build.mk): the callers in files every image
 * has call it weakly. */
#ifndef BLOBLY_WATCH_H
#define BLOBLY_WATCH_H
#include <stdint.h>

/* What runs between a trip and its record is compiled without the FPU, as crash.c is */
#ifdef __arm__
#define WATCH_NO_FPU __attribute__((target("general-regs-only")))
#else
#define WATCH_NO_FPU
#endif

/* the threads a record can name as late: a bit each. The generator makes a dozen at most */
#define WATCH_THREADS 31u
/* watch_tick's last bit: no thread of this core, the second core */
#define WATCH_SECOND_CORE (1u << 31)

/* What is kept per thread, in storage of the generated module's, WATCH_WORDS words each. Thread `id`
 * (gen/trace-manifest.csv) has entry id - 1. The thread writes the first two counters, the tick the rest. */
struct watch_thread {
	const volatile uint32_t *runs; /* a thread that is only shown: the kernel's count of its runs; NULL = its passes */
	volatile uint16_t passes;      /* one more at every pass; 0 = none yet, so it skips 0 when it wraps */
	volatile uint16_t parked;      /* it waits for something outside the ECU and is not counted until its next pass */
	uint16_t seen;                 /* the count at the tick before */
	volatile uint16_t silent;      /* ms since it last moved */
	volatile uint16_t longest;     /* the longest it was silent since its first pass, ms */
	uint16_t limit;                /* ms; 0 = counted, never judged */
};
#define WATCH_WORDS 4u

/* The longest the tick may be asked to hold for (watch_hold), ms */
#define WATCH_HOLD_MAX 3000u

/* watch_start: `n` threads in `slots`, zeroed, each to make its first pass within `start_ms`, or its limit
 * where that is longer; reports a reset the hardware watchdog made (CRASH_WATCHDOG), and starts it at `hw_ms`. Before the kernel runs. */
void watch_start(void *slots, uint32_t n, uint32_t start_ms, uint32_t hw_ms);
/* watch_limit judges thread `id`: silent for longer than `ms`, it is late. Before the kernel runs. */
void watch_limit(uint32_t id, uint32_t ms);
/* watch_shown counts thread `id` by its runs, `tcb` its TX_THREAD: for the network stack's threads and
 * others that make no passes. Never judged. Before the kernel runs. */
void watch_shown(uint32_t id, const void *tcb);
/* watch_core watches the second core: `alive` is the word it moves at every tick, in memory only it writes.
 * Still for longer than `ms`, that core is silent. It starts within watch_start's `start_ms`. After
 * watch_start, before the kernel runs. */
void watch_core(const volatile uint32_t *alive, uint32_t ms);
/* watch_pass: the calling thread, `id`, made a pass. */
void watch_pass(uint32_t id);
/* watch_park: the calling thread is about to wait for something outside the ECU, an Ethernet link. */
void watch_park(uint32_t id);
/* watch_hold: nobody is counted for the next `ms`, at most WATCH_HOLD_MAX; 0 ends it. For a flash erase,
 * whose driver waits it out on the thread that asked, and a reset a tester asked for, whose answer the
 * comm thread waits for. The hardware watchdog is fed meanwhile. */
void watch_hold(uint32_t ms) __attribute__((weak));
/* watch_tick is the tick's: a bit per late thread, `id` at bit id - 1, or WATCH_SECOND_CORE; 0 = all are well. */
uint32_t watch_tick(void) __attribute__((weak));
/* watch_silence: the longest the thread of `tcb` was silent, ms, and in *limit its limit, 0 = not judged;
 * -1 = no thread that is counted. */
int32_t watch_silence(const void *tcb, uint32_t *limit) __attribute__((weak));
/* watch_core_silence: the same of the second core; -1 = it has none, or it is not watched. */
int32_t watch_core_silence(uint32_t *limit) __attribute__((weak));

static inline void watch_hold_ms(uint32_t ms) {
	if (watch_hold != 0) watch_hold(ms);
}

/* The hardware watchdog, one file per kind (BOARD_WATCHDOG in the board's board.mk). It counts on a clock
 * of its own, stands still while a debugger has the core stopped, and is never stopped once started. In the
 * image of a second core watchdog_sat.c is in its place. */
/* starts it: `ms` without a feed resets the chip */
void board_watchdog_start(uint32_t ms);
/* from the tick, every tick */
void board_watchdog_feed(void);
/* 1 = the last reset was its. Read once: it clears the chip's note of it */
int board_watchdog_reset(void);
/* 1 = the exception being handled is its warning, on a chip whose watchdog interrupts before it resets.
 * WATCH_NO_FPU */
int board_watchdog_fired(void);

#endif
