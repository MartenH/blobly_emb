#define _GNU_SOURCE
#include "osal_native.h"
#include <stdlib.h>
#include <string.h>
#include <sched.h>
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

#define BLOB_PAGE 4096
static unsigned long long g_blob_scratch[BLOB_PAGE / sizeof(unsigned long long)]
	__attribute__((aligned(BLOB_PAGE))); /* load, bench results */

/* The event queues' arena (comm/evq over boards/common/evq.h). loom2v lays the node's queues out in
 * it, 16 words apart at least, and refuses a node that needs more (evq_host_words there). */
#define EVQ_ARENA_WORDS 65536
static unsigned g_blob_evq[EVQ_ARENA_WORDS] __attribute__((aligned(BLOB_PAGE)));

/* blob_share: put `n` bytes at page-aligned `p` in memory a forked child shares, keeping what is there */
static void blob_share(void *p, size_t n) {
	void *was = malloc(n);
	if (was == NULL) return;
	memcpy(was, p, n);
	if (mmap(p, n, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS | MAP_FIXED, -1, 0) == p)
		memcpy(p, was, n);
	free(was);
}

/* blob_ioc_shared_init: the cells, the event queues and the scratch in shared memory. Call it before blob_start_core
 * (fork), so every per-core process sees the same ones: the host's form of a board's shared SRAM.
 * A cell is given its storage (iocb_cfg) before the fork too, its bookkeeping being shared as well. */
void blob_ioc_shared_init(void) {
	blob_cells_each(blob_share);
	blob_share(g_blob_evq, sizeof(g_blob_evq));
	blob_share(g_blob_scratch, sizeof(g_blob_scratch));
}

void *blob_shared_scratch(void) { return g_blob_scratch; }

unsigned *blob_evq_at(unsigned off) { return &g_blob_evq[off]; }

/* blob_start_core: AMP core bring-up. fork() a process per core, pin it, and run
 * the entry there. Real OS-level parallelism (one process per physical CPU),
 * sharing only the mmap'd cells, event queues and scratch. */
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
