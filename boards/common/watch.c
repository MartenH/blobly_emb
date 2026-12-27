/* watch.c — the judge of the watchdog (watch.h, docs/watchdog.md).
 *
 * watch_tick runs in the kernel tick, above every thread, so a thread that loops for ever, one that waits
 * for something that never comes and one kept from the processor by either are all found the same way:
 * they made no pass. Its answer goes to crash_entry (tx_initialize_low_level.S), whose record watch_record
 * completes here. */
#include <stddef.h>
#include "crash.h"
#include "watch.h"

#ifndef SYSTICK_HZ
#define SYSTICK_HZ 1000
#endif
_Static_assert(SYSTICK_HZ <= 1000 && 1000 % SYSTICK_HZ == 0, "the tick is a whole number of ms");
#define TICK_MS (1000u / SYSTICK_HZ)

/* The least limit of the second core. A board whose cores another kernel runs, when it has the time, states one */
#ifndef WATCH_CORE_LEAST_MS
#define WATCH_CORE_LEAST_MS 0u
#endif

/* gen_watch.v reserves the storage; on a 64-bit host, whose pointer is wider, the tests do */
_Static_assert(sizeof(struct watch_thread) == WATCH_WORDS * 4u || sizeof(void *) != 4u, "struct watch_thread is four words");

static struct watch_thread *g_threads;
static uint32_t g_n;
static uint32_t g_start_ms;
static volatile uint32_t g_hold;
static uint32_t g_late;

/* the second core, where there is one to watch */
static struct {
	const volatile uint32_t *alive; /* NULL = none */
	uint32_t seen;                  /* the word at the tick before: what it holds is of no other use */
	uint32_t silent;                /* ms since it last moved */
	uint32_t longest;               /* the longest it was silent since it first moved, ms */
	uint32_t limit;                 /* ms */
	uint32_t started;               /* it moved in this run */
} g_core;

void watch_start(void *slots, uint32_t n, uint32_t start_ms, uint32_t hw_ms) {
	if (board_watchdog_reset()) crash_watchdog();
	g_threads = slots;
	g_n = n < WATCH_THREADS ? n : WATCH_THREADS;
	g_start_ms = start_ms;
	g_hold = 0;
	g_late = 0;
	g_core.alive = NULL;
	board_watchdog_start(hw_ms);
}

void watch_core(const volatile uint32_t *alive, uint32_t ms) {
	g_core.seen = *alive; /* the memory keeps its contents through a reset */
	g_core.silent = 0;
	g_core.longest = 0;
	g_core.limit = ms > WATCH_CORE_LEAST_MS ? ms : WATCH_CORE_LEAST_MS;
	g_core.started = 0;
	g_core.alive = alive;
	crash_second_starts();
}

static struct watch_thread *thread(uint32_t id) {
	return id - 1u < g_n ? &g_threads[id - 1u] : NULL;
}

void watch_limit(uint32_t id, uint32_t ms) {
	struct watch_thread *t = thread(id);
	if (t != NULL) t->limit = ms < 0xFFFEu ? (uint16_t)ms : 0xFFFEu; /* `silent` can pass it */
}

static const volatile uint32_t *runs_of(const void *tcb) {
	return (const volatile uint32_t *)tcb + 1; /* tx_thread_run_count: tx_switch.c holds it there */
}

void watch_shown(uint32_t id, const void *tcb) {
	struct watch_thread *t = thread(id);
	if (t != NULL) t->runs = runs_of(tcb);
}

void watch_pass(uint32_t id) {
	struct watch_thread *t = thread(id);
	if (t == NULL) return;
	uint16_t next = (uint16_t)(t->passes + 1u);
	t->passes = next != 0u ? next : 1u;
	t->parked = 0;
}

void watch_park(uint32_t id) {
	struct watch_thread *t = thread(id);
	if (t != NULL) t->parked = 1;
}

void watch_hold(uint32_t ms) {
	g_hold = ms < WATCH_HOLD_MAX ? ms : WATCH_HOLD_MAX;
}

