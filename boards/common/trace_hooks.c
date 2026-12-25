/* P3c-1 phase 2 — real preemptive thread/ISR trace from ThreadX.
 *
 * Built with TRACE_SWITCHES (the image's Makefile), so tx_switch.c calls trace_thread_enter/exit
 * at every context switch, and SysTick and the CAN interrupt the two ISR hooks. We turn each real context switch into a blobly
 * 8-byte trace record (the same wire format comm/trace emits) in a static ring, and
 * dump the ring over semihosting for the host to decode — no polled loop, no synthesis:
 * these are the true scheduler boundaries.
 *
 * Record: entity_id(u16 LE = kind<<14 | id) | info | start_us(u24 LE) | cpu_us(u16 LE).
 * kinds: ISR=0, THREAD=1. reasons: preempt=0, block=1, yield=2, exit=3.
 */
#include "tx_api.h"
#include "cyc_clock.h"

#define KIND_ISR       0u
#define KIND_THREAD    1u
#define KIND_FB        2u
#define REASON_PREEMPT 0u
#define REASON_BLOCK   1u
#define REASON_YIELD   2u
#define REASON_EXIT    3u

#define RING_CAP 256u /* power of two; overwrites oldest (flight recorder) */
static unsigned char g_ring[RING_CAP][8];
volatile unsigned g_head; /* total records pushed (main.c waits on it) */
static volatile int g_capturing = 1; /* trace_dump() clears this to freeze the ring */

static void push_rec(unsigned kind, unsigned id, unsigned char info,
                     unsigned long start_us, unsigned dur_us)
{
    if (!g_capturing)
        return; /* frozen for a dump — don't overwrite records being read out */
    /* The thread-switch (PendSV) path re-enables interrupts before the enter hook, so an
     * ISR push can race a thread push. Serialise slot-claim + write with a brief PRIMASK
     * critical section — records are 8 bytes, so it's tiny. */
    unsigned prim;
    __asm__ volatile("mrs %0, primask; cpsid i" : "=r"(prim) : : "memory");
    unsigned eid = ((kind & 0x3u) << 14) | (id & 0x3FFFu);
    unsigned char *r = g_ring[g_head & (RING_CAP - 1u)];
    r[0] = (unsigned char)(eid & 0xFF);
    r[1] = (unsigned char)((eid >> 8) & 0xFF);
    r[2] = info;
    r[3] = (unsigned char)(start_us & 0xFF);
    r[4] = (unsigned char)((start_us >> 8) & 0xFF);
    r[5] = (unsigned char)((start_us >> 16) & 0xFF);
    r[6] = (unsigned char)(dur_us & 0xFF);
    r[7] = (unsigned char)((dur_us >> 8) & 0xFF);
    g_head++;
    __asm__ volatile("msr primask, %0" : : "r"(prim) : "memory");
}

/* The clock: the DWT cycle counter (enabled in tx_initialize_low_level.S), extended to 64 bits
 * with a microsecond clock beside it (cyc_clock.h). Every hook reads it, so it does no 64-bit
 * division: the load accounting adds cycles and the records take the carried microseconds. QEMU
 * doesn't model DWT->CYCCNT (reads 0), so there the SysTick count stands in, at the sim's 10 ms
 * granularity, in both units — enough to show the schedule advancing under sim.
 *
 * A board whose DWT is no clock names another free-running 32-bit up-counter and its ticks per
 * microsecond: TRACE_CLOCK_ADDR and TRACE_CLOCK_MHZ (boards/s32k358frdm/board.mk: STM_0, since a
 * debugger ending its session stops that part's DWT). "Cycles" below are then that counter's
 * ticks. */
#ifndef TRACE_CPU_MHZ
#define TRACE_CPU_MHZ 25u /* QEMU mps2-an500 core clock */
#endif
#ifndef TRACE_CLOCK_ADDR
#define TRACE_CLOCK_ADDR 0xE0001004u /* DWT->CYCCNT */
#define TRACE_CLOCK_MHZ  TRACE_CPU_MHZ
#endif
static volatile unsigned long g_ticks; /* SysTicks seen (isr_enter), the QEMU timebase */
static cyc_clock_t g_clk;

