/* tx_bench.c — what one core's ThreadX costs on Linux, for either port: the same source built with
 * osal/txport_linux or with ThreadX's own ports/linux/gnu (`make threadx-bench`). */
#define _GNU_SOURCE
#include "tx_api.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#if defined(TX_LINUX_STACK_SIZE) && (defined(__x86_64__) || defined(__i386__)) && !defined(TX_LINUX_SWAPCONTEXT)
#include <ucontext.h>
VOID _tx_linux_switch(VOID **save, VOID *sp);
#endif

extern void blob_pin_to_cpu(int);

#define PERIODS 1000
static TX_THREAD g_main, g_other, g_busy;
static UCHAR g_stk[3][64 * 1024];
static TX_SEMAPHORE g_a, g_b;
static uint32_t g_us[PERIODS];
static volatile uint32_t g_work;

static uint64_t now_ns(void) {
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
}

static int by_size(const void *a, const void *b) {
	uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
	return x < y ? -1 : x > y;
}

static void other_entry(ULONG in) {
	(void)in;
	for (;;) {
		tx_semaphore_get(&g_a, TX_WAIT_FOREVER);
		tx_semaphore_put(&g_b);
	}
}

static void busy_entry(ULONG in) {
	(void)in;
	for (;;) g_work++;
}

static void main_entry(ULONG in) {
	(void)in;
	uint64_t t0, dt, n;

	for (t0 = now_ns(), n = 0; (dt = now_ns() - t0) < 300000000u; n += 100)
		for (int i = 0; i < 100; i++) {
			tx_semaphore_put(&g_b);
			tx_semaphore_get(&g_b, TX_NO_WAIT);
		}
	printf("  semaphore put + get, no switch   %8.0f ns\n", (double)dt / (double)n);

	for (t0 = now_ns(), n = 0; (dt = now_ns() - t0) < 1000000000u; n += 10)
		for (int i = 0; i < 10; i++) {
			tx_semaphore_put(&g_a);
			tx_semaphore_get(&g_b, TX_WAIT_FOREVER);
		}
	printf("  semaphore round trip, 2 switches %8.0f ns\n", (double)dt / (double)n);

	tx_thread_resume(&g_busy);
	tx_thread_sleep(5);
	uint64_t start = now_ns(), last = start;
	uint32_t late = 0;
	for (int i = 0; i < PERIODS; i++) {
		tx_thread_sleep(1);
		uint64_t now = now_ns();
		g_us[i] = (uint32_t)((now - last) / 1000u);
		if (g_us[i] > 1500u) late++;
		last = now;
	}
	double each = (double)(last - start) / 1000.0 / PERIODS;
	qsort(g_us, PERIODS, sizeof(g_us[0]), by_size);
	printf("  1 ms period over a busy thread: average %.0f us, median %u, 99%% %u, longest %u; %u of %u over 1.5 ms\n", each,
	       g_us[PERIODS / 2], g_us[PERIODS * 99 / 100], g_us[PERIODS - 1], late, PERIODS);
	fflush(stdout);
	_exit(0);
}

void tx_application_define(void *mem) {
	(void)mem;
	blob_pin_to_cpu(1);
	tx_semaphore_create(&g_a, "a", 0);
	tx_semaphore_create(&g_b, "b", 0);
	tx_thread_create(&g_main, "main", main_entry, 0, g_stk[0], sizeof(g_stk[0]), 5, 5, TX_NO_TIME_SLICE, TX_AUTO_START);
	tx_thread_create(&g_other, "other", other_entry, 0, g_stk[1], sizeof(g_stk[1]), 4, 4, TX_NO_TIME_SLICE, TX_AUTO_START);
	tx_thread_create(&g_busy, "busy", busy_entry, 0, g_stk[2], sizeof(g_stk[2]), 10, 10, TX_NO_TIME_SLICE, TX_DONT_START);
}

#if defined(TX_LINUX_STACK_SIZE) && (defined(__x86_64__) || defined(__i386__)) && !defined(TX_LINUX_SWAPCONTEXT)
/* the bare switch, against the C library's: swapcontext makes a system call for the signal mask */
#define SWITCHES 2000000
static ucontext_t g_uc[2];
static VOID *g_sp[2];
static void uc_side(void) { for (;;) swapcontext(&g_uc[1], &g_uc[0]); }
static void sp_side(void) { for (;;) _tx_linux_switch(&g_sp[1], g_sp[0]); }

static void bare(void) {
	uint64_t t0;
	getcontext(&g_uc[1]);
	g_uc[1].uc_stack.ss_sp = g_stk[0];
	g_uc[1].uc_stack.ss_size = sizeof(g_stk[0]);
	makecontext(&g_uc[1], uc_side, 0);
	t0 = now_ns();
	for (int i = 0; i < SWITCHES / 2; i++) swapcontext(&g_uc[0], &g_uc[1]);
	printf("  bare switch: swapcontext %.0f ns", (double)(now_ns() - t0) / SWITCHES);

	uintptr_t *sp = (uintptr_t *)(void *)(g_stk[1] + ((uintptr_t)-(uintptr_t)g_stk[1] & 15u) + 32768);
	*--sp = 0;
	*--sp = (uintptr_t)sp_side;
	for (int i = 0; i < 8; i++) *--sp = 0;
	UINT *fp = (UINT *)((UCHAR *)(sp + (sizeof(void *) == 8 ? 2 : 4)) - 8);
	fp[0] = 0x1F80u;
	fp[1] = 0x037Fu;
	g_sp[1] = fp;
	t0 = now_ns();
	for (int i = 0; i < SWITCHES / 2; i++) _tx_linux_switch(&g_sp[0], g_sp[1]);
	printf(", this port's %.1f ns\n", (double)(now_ns() - t0) / SWITCHES);
	fflush(stdout);
}
#else
static void bare(void) {}
#endif

int main(void) {
	blob_pin_to_cpu(1);
	bare();
	tx_kernel_enter();
	return 0;
}
