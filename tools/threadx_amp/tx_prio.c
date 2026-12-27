/* tx_prio.c — interrupt priorities on the Linux port (osal/txport_linux/README.md): `make threadx-cores` runs it, exit 0
 * means they held. First one step at a time, what runs written down as a string: "<3" where line 3's ISR begins and "3>" where it
 * ends. Then all at once: another process, a timer and the tick raise lines of seven priorities for ISRs that take their
 * time. */
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "tx_api.h"
#include "tx_linux.h"

static TX_THREAD g_check, g_woken, g_spin;
static ULONG g_stack[3][1024];
static TX_SEMAPHORE g_wake, g_puts;
static int g_failed;

static void check(int ok, const char *what, unsigned long got) {
	printf("%s %s: %lu\n", ok ? "  ok:" : "  FAIL:", what, got);
	g_failed |= !ok;
}

/* ---- one step at a time ---- */

static char g_log[128];
static volatile unsigned g_len;
static unsigned g_raises[8];  /* the lines an ISR raises when it runs next, a bit each */
static int g_masks, g_wakes;  /* the line whose ISR does it with interrupts masked, and the one that wakes the thread */

static void put(char a, char b) {
	if (g_len + 2 >= sizeof(g_log)) return;
	g_log[g_len++] = a;
	if (b) g_log[g_len++] = b;
}

static void raise_all(unsigned lines) {
	for (int irq = 7; irq > 0; irq--)
		if (lines & 1u << irq) tx_linux_irq_raise(0, irq);
}

static void logged_isr(int irq) {
	unsigned raises = g_raises[irq];
	g_raises[irq] = 0;
	put('<', (char)('0' + irq));
	UINT was = irq == g_masks ? tx_interrupt_control(TX_INT_DISABLE) : 0;
	raise_all(raises);
	if (irq == g_masks) {
		put('m', 0);
		(void)tx_interrupt_control(was);
	}
	if (irq == g_wakes) tx_semaphore_put(&g_wake);
	if (_tx_linux_vector != 16 + irq) put('?', 0);
	put((char)('0' + irq), '>');
}

static void woken(ULONG in) {
	(void)in;
	for (;;) {
		tx_semaphore_get(&g_wake, TX_WAIT_FOREVER);
		put('T', 0);
	}
}

/* raise `lines` together, and compare what ran */
static void step(const char *what, unsigned lines, const char *expected) {
	g_len = 0;
	UINT was = tx_interrupt_control(TX_INT_DISABLE);
	raise_all(lines);
	(void)tx_interrupt_control(was);
	g_log[g_len] = 0;
	int ok = strcmp(g_log, expected) == 0;
	printf("%s %s: %s\n", ok ? "  ok:" : "  FAIL:", what, g_log);
	if (!ok) printf("        expected %s\n", expected);
	g_failed |= !ok;
	memset(g_raises, 0, sizeof(g_raises));
	g_masks = g_wakes = 0;
}

#define L(irq) (1u << (irq))
static void steps(void) {
	for (int irq = 1; irq <= 4; irq++) tx_linux_irq_attach(irq, logged_isr);

	g_raises[2] = L(1);
	step("all alike, none interrupts another", L(2) | L(3), "<22><11><33>");

	int bad = 0;
	bad |= tx_linux_irq_priority(1, 12) | tx_linux_irq_priority(2, 6) | tx_linux_irq_priority(3, 4) | tx_linux_irq_priority(4, 4);
	check(!bad, "priorities given", 4);
	step("waiting together, the most urgent goes first", L(1) | L(2) | L(3) | L(4), "<33><44><22><11>");
	g_raises[1] = L(2);
	g_raises[2] = L(1) | L(3) | L(4);
	step("a more urgent one interrupts, a less urgent one waits", L(1), "<1<2<44><33>2>1><11>");
	g_raises[3] = L(3) | L(4);
	step("one as urgent waits, and so does the line itself", L(3), "<33><33><44>");
	g_raises[1] = L(3);
	g_masks = 1;
	step("an ISR that masks interrupts is left alone until it ends that", L(1), "<1m<33>1>");
	g_raises[1] = L(3);
	g_wakes = 3;
	step("a thread woken by an inner ISR runs after the outer one", L(1), "<1<33>1>T");

	tx_linux_irq_priority(1, 0);
	step("a priority changed", L(1) | L(3), "<11><33>");
	bad = tx_linux_irq_priority(TX_LINUX_IRQS, 1) == 0 || tx_linux_irq_priority(TX_LINUX_IRQ_TICK - 1, 1) == 0 ||
	      tx_linux_irq_priority(1, TX_LINUX_IRQ_PRIORITIES) == 0;
	check(!bad, "lines and priorities that do not exist are refused", 3);
}

