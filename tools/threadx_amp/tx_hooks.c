/* tx_hooks.c — ThreadX's execution-change hooks (TX_ENABLE_EXECUTION_CHANGE_NOTIFY) on the Linux port of
 * osal/txport_linux: `make threadx-cores` runs it. The boards' load, trace and stack guard hang on them (boards/common/
 * tx_switch.c), so they must come as on a Cortex-M:
 *
 *   - with interrupts masked, enter and exit in turns, both naming the thread that comes or goes
 *   - between them the thread named runs, and no other
 *   - an ISR's pair around the ISR, on the thread it interrupts; a more urgent one's inside it */
#define _GNU_SOURCE
#include "tx_api.h"
#include "tx_thread.h"
#include "tx_linux.h"
#include <stdio.h>
#include <unistd.h>

VOID _tx_execution_initialize(VOID);
VOID _tx_execution_thread_enter(VOID);
VOID _tx_execution_thread_exit(VOID);
VOID _tx_execution_isr_enter(VOID);
VOID _tx_execution_isr_exit(VOID);

#define TICKS 500

static TX_THREAD g_check, g_spin[2], g_waits, g_short;
static UCHAR g_stk[5][2048];
static TX_SEMAPHORE g_bell;
static TX_THREAD *volatile g_in; /* the thread the hooks say runs */
static volatile unsigned g_enters, g_exits, g_isrs, g_bells, g_isr_depth, g_inner;
static volatile int g_isr[8]; /* those that run, the innermost last */
static volatile unsigned g_unmasked, g_unpaired, g_unnamed, g_wrong, g_preempted, g_idle, g_ends;

VOID _tx_execution_initialize(VOID) {}
VOID _tx_execution_thread_enter(VOID) {
	g_unmasked += !_tx_linux_int_off;
	g_unpaired += g_in != TX_NULL;
	g_unnamed += _tx_thread_current_ptr == TX_NULL;
	g_in = _tx_thread_current_ptr;
	g_enters++;
}
VOID _tx_execution_thread_exit(VOID) {
	g_unmasked += !_tx_linux_int_off;
	g_unpaired += g_in == TX_NULL;
	g_unnamed += g_in != _tx_thread_current_ptr;
	if (g_in && g_in->tx_thread_state == TX_READY) g_preempted++;
	g_in = TX_NULL;
	g_exits++;
}
VOID _tx_execution_isr_enter(VOID) {
	g_unmasked += !_tx_linux_int_off;
	g_unnamed += g_in != _tx_thread_current_ptr;
	g_idle += g_in == TX_NULL;
	g_inner += g_isr_depth != 0;
	g_isr[g_isr_depth++ & 7u] = _tx_linux_vector;
	g_isrs++;
}
VOID _tx_execution_isr_exit(VOID) {
	g_unmasked += !_tx_linux_int_off;
	g_unpaired += g_isr_depth == 0 || g_isr[--g_isr_depth & 7u] != _tx_linux_vector;
}

/* called by a thread: is it the one the hooks named? */
static void look(TX_THREAD *me) {
	g_wrong += g_in != me || g_isr_depth != 0;
}

static void bell_isr(int irq) {
	g_bells++;
	g_wrong += g_isr_depth == 0 || g_isr[(g_isr_depth - 1) & 7u] != 16 + irq;
	tx_semaphore_put(&g_bell);
}
/* less urgent, so that the bell comes into it */
static void outer_isr(int irq) {
	tx_linux_irq_raise(0, 3);
	g_wrong += g_isr_depth != 1 || g_isr[0] != 16 + irq;
}

static void spin_entry(ULONG i) {
	for (;;) look(&g_spin[i]);
}
static void waits_entry(ULONG in) {
	(void)in;
	for (;;) {
		tx_semaphore_get(&g_bell, TX_WAIT_FOREVER);
		look(&g_waits);
	}
}
static void short_entry(ULONG in) {
	(void)in;
	look(&g_short);
	g_ends++;
}

static void check_entry(ULONG in) {
	(void)in;
	for (int i = 0; i < TICKS; i++) {
		look(&g_check);
		tx_linux_irq_raise(0, i & 1 ? 3 : 4);
		if (i % 10 == 9) { /* a thread that ends, and runs again */
			tx_thread_reset(&g_short);
			tx_thread_resume(&g_short);
		}
		if (i == TICKS / 2) { /* and the core idles between the ticks */
			tx_thread_suspend(&g_spin[0]);
			tx_thread_suspend(&g_spin[1]);
		}
		tx_thread_sleep(1);
	}
	int bad = 0;
#define CHECK(ok, what, ...) do { int ok_ = (ok); bad |= !ok_; printf("  %s: " what "\n", ok_ ? "ok" : "FAIL", __VA_ARGS__); } while (0)
	CHECK(g_enters == g_exits + 1 && !g_unpaired, "enter and exit take turns: %u and %u, %u out of turn", g_enters, g_exits, g_unpaired);
	CHECK(!g_unnamed, "hooks that named another thread than the kernel: %u", g_unnamed);
	CHECK(!g_unmasked, "hooks called with interrupts open: %u", g_unmasked);
	CHECK(!g_wrong, "times a thread or an ISR ran that the hooks had not named: %u", g_wrong);
	CHECK(g_preempted > TICKS / 4, "threads that left while ready, which a preemption is: %u", g_preempted);
	CHECK(g_isrs > TICKS && g_bells >= TICKS - 1 && g_idle > 0, "ISRs: %u, of them doorbells %u, on an idle core %u", g_isrs, g_bells, g_idle);
	CHECK(g_inner >= TICKS / 2 - 1, "of them inside another: %u", g_inner);
	CHECK(g_ends == TICKS / 10, "threads that ended: %u", g_ends);
	puts(bad ? "FAILED" : "ok");
	fflush(stdout);
	_exit(bad);
}

void tx_application_define(void *mem) {
	(void)mem;
	tx_semaphore_create(&g_bell, "bell", 0);
	tx_linux_irq_attach(3, bell_isr);
	tx_linux_irq_attach(4, outer_isr);
	tx_linux_irq_priority(4, 12);
	tx_thread_create(&g_check, "check", check_entry, 0, g_stk[0], sizeof(g_stk[0]), 5, 5, TX_NO_TIME_SLICE, TX_AUTO_START);
	tx_thread_create(&g_waits, "waits", waits_entry, 0, g_stk[1], sizeof(g_stk[0]), 3, 3, TX_NO_TIME_SLICE, TX_AUTO_START);
	tx_thread_create(&g_short, "short", short_entry, 0, g_stk[2], sizeof(g_stk[0]), 7, 7, TX_NO_TIME_SLICE, TX_DONT_START);
	for (int i = 0; i < 2; i++)
		tx_thread_create(&g_spin[i], "spin", spin_entry, (ULONG)i, g_stk[3 + i], sizeof(g_stk[0]), 10, 10, 1, TX_AUTO_START);
}

int main(void) {
	tx_kernel_enter();
	return 1;
}
