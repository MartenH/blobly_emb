/* tx_cores.c — two cores, each a ThreadX kernel with six preemptive threads, on the Linux port of
 * osal/txport_linux (docs/threadx-linux-port.md). `make threadx-cores` builds and runs it; exit 0 means every
 * check held. Each core has:
 *
 *   prio 1   ping     core 0 rings core 1's doorbell and waits for its answer: an ISR wakes a thread
 *   prio 5   signal   every 1 ms: publishes a 64-byte record in the boards' cell, checks the other's
 *   prio 10  spin x2  never wait: share the core by time slice, preempted in the middle of
 *                     floating-point work whose result is known
 *   prio 10  queue    takes what `signal` sends through a TX_QUEUE
 *   prio 20  blocked  sits in read() on an empty pipe: a blocking Linux call, which every thread
 *                     above it still preempts
 *
 * A third core writes to memory it may only read. It must die of it, and the others not notice. */
#define _GNU_SOURCE
#include "tx_api.h"
#include "tx_linux.h"
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern void blob_ioc_shared_init(void);
extern void iocb_cfg(int, unsigned short);
extern void iocb_pub(int, const void *);
extern int iocb_get_ever(int, void *);
extern void blob_pin_to_cpu(int);

#define RUN_MS 2000
#define IRQ_PING 3

typedef struct { uint32_t n[16]; } rec_t; /* n[i] = n[0] * (i + 1) */

typedef struct {
	uint64_t cpu_us, wall_us;
	uint32_t periods, late, worst_us, records, torn, sent, queued, misordered;
	volatile uint32_t spins[2], bad_math;
	uint32_t blocked_returned, slices;
	uint32_t pings, ping_p50_ns, ping_p99_ns, ping_max_ns;
} __attribute__((aligned(4096))) result_t;

static result_t *g_res; /* [2], shared: a core writes its own */
static int g_core;
static int g_private; /* every core has its own */
static TX_THREAD g_ping, g_signal, g_spin[2], g_queue_t, g_blocked;
static UCHAR g_stk[6][2048]; /* a board's sizes */
static TX_SEMAPHORE g_bell;
static TX_QUEUE g_q;
/* room for all: a tick that always finds a higher thread running charges no slice, on any port, so a spinning
 * thread may keep the reader waiting for long */
static ULONG g_q_mem[RUN_MS];
static uint32_t g_lat[RUN_MS];
static int g_pipe[2];

static uint64_t now_ns(void) {
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
}

static int by_size(const void *a, const void *b) {
	uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
	return x < y ? -1 : x > y;
}

static void bell_isr(int irq) {
	(void)irq;
	tx_semaphore_put(&g_bell);
}

static void ping_entry(ULONG in) {
	(void)in;
	if (g_core == 1) {
		for (;;) {
			tx_semaphore_get(&g_bell, TX_WAIT_FOREVER);
			tx_linux_irq_raise(0, IRQ_PING);
		}
	}
	tx_thread_sleep(20); /* both cores are up */
	result_t *r = &g_res[0];
	while (r->pings < RUN_MS / 2) {
		uint64_t t0 = now_ns();
		tx_linux_irq_raise(1, IRQ_PING);
		if (tx_semaphore_get(&g_bell, 100) != TX_SUCCESS) break;
		g_lat[r->pings++] = (uint32_t)(now_ns() - t0);
		tx_thread_sleep(1);
	}
	tx_thread_suspend(&g_ping);
}

static void signal_entry(ULONG in) {
	(void)in;
	result_t *r = &g_res[g_core];
	rec_t rec;
	uint64_t start = now_ns(), last = start;
	for (uint32_t k = 1; k <= RUN_MS; k++) {
		tx_thread_sleep(1);
		if (k == 10) {
			tx_thread_resume(&g_spin[0]);
			tx_thread_resume(&g_spin[1]);
		}
		uint64_t now = now_ns();
		uint32_t us = (uint32_t)((now - last) / 1000u);
		last = now;
		r->periods++;
		if (us > 2000u) r->late++;
		if (us > r->worst_us) r->worst_us = us;
		for (uint32_t i = 0; i < 16; i++) rec.n[i] = k * (i + 1u);
		iocb_pub(g_core, &rec);
		if (iocb_get_ever(1 - g_core, &rec)) {
			r->records++;
			for (uint32_t i = 0; i < 16; i++)
				if (rec.n[i] != rec.n[0] * (i + 1u)) { r->torn++; break; }
		}
		ULONG m = k;
		if (tx_queue_send(&g_q, &m, TX_NO_WAIT) == TX_SUCCESS) r->sent++;
		g_private++;
	}
	tx_thread_sleep(50); /* the queue's reader is one of three in the time slice */
	struct timespec c;
	clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &c);
	r->cpu_us = (uint64_t)c.tv_sec * 1000000u + (uint64_t)c.tv_nsec / 1000u;
	r->wall_us = (now_ns() - start) / 1000u;
	r->slices = g_spin[0].tx_thread_run_count + g_spin[1].tx_thread_run_count;
	if (r->pings) {
		qsort(g_lat, r->pings, sizeof(g_lat[0]), by_size);
		r->ping_p50_ns = g_lat[r->pings / 2];
		r->ping_p99_ns = g_lat[r->pings * 99 / 100];
		r->ping_max_ns = g_lat[r->pings - 1];
	}
	/* a core that shared this variable with another would have counted twice */
	_exit(g_private == RUN_MS ? 0 : 3);
}

/* a sum the compiler keeps in floating-point registers for its whole length */
static double series(double x) {
	double s = 0, a = 1, b = x;
	for (int i = 1; i < 2000; i++) {
		a = a * 0.999 + b;
		b = b * 0.5 + 1.0 / i;
		s += a * b;
	}
	return s;
}

