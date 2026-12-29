/* tx_asan.c — AddressSanitizer inside ThreadX threads, on the Linux port of osal/txport_linux: `make asan`.
 *
 * Each case is a process of its own with a kernel, two threads that never wait and are preempted by each other's time
 * slice, and an `actor` above them that does what the case says. A bug must be reported, as what it is and
 * in the function that has it; the correct programs, which leave their stacks in every way a thread can, must run
 * without a word. */
#define _GNU_SOURCE
#include "tx_api.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static TX_THREAD g_actor, g_busy[2], g_other;
static UCHAR g_stk[4][2048];
static volatile int g_n = 16; /* one past what each case indexes */
static volatile int g_global[16];
static volatile int g_sink;
static int *volatile g_left;
static int g_case;

#define BUG __attribute__((noinline)) static void

BUG stack_overflow_bug(void) {
	int a[16];
	memset(a, 0, sizeof(a));
	tx_thread_sleep(5); /* switched out and in with the array on its stack */
	a[g_n] = 1;
	g_sink = a[1];
}
BUG global_bug(void) { g_global[g_n] = 1; }
BUG heap_bug(void) {
	volatile int *p = malloc(16 * sizeof(int));
	tx_thread_sleep(5);
	p[g_n] = 1;
	free((void *)p);
}
BUG freed_bug(void) {
	g_left = malloc(16 * sizeof(int));
	free(g_left);
	tx_thread_sleep(5);
	g_sink = g_left[1];
}
BUG keep(void) {
	int a[16];
	a[1] = g_n;
	g_left = a;
}
BUG returned_bug(void) {
	keep();
	tx_thread_sleep(5);
	g_sink = g_left[1];
}
BUG recursion_bug(int n) {
	volatile char a[512];
	a[n & 511] = 1;
	if (n < g_n * 1000000) recursion_bug(n + 1);
	g_sink = a[1];
}
static void recursion(void) { recursion_bug(0); }

/* a thread that stops, or is stopped, some frames down with arrays on its stack */
__attribute__((noinline)) static void deep(int n, int how) {
	volatile char a[200];
	memset((void *)a, n, sizeof(a));
	if (n > 0) {
		deep(n - 1, how);
	} else if (how == 0) {
		tx_thread_terminate(tx_thread_identify());
	} else {
		tx_thread_sleep(TX_WAIT_FOREVER);
	}
	g_sink = a[n];
}
/* the same stack, used with other frames */
__attribute__((noinline)) static void wide(void) {
	volatile char a[20000];
	memset((void *)a, 1, sizeof(a));
	g_sink = a[g_n];
}
static volatile int g_how, g_done;
static void other_entry(ULONG in) {
	(void)in;
	wide();
	g_done++;
	if (g_how < 2) deep(20, g_how); /* 2: it returns */
}
static unsigned long mapped_kb(void) {
	unsigned long pages = 0;
	FILE *f = fopen("/proc/self/statm", "r");
	if (!f || fscanf(f, "%lu", &pages) != 1) _exit(5);
	fclose(f);
	return pages * 4;
}
static void correct(void) {
	unsigned long before = 0;
	for (int i = 0; i < 60; i++) {
		if (i == 6) before = mapped_kb();
		g_how = i % 3;
		tx_thread_create(&g_other, "other", other_entry, 0, g_stk[3], sizeof(g_stk[3]), 2, 2, TX_NO_TIME_SLICE, TX_AUTO_START);
		tx_thread_sleep(2);
		tx_thread_terminate(&g_other);
		if (i & 1) { /* its next run on the stack it has */
			tx_thread_reset(&g_other);
			tx_thread_resume(&g_other);
			tx_thread_sleep(2);
			tx_thread_terminate(&g_other);
		}
		tx_thread_delete(&g_other);
	}
	if (g_done != 90) _exit(4);
	if (mapped_kb() > before + 16384) _exit(6); /* a stack's frames are kept in 3 MB: none stay with a thread that is gone */
}

static const struct {
	const char *name;
	void (*run)(void);
	const char *kind, *where; /* the report's; NULL: there must be none */
} g_cases[] = {
    {"correct programs", correct, NULL, NULL},
    {"past an array on the stack", stack_overflow_bug, "stack-buffer-overflow", "stack_overflow_bug"},
    {"past a global array", global_bug, "global-buffer-overflow", "global_bug"},
    {"past a block from malloc", heap_bug, "heap-buffer-overflow", "heap_bug"},
    {"a freed block", freed_bug, "heap-use-after-free", "freed_bug"},
    {"an array of a function that returned", returned_bug, "stack-use-after-return", "returned_bug"},
    {"a stack used up", recursion, "stack-overflow", "recursion_bug"},
};
#define N_CASES ((int)(sizeof(g_cases) / sizeof(g_cases[0])))

const char *__asan_default_options(void);
const char *__asan_default_options(void) {
	return "detect_stack_use_after_return=1:detect_leaks=0";
}

__attribute__((noinline)) static int work(int n) {
	volatile int a[32];
	for (int i = 0; i < 32; i++) a[i] = n + i;
	return a[n & 31];
}
static void busy_entry(ULONG in) {
	(void)in;
	for (int i = 0;; i++) g_sink = work(i);
}
static void actor_entry(ULONG in) {
	(void)in;
	tx_thread_sleep(20);
	g_cases[g_case].run();
	tx_thread_sleep(5);
	exit(0); /* not _exit: what the sanitizer has to say at the end is said */
}

void tx_application_define(void *mem) {
	(void)mem;
	tx_thread_create(&g_actor, "actor", actor_entry, 0, g_stk[0], sizeof(g_stk[0]), 5, 5, TX_NO_TIME_SLICE, TX_AUTO_START);
	for (int i = 0; i < 2; i++)
		tx_thread_create(&g_busy[i], "busy", busy_entry, 0, g_stk[1 + i], sizeof(g_stk[0]), 10, 10, 1, TX_AUTO_START);
}

int main(void) {
	int bad = 0;
	setvbuf(stdout, NULL, _IONBF, 0);
	for (g_case = 0; g_case < N_CASES; g_case++) {
		int out[2], st;
		if (pipe(out) != 0) return 2;
		pid_t pid = fork();
		if (pid < 0) return 2;
		if (pid == 0) {
			dup2(out[1], 2);
			close(out[0]);
			close(out[1]);
			tx_kernel_enter();
		}
		close(out[1]);
		static char text[65536];
		size_t n = 0;
		ssize_t got;
		while (n < sizeof(text) - 1 && (got = read(out[0], text + n, sizeof(text) - 1 - n)) > 0) n += (size_t)got;
		text[n] = 0;
		close(out[0]);
		waitpid(pid, &st, 0);
		const char *kind = g_cases[g_case].kind;
		int ok = kind ? strstr(text, kind) && strstr(text, g_cases[g_case].where) : n == 0 && WIFEXITED(st) && WEXITSTATUS(st) == 0;
		printf("%s: %s: %s\n", ok ? "ok" : "FAIL", g_cases[g_case].name, kind ? kind : "nothing reported");
		if (!ok) printf("status 0x%x\n%s\n", (unsigned)st, text);
		bad |= !ok;
	}
	puts(bad ? "FAILED" : "ok");
	return bad;
}