/* ---- the tick beside an ISR ---- */

static volatile ULONG g_ticks_seen;
/* 20 ms, or until five ticks have come where they can */
static void long_isr(int irq) {
	(void)irq;
	struct timespec t0, t;
	ULONG from = tx_time_get();
	clock_gettime(CLOCK_MONOTONIC, &t0);
	do clock_gettime(CLOCK_MONOTONIC, &t);
	while ((t.tv_sec - t0.tv_sec) * 1000 + (t.tv_nsec - t0.tv_nsec) / 1000000 < 20 && tx_time_get() - from < 5);
	g_ticks_seen = tx_time_get() - from;
}

static void tick(void) {
	tx_linux_irq_attach(1, long_isr);
	tx_linux_irq_priority(1, 12);
	tx_linux_irq_raise(0, 1);
	check(g_ticks_seen > 0, "ticks that came into a less urgent ISR", g_ticks_seen);
	tx_linux_irq_priority(TX_LINUX_IRQ_TICK, 13);
	ULONG from = tx_time_get();
	tx_linux_irq_raise(0, 1);
	check(g_ticks_seen == 0, "ticks that came into a more urgent one in 20 ms", g_ticks_seen);
	check(tx_time_get() - from >= 15, "ticks made up for after it", tx_time_get() - from);
	tx_linux_irq_priority(TX_LINUX_IRQ_TICK, TX_LINUX_IRQ_PRIORITY_DEFAULT);
}

/* ---- all at once ---- */

#define LINES  6 /* lines 1 to 5 from the other process, 6 a timer's */
#define ROUNDS 4000
static const unsigned k_priority[1 + LINES] = {0, 14, 11, 9, 5, 2, 7};
static struct {
	atomic_uint answers[1 + LINES];
	atomic_int stop;
} *g_shared;
static volatile unsigned g_level = TX_LINUX_IRQ_PRIORITIES, g_depth, g_deepest, g_wrong_order, g_torn, g_taken, g_most_stack;
static volatile unsigned g_a, g_b;
static volatile unsigned g_spun, g_wrong_sums, g_inside;

static void stress_isr(int irq) {
	unsigned outer = g_level;
	g_wrong_order += k_priority[irq] >= outer;
	g_level = k_priority[irq];
	if (++g_depth > g_deepest) g_deepest = g_depth;
	TX_THREAD *t = tx_thread_identify();
	if (t) {
		CHAR *top = (CHAR *)t->tx_thread_linux_stack + 4096 + TX_LINUX_STACK_SIZE;
		unsigned used = (unsigned)(top - (CHAR *)__builtin_frame_address(0));
		if (used > g_most_stack) g_most_stack = used;
	}
	for (int i = 0; i < 20; i++) {
		UINT was = tx_interrupt_control(TX_INT_DISABLE);
		g_torn += g_a != g_b;
		g_a++;
		for (volatile int spin = 0; spin < 50; spin++) {}
		g_b++;
		(void)tx_interrupt_control(was);
		for (volatile int spin = 0; spin < 200; spin++) {}
	}
	tx_semaphore_put(&g_puts);
	g_depth--;
	g_level = outer;
	atomic_fetch_add(&g_shared->answers[irq], 1);
}

