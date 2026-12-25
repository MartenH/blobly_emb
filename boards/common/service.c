/* boards/common/service.c — what waits and wakes a [[service]] on a ThreadX image
 * (docs/service-threads.md), and the per-thread execution time its load is corrected by.
 *
 * Linked only into an image that has a service (loom2v lists it in gen/loom_build.mk,
 * LOOM_GLUE_SRCS). The host's half is osal.service_wake / osal.service_wait.
 */
#include "tx_api.h"

/* MUST equal ecumodel's service_max, which refuses a node with more (tools/loom2v/service_gen_test.v). */
#define SERVICE_N 8

/* One binary semaphore each. The ceiling keeps it binary: however many events arrive while the
 * service runs, it is woken once more and finds them all in their queues. A wake given before the
 * wait is kept, so there is no moment between the service's last look and its wait to lose one in. */
static TX_SEMAPHORE g_service_wake[SERVICE_N];

void service_init(int n) {
	for (int i = 0; i < n && i < SERVICE_N; i++) {
		tx_semaphore_create(&g_service_wake[i], "service", 0);
	}
}

void service_wake(int i) {
	if (i >= 0 && i < SERVICE_N) {
		(void)tx_semaphore_ceiling_put(&g_service_wake[i], 1);
	}
}

/* Returns when woken, or after `ms`: the generated loop runs the service either way. The kernel's
 * tick is 1 ms on every board. */
void service_wait(int i, unsigned ms) {
	if (i >= 0 && i < SERVICE_N) {
		(void)tx_semaphore_get(&g_service_wake[i], ms);
	}
}

/* Execution time per application thread, µs, wrapping. Each thread writes its own slot and a
 * service, which they all preempt, reads them: before and after its own work, so its load counts
 * only itself. VOLATILE, since they change under the reader. */
#define THREAD_SLOTS 5 /* comm_glue.c LOAD_SLOTS, the same numbering */
static volatile unsigned g_thread_exec_us[THREAD_SLOTS];

void thread_exec_add(int slot, unsigned us) {
	if (slot >= 0 && slot < THREAD_SLOTS) {
		g_thread_exec_us[slot] += us;
	}
}

unsigned thread_exec_us(unsigned mask) {
	unsigned sum = 0;
	for (int i = 0; i < THREAD_SLOTS; i++) {
		if (mask & (1u << i)) {
			sum += g_thread_exec_us[i];
		}
	}
	return sum;
}