static void spin_entry(ULONG me) {
	volatile double seed = 1.0 + (double)me;
	double want = series(seed);
	for (;;) {
		if (series(seed) != want) g_res[g_core].bad_math++;
		g_res[g_core].spins[me]++;
	}
}

static void queue_entry(ULONG in) {
	(void)in;
	ULONG m, last = 0;
	for (;;) {
		tx_queue_receive(&g_q, &m, TX_WAIT_FOREVER);
		if (m <= last) g_res[g_core].misordered++;
		last = m;
		g_res[g_core].queued++;
	}
}

static void blocked_entry(ULONG in) {
	(void)in;
	char c;
	(void)!read(g_pipe[0], &c, 1);
	g_res[g_core].blocked_returned = 1;
}

static void trespass_entry(ULONG in) {
	(void)in;
	tx_thread_sleep(100);
	g_res[0].torn = 1;
	_exit(0);
}

void tx_application_define(void *mem) {
	(void)mem;
	if (g_core == 2) {
		tx_thread_create(&g_ping, "trespass", trespass_entry, 0, g_stk[0], sizeof(g_stk[0]), 1, 1, TX_NO_TIME_SLICE, TX_AUTO_START);
		return;
	}
	tx_semaphore_create(&g_bell, "bell", 0);
	tx_queue_create(&g_q, "q", TX_1_ULONG, g_q_mem, sizeof(g_q_mem));
	tx_linux_irq_attach(IRQ_PING, bell_isr);
	tx_thread_create(&g_ping, "ping", ping_entry, 0, g_stk[0], sizeof(g_stk[0]), 1, 1, TX_NO_TIME_SLICE, TX_AUTO_START);
	tx_thread_create(&g_signal, "signal", signal_entry, 0, g_stk[1], sizeof(g_stk[1]), 5, 5, TX_NO_TIME_SLICE, TX_AUTO_START);
	tx_thread_create(&g_blocked, "blocked", blocked_entry, 0, g_stk[2], sizeof(g_stk[2]), 20, 20, TX_NO_TIME_SLICE, TX_AUTO_START);
	/* started by `signal`, once `blocked` is in its read() */
	for (int i = 0; i < 2; i++) {
		tx_thread_create(&g_spin[i], "spin", spin_entry, (ULONG)i, g_stk[3 + i], sizeof(g_stk[0]), 10, 10, 2, TX_DONT_START);
	}
	tx_thread_create(&g_queue_t, "queue", queue_entry, 0, g_stk[5], sizeof(g_stk[5]), 10, 10, 2, TX_AUTO_START);
}

int main(void) {
	pid_t pid[3];
	int st[3], bad = 0;
	blob_ioc_shared_init();
	iocb_cfg(0, sizeof(rec_t));
	iocb_cfg(1, sizeof(rec_t));
	g_res = mmap(NULL, 2 * sizeof(result_t), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	if (g_res == MAP_FAILED || tx_linux_cores_init() != 0 || pipe(g_pipe) != 0) return 2;
	for (int core = 0; core < 3; core++) {
		pid[core] = fork();
		if (pid[core] == 0) {
			g_core = core;
			blob_pin_to_cpu(core);
			tx_linux_core_set(core);
			if (core == 2) mprotect(g_res, 2 * sizeof(result_t), PROT_READ); /* not this core's to write */
			tx_kernel_enter();
		}
	}
	for (int core = 0; core < 3; core++) waitpid(pid[core], &st[core], 0);

#define CHECK(ok, what) do { if (!(ok)) { printf("FAIL: %s\n", what); bad = 1; } } while (0)
	for (int core = 0; core < 2; core++) {
		result_t *r = &g_res[core];
		printf("core %d: %u periods of 1 ms (longest %u us, %u over 2 ms), %u records read, %u torn\n", core,
		       r->periods, r->worst_us, r->late, r->records, r->torn);
		printf("        spinning threads: %u and %u rounds in %u slices, %u wrong sums; queue %u of %u\n", r->spins[0],
		       r->spins[1], r->slices, r->bad_math, r->queued, r->sent);
		printf("        cpu %llu ms of %llu ms\n", (unsigned long long)r->cpu_us / 1000, (unsigned long long)r->wall_us / 1000);
		CHECK(WIFEXITED(st[core]) && WEXITSTATUS(st[core]) == 0, "the core ran to its end, on its own data");
		CHECK(r->periods == RUN_MS, "every period ran");
		CHECK(r->records > 0 && r->torn == 0, "the other core's records arrive whole");
		CHECK(r->spins[0] > 0 && r->spins[1] > 0 && r->slices > 100, "equal threads share the core");
		CHECK(r->bad_math == 0, "preemption keeps the floating-point registers");
		CHECK(r->sent == RUN_MS && r->queued == r->sent && r->misordered == 0, "the queue loses and reorders nothing");
		CHECK(!r->blocked_returned, "the blocked read stays blocked");
	}
	printf("doorbell core 0 -> 1 -> 0, ISR and thread wake on each: %u rounds, median %u ns, 99%% %u ns, longest %u ns\n",
	       g_res[0].pings, g_res[0].ping_p50_ns, g_res[0].ping_p99_ns, g_res[0].ping_max_ns);
	CHECK(g_res[0].pings == RUN_MS / 2, "every doorbell is answered");
	int died = WIFSIGNALED(st[2]) && WTERMSIG(st[2]) == SIGSEGV;
	printf("core 2 wrote to memory it may only read: %s\n", died ? "SIGSEGV, that core alone" : "NOT CAUGHT");
	CHECK(died, "memory protection");
	puts(bad ? "FAILED" : "ok");
	return bad;
}