/* clock_now(): the time now in cycles, and in microseconds through *us when it is not NULL. A
 * PRIMASK critical section serialises the clock (an ISR can preempt a thread hook mid-advance). */
static uint64_t clock_now(uint32_t *us)
{
    unsigned prim;
    __asm__ volatile("mrs %0, primask; cpsid i" : "=r"(prim) : : "memory");
    uint32_t cyc = *(volatile uint32_t *)TRACE_CLOCK_ADDR;
    uint64_t c;
    uint32_t u;
    if (cyc == 0u && g_clk.cyc == 0u) {
        c = (uint64_t)g_ticks * 10000u * TRACE_CLOCK_MHZ;
        u = (uint32_t)(g_ticks * 10000u);
    } else {
        cyc_clock_advance(&g_clk, cyc, TRACE_CLOCK_MHZ);
        c = g_clk.cyc;
        u = g_clk.us;
    }
    __asm__ volatile("msr primask, %0" : : "r"(prim) : "memory");
    if (us)
        *us = u;
    return c;
}

/* us16(): a duration in cycles as a record's microseconds, which hold 16 bits */
static unsigned us16(uint64_t cyc)
{
    if (cyc >= 0xFFFFull * TRACE_CLOCK_MHZ)
        return 0xFFFFu;
    return (unsigned)((uint32_t)cyc / TRACE_CLOCK_MHZ);
}

/* trace_now_us(): the recorder's own clock, exported. This is the ONE timebase every record in
 * this core's ring is stamped from, so it is also the only correct thing to correlate against
 * another core's — reading a different timer (SysTick, an RTOS tick) would measure a skew the
 * records don't actually have. The cross-core handoff (xcore_map.h) stamps this on both sides of its
 * request/ack exchange to place the two cores on one timeline (REQ-TRACE-011).
 *
 * Note the origin: the clock counts from when the cycle counter started, and trace_arm() deliberately
 * does not reset it — so the offset stays valid across re-arms within a boot. */
unsigned long trace_now_us(void)
{
    uint32_t us;
    (void)clock_now(&us);
    return us;
}

/* Map each tx_thread pointer to a small 1-based id (0 = none/idle), assigned on first
 * sight — the host resolves the id to a name via the manifest (a later phase). */
extern TX_THREAD *_tx_thread_current_ptr;
#define MAX_THREADS 8 /* tools/loom2v trace_max_threads refuses a manifest past it */
static void *g_tid_ptr[MAX_THREADS];
static unsigned g_tid_n;
/* trace_bind_thread(): pre-assign the NEXT thread id to a known TCB, in creation order — called
 * from the generated tx_application_define so ids are DETERMINISTIC and match the manifest.
 * Without this, ids go by first sight, and the ThreadX timer thread (priority 0) can jump the
 * queue at tick 1, stealing a low id from an app thread that hadn't run yet (seen on the bench:
 * ctrl_slow's burn labelled tx_system_timer). With every real thread pre-bound, the only
 * first-sight assignment left is the timer thread itself — deterministically the last id. */
void trace_bind_thread(void *tcb)
{
    if (g_tid_n < MAX_THREADS)
        g_tid_ptr[g_tid_n++] = tcb;
}

static unsigned thread_id(void *p)
{
    if (!p)
        return 0;
    for (unsigned i = 0; i < g_tid_n; i++)
        if (g_tid_ptr[i] == p)
            return i + 1u;
    if (g_tid_n < MAX_THREADS) {
        g_tid_ptr[g_tid_n] = p;
        return ++g_tid_n;
    }
    return 0;
}

