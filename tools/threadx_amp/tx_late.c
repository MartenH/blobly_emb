/* tx_late.c — one core on the Linux port (docs/threadx-linux-port.md) that Linux holds up: the process is
 * stopped for 200 ms, twice, and afterwards no ThreadX timer may have lost time. Then an ISR that lets others in,
 * and is not to be switched away from before it is done. `make threadx-cores` runs it; exit 0 means it held. */
#include <signal.h>
#include <stdio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "tx_api.h"
#include "tx_linux.h"

static TX_THREAD g_high, g_low, g_check;
static TX_TIMER g_every10;
static ULONG g_stack[3][1024];
static volatile unsigned g_fired, g_nested, g_waited, g_waits, g_in_isr, g_bad;
static int g_failed;

static void pause_ms(long ms) {
	struct timespec t = {ms / 1000, ms % 1000 * 1000000};
	nanosleep(&t, NULL);
}

static void check(int ok, const char *what, unsigned long got) {
	printf("%s %s: %lu\n", ok ? "  ok:" : "  FAIL:", what, got);
	g_failed |= !ok;
}

static void every10(ULONG in) {
	(void)in;
	g_fired++;
}

/* sleeps by the tick, so there is always a timer to expire, and sees what a thread may */
static void high(ULONG in) {
	(void)in;
	for (;;) {
		if (g_in_isr) g_bad++;
		if (tx_thread_sleep(1) != TX_SUCCESS) g_bad++;
	}
}

static void low(ULONG in) {
	(void)in;
	for (;;) {
		/* masked for longer than a tick, so that the tick waits beside the interrupt */
		UINT was = tx_interrupt_control(TX_INT_DISABLE);
		struct timespec t0, t;
		clock_gettime(CLOCK_MONOTONIC, &t0);
		do clock_gettime(CLOCK_MONOTONIC, &t);
		while ((t.tv_sec - t0.tv_sec) * 1000000000l + t.tv_nsec - t0.tv_nsec < 1500000l);
		tx_linux_irq_raise(0, 3);
		(void)tx_interrupt_control(was);
	}
}

static void isr(int irq) {
	(void)irq;
	g_in_isr = 1;
	ULONG from = tx_time_get();
	(void)tx_interrupt_control(TX_INT_ENABLE);
	(void)tx_interrupt_control(TX_INT_DISABLE);
	g_nested += tx_time_get() != from;
	g_in_isr = 0;
}

/* the same, waiting for an interrupt that comes only then */
static void waiting_isr(int irq) {
	(void)irq;
	g_in_isr = 1;
	ULONG from = tx_time_get();
	(void)tx_interrupt_control(TX_INT_ENABLE);
	struct timespec t0, t;
	clock_gettime(CLOCK_MONOTONIC, &t0);
	do clock_gettime(CLOCK_MONOTONIC, &t);
	while (tx_time_get() - from < 3 && t.tv_sec - t0.tv_sec < 2);
	(void)tx_interrupt_control(TX_INT_DISABLE);
	g_waited += tx_time_get() - from >= 3;
	g_waits++;
	g_in_isr = 0;
}

static void run(ULONG in) {
	(void)in;
	pid_t self = getpid(), helper = fork();
	if (helper == 0) {
		signal(SIGALRM, SIG_IGN);
		for (int i = 0; i < 2; i++) {
			pause_ms(100);
			kill(self, SIGSTOP);
			pause_ms(200);
			kill(self, SIGCONT);
		}
		_exit(0);
	}
	ULONG from = tx_time_get();
	unsigned fired = g_fired;
	tx_thread_sleep(1000);
	ULONG slept = tx_time_get() - from;
	fired = g_fired - fired;
	check(slept >= 1000 && slept <= 1005, "ticks a sleep of 1000 took, the core held up for 400 of them", slept);
	check(fired >= 99 && fired <= 101, "times a 10-tick timer fired in it", fired);
	while (waitpid(helper, NULL, WNOHANG) == 0) tx_thread_sleep(1);

	tx_linux_irq_attach(3, isr);
	tx_thread_resume(&g_low);
	tx_thread_sleep(500);
	check(g_nested > 10, "ISRs a tick came into", g_nested);

	/* raised from outside: into a thread that runs, and into an idle core */
	tx_linux_irq_attach(4, waiting_isr);
	for (int idle = 0; idle < 2; idle++) {
		if (idle) tx_thread_suspend(&g_low);
		self = getpid();
		if ((helper = fork()) == 0) {
			signal(SIGALRM, SIG_IGN);
			for (int i = 0; i < 5; i++) {
				pause_ms(20);
				tx_linux_irq_raise(0, 4);
			}
			_exit(0);
		}
		while (waitpid(helper, NULL, WNOHANG) == 0) tx_thread_sleep(1);
		tx_thread_sleep(10);
	}
	check(g_waits >= 2 && g_waited == g_waits, "ISRs that waited for three ticks and got them", g_waited);
	check(g_bad == 0, "times a thread ran inside one", g_bad);
	puts(g_failed ? "FAILED" : "ok");
	fflush(stdout);
	_exit(g_failed);
}

void tx_application_define(void *unused) {
	(void)unused;
	tx_timer_create(&g_every10, "every 10", every10, 0, 10, 10, TX_AUTO_ACTIVATE);
	tx_thread_create(&g_check, "check", run, 0, g_stack[0], sizeof(g_stack[0]), 5, 5, TX_NO_TIME_SLICE, TX_AUTO_START);
	tx_thread_create(&g_high, "high", high, 0, g_stack[1], sizeof(g_stack[1]), 3, 3, TX_NO_TIME_SLICE, TX_AUTO_START);
	tx_thread_create(&g_low, "low", low, 0, g_stack[2], sizeof(g_stack[2]), 9, 9, TX_NO_TIME_SLICE, TX_DONT_START);
}

int main(void) {
	if (tx_linux_cores_init() != 0) return 1; /* the lines are shared: a helper process raises one */
	tx_kernel_enter();
	return 1;
}
