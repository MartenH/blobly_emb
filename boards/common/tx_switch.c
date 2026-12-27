/* tx_switch.c — what happens at every ThreadX thread switch. The kernel calls these from its PendSV
 * handler because tx_user.h asks for it: the guard under the running thread's stack, its application memory
 * and its privileges move with the switch (mpu.h), and an image that traces its threads (-DTRACE_SWITCHES,
 * its Makefile) records it (trace_hooks.c). */
#include <stddef.h>
#include "mpu.h"
#include "tx_api.h"

extern TX_THREAD *_tx_thread_current_ptr;

/* watch.c, which knows no ThreadX, counts a thread's runs there (watch_shown) */
_Static_assert(offsetof(TX_THREAD, tx_thread_run_count) == 4u && sizeof(ULONG) == 4u, "a TX_THREAD's second word");

#ifdef TRACE_SWITCHES
void trace_thread_enter(void);
void trace_thread_exit(void);
#endif

void _tx_execution_initialize(void) {}

#if MCU_MPU_REGIONS >= 16
struct app_area *g_app_now;

/* A thread that was stopped inside application code (app_call.c) goes on without privileges, any other
 * with them. */
void app_thread(struct app_area *a) {
	uint32_t control;
	g_app_now = a;
	mpu_app(a);
	__asm__ volatile("mrs %0, control" : "=r"(control));
	control = a != 0 && a->sp != 0 ? control | 1u : control & ~1u;
	__asm__ volatile("msr control, %0\n\tisb" ::"r"(control) : "memory");
}
#endif

/* the thread about to run is current: its registers come off its stack after this returns */
void _tx_execution_thread_enter(void) {
	const TX_THREAD *t = _tx_thread_current_ptr;
	mpu_thread(t->tx_thread_stack_start);
#if MCU_MPU_REGIONS >= 16
	app_thread(t->tx_thread_app);
#endif
#ifdef TRACE_SWITCHES
	trace_thread_enter();
#endif
}

/* the thread that stops is still current, or none is: the core was idle */
void _tx_execution_thread_exit(void) {
#ifdef TRACE_SWITCHES
	trace_thread_exit();
#endif
}