/* ThreadX tx_thread_state -> blobly yield reason (why the outgoing thread stopped). */
static unsigned char state_reason(unsigned st)
{
    switch (st) {
    case 0:  return REASON_PREEMPT; /* TX_READY: preempted, still runnable */
    case 4:  return REASON_YIELD;   /* TX_SLEEP */
    case 1:                          /* TX_COMPLETED */
    case 2:  return REASON_EXIT;    /* TX_TERMINATED */
    default: return REASON_BLOCK;   /* suspended on a resource */
    }
}

/* ---- core load: busy time per thread and in ISRs, always on (the trace ring is optional) ----
 * Every slice a thread runs, less the ISR time inside it, and every bracketed ISR, are added up
 * here, so a 1 s window (core_load_tick) gives the core's TOTAL busy time — the comm thread and
 * the CAN interrupts included, which the Loom FB-load slots do not count — with a per-thread
 * breakdown. ThreadX has no idle thread: time no thread or ISR ran is idle. All of it is counted in
 * cycles: an ISR lasts about a microsecond, and summed in whole microseconds every one of them is
 * rounded the same way, since SysTick starts each at the same point of a microsecond. */
static uint64_t g_busy[MAX_THREADS + 1]; /* cycles, by thread id; [0] = threads past MAX_THREADS */
static uint64_t g_isr;                   /* cycles in bracketed ISRs */
static volatile int g_hooks_seen; /* the execution-change hooks fire: the load is measurable */

static uint64_t g_slice_start;    /* when the currently-running thread started, in cycles */
static uint32_t g_slice_start_us; /* ...and in microseconds, for its record */
static uint64_t g_slice_isr;      /* ISR cycles that interrupted the current slice */
static uint64_t g_isr_start;
static uint32_t g_isr_start_us;
static unsigned g_isr_vec; /* active exception number of the ISR in progress */

/* active exception (ISR) number from IPSR: SysTick = 15, IRQn = 16 + n. */
static unsigned active_vector(void)
{
    unsigned v;
    __asm__ volatile("mrs %0, ipsr" : "=r"(v));
    return v & 0x1FFu;
}

/* thread_exit runs while current_ptr is still the OUTGOING thread — close its slice
 * NOW (at the real stop time), not at the next enter, which idle time could delay. */
void trace_thread_exit(void)
{
    /* the switch path runs with interrupts enabled: read the slice's ISR time with the clock, in
     * one critical section, so an ISR ending in between is in both or in neither */
    unsigned prim;
    __asm__ volatile("mrs %0, primask; cpsid i" : "=r"(prim) : : "memory");
    uint64_t t = clock_now(NULL);
    uint64_t slice_isr = g_slice_isr;
    __asm__ volatile("msr primask, %0" : : "r"(prim) : "memory");
    unsigned id = thread_id(_tx_thread_current_ptr);
    /* the thread's CPU is its wall slice minus the ISR time that preempted it */
    uint64_t wall = t - g_slice_start;
    uint64_t dur = wall > slice_isr ? wall - slice_isr : 0u;
    if (id != 0) {
        unsigned char reason = state_reason((unsigned)_tx_thread_current_ptr->tx_thread_state);
        push_rec(KIND_THREAD, id, reason, g_slice_start_us, us16(dur));
    }
    if (_tx_thread_current_ptr)
        g_busy[id] += dur; /* a thread with no id still counts toward the core's total */
    g_hooks_seen = 1;
}

/* thread_enter runs after the switch — the incoming thread's slice starts now. */
void trace_thread_enter(void)
{
    unsigned prim;
    __asm__ volatile("mrs %0, primask; cpsid i" : "=r"(prim) : : "memory");
    g_slice_start = clock_now(&g_slice_start_us);
    g_slice_isr = 0u; /* fresh slice: no ISR time charged yet */
    __asm__ volatile("msr primask, %0" : : "r"(prim) : "memory");
}

