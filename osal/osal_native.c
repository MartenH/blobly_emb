#define _GNU_SOURCE
#include "osal_native.h"
#include <stdlib.h>
#include <string.h>
#include <sched.h>
#include <time.h>
#include <pthread.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/wait.h>

void blob_pin_to_cpu(int cpu) {
#ifdef __linux__
	cpu_set_t set;
	CPU_ZERO(&set);
	CPU_SET(cpu, &set);
	/* Best-effort: ignore failure (e.g. fewer host CPUs than partitions). */
	pthread_setaffinity_np(pthread_self(), sizeof(set), &set);
#else
	(void)cpu;
#endif
}

/* ---- service wake: a flag under a lock, waited for on the monotonic clock (a wall-clock step must
 * not stretch or cut a wait) ---- */
static struct {
	pthread_mutex_t mu;
	pthread_cond_t  cv;
	int             woken;
} g_service[BLOB_SERVICE_N];
static pthread_once_t g_service_once = PTHREAD_ONCE_INIT;

static void service_init_all(void) {
	pthread_condattr_t a;
	pthread_condattr_init(&a);
	pthread_condattr_setclock(&a, CLOCK_MONOTONIC);
	for (int i = 0; i < BLOB_SERVICE_N; i++) {
		pthread_mutex_init(&g_service[i].mu, NULL);
		pthread_cond_init(&g_service[i].cv, &a);
	}
	pthread_condattr_destroy(&a);
}

void blob_service_wake(int idx) {
	if (idx < 0 || idx >= BLOB_SERVICE_N) {
		return;
	}
	pthread_once(&g_service_once, service_init_all);
	pthread_mutex_lock(&g_service[idx].mu);
	g_service[idx].woken = 1;
	pthread_cond_signal(&g_service[idx].cv);
	pthread_mutex_unlock(&g_service[idx].mu);
}

void blob_service_wait(int idx, unsigned long long us) {
	struct timespec until;
	if (idx < 0 || idx >= BLOB_SERVICE_N) {
		return;
	}
	pthread_once(&g_service_once, service_init_all);
	clock_gettime(CLOCK_MONOTONIC, &until);
	until.tv_sec += (time_t)(us / 1000000u);
	until.tv_nsec += (long)(us % 1000000u) * 1000;
	if (until.tv_nsec >= 1000000000L) {
		until.tv_nsec -= 1000000000L;
		until.tv_sec++;
	}
	pthread_mutex_lock(&g_service[idx].mu);
	while (!g_service[idx].woken) {
		if (pthread_cond_timedwait(&g_service[idx].cv, &g_service[idx].mu, &until) != 0) {
			break;
		}
	}
	g_service[idx].woken = 0;
	pthread_mutex_unlock(&g_service[idx].mu);
}

#define BLOB_PAGE 4096
static unsigned long long g_blob_scratch[BLOB_PAGE / sizeof(unsigned long long)]
	__attribute__((aligned(BLOB_PAGE))); /* load, bench results */

/* The event queues' arena (comm/evq over boards/common/evq.h). loom2v lays the node's queues out in
 * it, 16 words apart at least, and refuses a node that needs more (evq_host_words there). */
#define EVQ_ARENA_WORDS 65536
static unsigned g_blob_evq[EVQ_ARENA_WORDS] __attribute__((aligned(BLOB_PAGE)));

/* The buffer pools' arena (comm/bulk over boards/common/bulk.h), laid out by loom2v too, each pool on
 * a cache line of its own (bulk_host_bytes there). A page no pool uses is never touched. */
#define BULK_ARENA_BYTES (16u * 1024u * 1024u)
static unsigned char g_blob_bulk[BULK_ARENA_BYTES] __attribute__((aligned(BLOB_PAGE)));

/* blob_share: put `n` bytes at page-aligned `p` in memory a forked child shares, keeping what is there */
static void blob_share(void *p, size_t n) {
	void *was = malloc(n);
	if (was == NULL) return;
	memcpy(was, p, n);
	if (mmap(p, n, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS | MAP_FIXED, -1, 0) == p)
		memcpy(p, was, n);
	free(was);
}

/* blob_ioc_shared_init: the cells, the event queues, the pools and the scratch in shared memory.
 * Call it before blob_start_core (fork), so every per-core process sees the same ones: the host's
 * form of a board's shared SRAM. A cell is given its storage (iocb_cfg) before the fork too, its
 * bookkeeping being shared as well. */
void blob_ioc_shared_init(void) {
	blob_cells_each(blob_share);
	blob_share(g_blob_evq, sizeof(g_blob_evq));
	blob_share(g_blob_scratch, sizeof(g_blob_scratch));
	/* the pools are set up after this, by their producers: nothing to keep, so no page is touched */
	(void)!mmap(g_blob_bulk, sizeof(g_blob_bulk), PROT_READ | PROT_WRITE,
	            MAP_SHARED | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
}

void *blob_shared_scratch(void) { return g_blob_scratch; }

unsigned *blob_evq_at(unsigned off) { return &g_blob_evq[off]; }

void *blob_bulk_at(unsigned off) { return &g_blob_bulk[off]; }

void *blob_this_thread(void) {
	static _Thread_local char own;
	return &own;
}

/* blob_start_core: AMP core bring-up. fork() a process per core, pin it, and run
 * the entry there. Real OS-level parallelism (one process per physical CPU),
 * sharing only the mmap'd cells, event queues, pools and scratch. */
int blob_start_core(int core_id, void (*entry)(int, void *), void *arg) {
	pid_t pid = fork();
	if (pid == 0) {
		blob_pin_to_cpu(core_id);
		entry(core_id, arg);
		_exit(0);
	}
	return (int)pid;
}

int blob_wait_core(int pid) {
	int status = 0;
	waitpid((pid_t)pid, &status, 0);
	return status;
}