/* one more tick in which the second core's word moved or did not: 1 = that core is silent */
WATCH_NO_FPU static int core_late(void) {
	if (g_core.alive == NULL) return 0;
	uint32_t now = *g_core.alive;
	if (now != g_core.seen) {
		g_core.seen = now;
		g_core.silent = 0;
		g_core.started = 1;
		return 0;
	}
	g_core.silent += TICK_MS;
	if (g_core.started && g_core.silent > g_core.longest) g_core.longest = g_core.silent;
	uint32_t limit = g_core.limit;
	if (!g_core.started && limit < g_start_ms) limit = g_start_ms;
	return g_core.silent > limit;
}

WATCH_NO_FPU uint32_t watch_tick(void) {
	if (g_n == 0 || g_late != 0) return g_late; /* no pass that comes later takes a trip back */
	uint32_t hold = g_hold;
	if (hold != 0) {
		g_hold = hold > TICK_MS ? hold - TICK_MS : 0u;
		board_watchdog_feed();
		return 0;
	}
	uint32_t late = 0;
	for (uint32_t i = 0; i < g_n; i++) {
		struct watch_thread *t = &g_threads[i];
		uint16_t now = t->runs != NULL ? (uint16_t)*t->runs : t->passes;
		if (now != t->seen || t->parked) {
			t->seen = now;
			t->silent = 0;
			continue;
		}
		uint32_t silent = t->silent + TICK_MS;
		if (silent > 0xFFFFu) silent = 0xFFFFu;
		t->silent = (uint16_t)silent;
		if (now != 0u && silent > t->longest) t->longest = (uint16_t)silent;
		uint32_t limit = t->limit;
		if (now == 0u && limit != 0u && limit < g_start_ms) limit = g_start_ms;
		if (limit != 0u && silent > limit) late |= 1u << i;
	}
	/* a thread of this core comes first: one record a reset, and this core's own says more */
	if (core_late() && late == 0) late = WATCH_SECOND_CORE;
	if (late == 0) board_watchdog_feed();
	g_late = late;
	return late;
}

int32_t watch_silence(const void *tcb, uint32_t *limit) {
	const struct watch_thread *t = thread(crash_thread_id(tcb));
	for (uint32_t i = 0; t == NULL && i < g_n; i++) {
		if (g_threads[i].runs == runs_of(tcb)) t = &g_threads[i]; /* a display's: a record does not name it */
	}
	*limit = t != NULL ? t->limit : 0u;
	return t != NULL ? t->longest : -1;
}

int32_t watch_core_silence(uint32_t *limit) {
	*limit = g_core.limit;
	return g_core.alive != NULL ? (int32_t)g_core.longest : -1;
}

WATCH_NO_FPU int watch_core_silent(void) {
	return g_late == WATCH_SECOND_CORE;
}

/* The scheduler waits for a thread to be ready inside PendSV on a Cortex-M: no thread was running */
#define VECTOR_PENDSV 14u

WATCH_NO_FPU void watch_record(volatile uint32_t *r) {
	if (g_late != 0) {
		r[CRASH_W_EXCEPTION] = CRASH_HUNG;
		r[CRASH_W_HFSR] = g_late;
	} else if (board_watchdog_fired()) {
		r[CRASH_W_EXCEPTION] = CRASH_WATCHDOG;
		r[CRASH_W_HFSR] = 0;
	} else {
		return;
	}
	r[CRASH_W_CFSR] = 0;
	r[CRASH_W_ADDRESS] = 0;
	if (r[CRASH_W_THREAD] == CRASH_NO_THREAD && (r[CRASH_W_VECTOR] == 0u || r[CRASH_W_VECTOR] == VECTOR_PENDSV)) {
		/* the core had nothing to run: its instruction is the kernel's own wait, which says nothing */
		r[CRASH_W_VECTOR] = 0;
		r[CRASH_W_PC] = 0;
		r[CRASH_W_LR] = 0;
		r[CRASH_W_PSR] = 0;
	}
}