/* ISR enter/exit bracket the active interrupt. Single-level: nested ISRs (a higher
 * priority preempting one already hooked) would need a small vec/start stack — the
 * demo only runs SysTick, so one level suffices for now. */
void _tx_execution_isr_enter(void)
{
    g_isr_vec = active_vector();
    if (g_isr_vec == 15u)
        g_ticks++; /* SysTick -> the QEMU fallback timebase */
    g_isr_start = clock_now(&g_isr_start_us);
}

void _tx_execution_isr_exit(void)
{
    uint64_t dur = clock_now(NULL) - g_isr_start;
    g_slice_isr += dur; /* charge this ISR against the interrupted thread's slice */
    g_isr += dur;
    g_hooks_seen = 1;
    push_rec(KIND_ISR, g_isr_vec, 0u, g_isr_start_us, us16(dur));
}

/* core_load_tick(): called once per pass by one thread (the owner's comm thread, a satellite's
 * first thread). When a window of at least LOAD_WIN_US has passed it publishes the window's busy,
 * ISR and per-thread shares (in basis points, 0.01 %) and its length, and starts the next; until
 * then it only reads the clock. The calling thread's own running slice is counted up to now, so
 * its time is never a window late. On a satellite owner it then asks which satellites published
 * in the window (xcore_busy_watch), so a core that stopped reads as not measured. */
#define LOAD_WIN_US 1000000u
#define LOAD_WIN_CYC ((uint64_t)LOAD_WIN_US * TRACE_CLOCK_MHZ)
static uint64_t w_t0, w_isr0, w_th0[MAX_THREADS + 1];
static int w_started;
static volatile int g_load_bp = -1, g_isr_bp = -1, g_win_ms = -1;
static volatile short g_th_bp[MAX_THREADS + 1];

/* xcore_owner.c, weak no-op elsewhere (weak_irq.c) */
void xcore_busy_watch(void);

void core_load_tick(void)
{
    if (w_started && clock_now(NULL) - w_t0 < LOAD_WIN_CYC)
        return;
    uint64_t th[MAX_THREADS + 1];
    unsigned prim;
    __asm__ volatile("mrs %0, primask; cpsid i" : "=r"(prim) : : "memory");
    uint64_t now = clock_now(NULL);
    uint64_t isr = g_isr;
    for (unsigned i = 0; i <= MAX_THREADS; i++)
        th[i] = g_busy[i];
    if (_tx_thread_current_ptr) {
        uint64_t wall = now - g_slice_start;
        th[thread_id(_tx_thread_current_ptr)] += wall > g_slice_isr ? wall - g_slice_isr : 0u;
    }
    __asm__ volatile("msr primask, %0" : : "r"(prim) : "memory");
    if (!w_started) {
        w_started = 1;
    } else {
        uint64_t dt = now - w_t0;
        uint64_t busy = isr - w_isr0;
        for (unsigned i = 0; i <= MAX_THREADS; i++) {
            uint64_t d = th[i] - w_th0[i];
            busy += d;
            g_th_bp[i] = (short)(d * 10000u / dt);
        }
        if (g_hooks_seen) {
            g_isr_bp = (int)((isr - w_isr0) * 10000u / dt);
            g_load_bp = (int)(busy * 10000u / dt);
            g_win_ms = (int)(dt / (TRACE_CLOCK_MHZ * 1000u));
        }
        xcore_busy_watch();
    }
    w_t0 = now;
    w_isr0 = isr;
    for (unsigned i = 0; i <= MAX_THREADS; i++)
        w_th0[i] = th[i];
}

/* the last window's total busy share of this core, in basis points (0.01 %); -1 = not measurable
 * here */
int core_busy_bp(void) { return g_load_bp; }
/* ...of which ISRs */
int core_isr_bp(void) { return g_isr_bp; }
/* ...and how long that window was, in ms (at least LOAD_WIN_US; longer when the caller ran late) */
int core_load_window_ms(void) { return g_win_ms; }
/* one thread's share, by its TCB; 0 for a thread that has not run (the recorder has not given it
 * an id while it has ids left), -1 when there is no window yet or the thread is past the
 * recorder's ids — its time is in the core's total, not broken out */