/* registers and the stack below the ISRs must be left as they were */
static void spin(ULONG in) {
	(void)in;
	for (;;) {
		unsigned sum = 1;
		double x = 1.0;
		for (unsigned i = 0; i < 1000; i++) {
			sum = sum * 1664525u + i;
			x = x * 1.0000001 + 0.5;
		}
		static unsigned first;
		static double first_x;
		if (g_spun++ == 0) {
			first = sum;
			first_x = x;
		}
		g_wrong_sums += sum != first || x != first_x;
		g_inside += g_depth != 0;
	}
}

static void other_process(void) {
	unsigned raised[1 + LINES] = {0};
	signal(SIGALRM, SIG_IGN);
	signal(SIGURG, SIG_IGN);
	unsigned random = 1;
	for (int left = LINES - 1; left && !atomic_load(&g_shared->stop);) {
		random = random * 1103515245u + 12345u;
		int irq = 1 + (int)((random >> 16) % (LINES - 1));
		/* each again only once its last was answered: one lost is a line that stops */
		if (raised[irq] == ROUNDS || atomic_load(&g_shared->answers[irq]) != raised[irq]) continue;
		if (++raised[irq] == ROUNDS) left--;
		tx_linux_irq_raise(0, irq);
	}
	_exit(0);
}

static void stress(void) {
	for (int irq = 1; irq <= LINES; irq++) {
		tx_linux_irq_attach(irq, stress_isr);
		tx_linux_irq_priority(irq, k_priority[irq]);
	}
	pid_t helper = fork();
	if (helper == 0) other_process();
	tx_thread_resume(&g_spin);
	tx_linux_timer(6, 200);
	for (int i = 0; i < 15000 && waitpid(helper, NULL, WNOHANG) == 0; i++) {
		tx_thread_sleep(1);
		if (i == 14999) atomic_store(&g_shared->stop, 1);
	}
	tx_linux_timer(6, 0);
	tx_thread_sleep(20);
	while (tx_semaphore_get(&g_puts, TX_NO_WAIT) == TX_SUCCESS) g_taken++;
	unsigned answered = 0;
	for (int irq = 1; irq < LINES; irq++) answered += atomic_load(&g_shared->answers[irq]);
	check(answered == (LINES - 1) * ROUNDS, "interrupts answered of another process's 20000", answered);
	check(g_shared->answers[LINES] > 100, "of a 200 us timer beside them", g_shared->answers[LINES]);
	check(g_wrong_order == 0, "ISRs that came into one as urgent or more", g_wrong_order);
	check(g_deepest >= 3, "ISRs one inside another, the most", g_deepest);
	check(g_torn == 0, "times one came where another had interrupts masked", g_torn);
	check(g_taken == answered + g_shared->answers[LINES], "semaphore puts, one from each", g_taken);
	check(g_spun > 0 && g_wrong_sums == 0, "wrong sums in the thread below", g_wrong_sums);
	check(g_inside == 0, "times a thread ran inside one", g_inside);
	check(g_most_stack < TX_LINUX_STACK_SIZE / 2, "bytes of a thread's stack in use, the most", g_most_stack);
}

static void run(ULONG in) {
	(void)in;
	steps();
	tick();
	stress();
	puts(g_failed ? "FAILED" : "ok");
	fflush(stdout);
	_exit(g_failed);
}

void tx_application_define(void *unused) {
	(void)unused;
	tx_semaphore_create(&g_wake, "wake", 0);
	tx_semaphore_create(&g_puts, "puts", 0);
	tx_thread_create(&g_check, "check", run, 0, g_stack[0], sizeof(g_stack[0]), 5, 5, TX_NO_TIME_SLICE, TX_AUTO_START);
	tx_thread_create(&g_woken, "woken", woken, 0, g_stack[1], sizeof(g_stack[1]), 3, 3, TX_NO_TIME_SLICE, TX_AUTO_START);
	tx_thread_create(&g_spin, "spin", spin, 0, g_stack[2], sizeof(g_stack[2]), 9, 9, TX_NO_TIME_SLICE, TX_DONT_START);
}

int main(void) {
	if (tx_linux_cores_init() != 0) return 1; /* the lines are shared: the other process raises some */
	g_shared = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	if (g_shared == MAP_FAILED) return 1;
	tx_kernel_enter();
	return 1;
}
