/* tx_switch.c — what happens at every ThreadX thread switch. The kernel calls these from its PendSV
 * handler because every board.mk builds it with TX_ENABLE_EXECUTION_CHANGE_NOTIFY: the guard under the
 * running thread's stack moves with the switch (mpu.h), and an image that traces its threads
 * (-DTRACE_SWITCHES, its Makefile) records it (trace_hooks.c). */
#include "mpu.h"
#include "tx_api.h"

extern TX_THREAD *_tx_thread_current_ptr;

#ifdef TRACE_SWITCHES
void trace_thread_enter(void);
void trace_thread_exit(void);
#endif

void _tx_execution_initialize(void) {}

/* the thread about to run is current: its registers come off its stack after this returns */
void _tx_execution_thread_enter(void) {
	mpu_thread(_tx_thread_current_ptr->tx_thread_stack_start);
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