int core_thread_bp(void *tcb)
{
    if (g_load_bp < 0)
        return -1;
    for (unsigned i = 0; i < g_tid_n; i++)
        if (g_tid_ptr[i] == tcb)
            return g_th_bp[i + 1u];
    return g_tid_n < MAX_THREADS ? 0 : -1;
}

/* ---- Trace ring read-out: PURE RECORDER, no CAN driver dependency ----
 * trace_hooks.c only records exec-change events into the ring; it must NOT touch the CAN
 * driver seam (the example-layer invariant: only the generated bridge / thin entry import
 * driver/can). So instead of sending here, we expose a frozen snapshot the bus owner (the
 * comm thread) reads and streams itself — the owner interleaves rx-drain between chunks and
 * owns all back-pressure / liveness decisions.
 *
 * trace_snapshot() copies up to `max` of the most recent records into the owner's buffer
 * under a BRIEF freeze (just the copy), then re-arms — so the recorder is disabled only for
 * the memcpy, not for the whole (incremental, back-pressure-paced) stream that follows. The
 * owner then streams from its stable copy, so records can't be torn by new pushes and no
 * capture window is lost. Each 8-byte record is one classic CAN frame on the host side
 * (candump | decode_trace.py); blobly_net's ISO-TP swimlane is a later concern. */
/* trace_fb(): an FB-handler interval from the app thread's Loom hook. The ring is otherwise
 * written from ISR/scheduler context, so a thread-context push must not be torn by a preempting
 * ISR push — briefly mask interrupts around it (a few dozen cycles, same as board_now_us). */
void trace_fb(unsigned id, unsigned long long start_us, unsigned dur_us)
{
    /* start_us is a 64-bit us timestamp: on AAPCS32 it rides r2:r3 (r1 skipped for alignment)
     * and dur lands on the stack — the prototype must be 64-bit or every arg after id is junk. */
    unsigned pm;
    __asm volatile("mrs %0, primask" : "=r"(pm));
    __asm volatile("cpsid i" ::: "memory");
    push_rec(KIND_FB, id, 0u, (unsigned long)start_us, dur_us > 0xFFFFu ? 0xFFFFu : dur_us);
    __asm volatile("msr primask, %0" :: "r"(pm) : "memory");
}

/* trace_arm(): start a fresh capture window — clear the ring under a brief freeze and resume
 * recording. The command path (TraceCmd arm/start/reset routed to the trace module) calls this
 * so "arm" means "from now", not "the last RING_CAP records of forever". */
void trace_arm(void)
{
    g_capturing = 0;
    g_head = 0;
    g_capturing = 1;
}

unsigned trace_snapshot(unsigned char out[][8], unsigned max)
{
    int was = g_capturing;
    g_capturing = 0; /* freeze only for the copy below */
    unsigned total = g_head;
    unsigned n = total > RING_CAP ? RING_CAP : total;
    if (n > max)
        n = max;
    /* Copy the LATEST n records (start = total - n), not the oldest of the ring window — so
     * a caller passing max < RING_CAP (e.g. buffer_records=64) gets the most recent 64. */
    unsigned start = total - n;
    for (unsigned i = 0; i < n; i++)
        for (int j = 0; j < 8; j++)
            out[i][j] = g_ring[(start + i) & (RING_CAP - 1u)][j];
    g_capturing = was; /* restore — a FROZEN recorder (trace_freeze) stays frozen, so repeated
                        * snapshots of a stopped window are IDENTICAL; a running one resumes. */
    return n;
}

/* trace_freeze(): stop recording until the next trace_arm() — the command path's op_stop.
 * With the recorder frozen, stop+dump is idempotent: every dump re-reads the SAME window. */
void trace_freeze(void)
{
    g_capturing = 0;
}
