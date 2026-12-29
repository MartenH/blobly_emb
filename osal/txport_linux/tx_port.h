/* tx_port.h — ThreadX on Linux with a context switch of its own (docs/threadx-linux-port.md): one kernel
 * per process, one process per core. It replaces ThreadX's ports/linux/gnu on the include path; the
 * kernel's own sources are untouched. x86-64 and i386 (-m32, whose data has a Cortex-M's sizes).
 *
 * The names and types are the ones every ThreadX port defines (after ports/linux/gnu/inc/tx_port.h,
 * MIT, Eclipse ThreadX contributors). */
#ifndef TX_PORT_H
#define TX_PORT_H

#ifdef TX_INCLUDE_USER_DEFINE_FILE
#include "tx_user.h"
#endif

#include <stdlib.h>
#include <string.h>
#include <stdint.h>

typedef void           VOID;
typedef char           CHAR;
typedef unsigned char  UCHAR;
typedef int            INT;
typedef unsigned int   UINT;
typedef short          SHORT;
typedef unsigned short USHORT;
typedef uint64_t       ULONG64;
#define ULONG64_DEFINED

/* ULONG is 32 bits, as on a Cortex-M; a pointer kept in kernel storage is an ALIGN_TYPE */
#ifdef __LP64__
typedef int          LONG;
typedef unsigned int ULONG;
#define ALIGN_TYPE_DEFINED
typedef unsigned long long ALIGN_TYPE;
#define TX_BYTE_BLOCK_FREE ((ALIGN_TYPE) 0xFFFFEEEEFFFFEEEE)
#else
typedef long          LONG;
typedef unsigned long ULONG;
#endif

#ifndef TX_MAX_PRIORITIES
#define TX_MAX_PRIORITIES 32
#endif
#ifndef TX_TIMER_TICKS_PER_SECOND
#define TX_TIMER_TICKS_PER_SECOND ((ULONG) 1000) /* the boards' tick */
#endif

/* A thread runs on a stack the port maps for it, with a guard page below; the one handed to
 * tx_thread_create is a target's size, and a Linux signal frame alone can exceed it. */
#ifndef TX_LINUX_STACK_SIZE
#define TX_LINUX_STACK_SIZE (256 * 1024)
#endif
#ifndef TX_LINUX_MEMORY_SIZE
#define TX_LINUX_MEMORY_SIZE 64000 /* what tx_application_define is given */
#endif
#ifndef TX_MINIMUM_STACK
#define TX_MINIMUM_STACK 200
#endif
#ifndef TX_TIMER_THREAD_STACK_SIZE
#define TX_TIMER_THREAD_STACK_SIZE 400
#endif
#ifndef TX_TIMER_THREAD_PRIORITY
#define TX_TIMER_THREAD_PRIORITY 0
#endif

#define TX_INT_DISABLE 1
#define TX_INT_ENABLE  0

#ifndef TX_TRACE_TIME_SOURCE
ULONG _tx_linux_time_stamp(VOID); /* CLOCK_MONOTONIC, ns */
#define TX_TRACE_TIME_SOURCE _tx_linux_time_stamp()
#endif
#ifndef TX_TRACE_TIME_MASK
#define TX_TRACE_TIME_MASK 0xFFFFFFFFUL
#endif

#define TX_PORT_SPECIFIC_BUILD_OPTIONS 0
#define TX_INLINE_INITIALIZATION
#ifdef TX_ENABLE_STACK_CHECKING
#undef TX_DISABLE_STACK_FILLING
#endif

/* the tick starts when the scheduler does, after tx_application_define */
VOID _tx_linux_start_interrupts(VOID);
#define TX_PORT_SPECIFIC_PRE_SCHEDULER_INITIALIZATION _tx_linux_start_interrupts();

#define TX_THREAD_EXTENSION_0 VOID *tx_thread_linux_sp;    /* where it was switched out */ \
                              VOID *tx_thread_linux_stack; /* its mapping, guard page first */ \
                              VOID *tx_thread_linux_frames; /* AddressSanitizer's */
#define TX_THREAD_EXTENSION_1
#define TX_THREAD_EXTENSION_2
#define TX_THREAD_EXTENSION_3
#define TX_BLOCK_POOL_EXTENSION
#define TX_BYTE_POOL_EXTENSION
#define TX_EVENT_FLAGS_GROUP_EXTENSION
#define TX_MUTEX_EXTENSION
#define TX_QUEUE_EXTENSION
#define TX_SEMAPHORE_EXTENSION
#define TX_TIMER_EXTENSION
#ifndef TX_THREAD_USER_EXTENSION
#define TX_THREAD_USER_EXTENSION
#endif

#define TX_THREAD_CREATE_EXTENSION(thread_ptr)
#define TX_THREAD_DELETE_EXTENSION(thread_ptr)
#define TX_THREAD_COMPLETED_EXTENSION(thread_ptr)
#define TX_THREAD_TERMINATED_EXTENSION(thread_ptr)
#define TX_BLOCK_POOL_CREATE_EXTENSION(pool_ptr)
#define TX_BYTE_POOL_CREATE_EXTENSION(pool_ptr)
#define TX_EVENT_FLAGS_GROUP_CREATE_EXTENSION(group_ptr)
#define TX_MUTEX_CREATE_EXTENSION(mutex_ptr)
#define TX_QUEUE_CREATE_EXTENSION(queue_ptr)
#define TX_SEMAPHORE_CREATE_EXTENSION(semaphore_ptr)
#define TX_TIMER_CREATE_EXTENSION(timer_ptr)
#define TX_BLOCK_POOL_DELETE_EXTENSION(pool_ptr)
#define TX_BYTE_POOL_DELETE_EXTENSION(pool_ptr)
#define TX_EVENT_FLAGS_GROUP_DELETE_EXTENSION(group_ptr)
#define TX_MUTEX_DELETE_EXTENSION(mutex_ptr)
#define TX_QUEUE_DELETE_EXTENSION(queue_ptr)
#define TX_SEMAPHORE_DELETE_EXTENSION(semaphore_ptr)
#define TX_TIMER_DELETE_EXTENSION(timer_ptr)

/* a deleted thread's stack goes back; a reset one keeps it for its next run */
struct TX_THREAD_STRUCT;
VOID _tx_linux_stack_free(struct TX_THREAD_STRUCT *thread_ptr);
#define TX_THREAD_DELETE_PORT_COMPLETION(thread_ptr) _tx_linux_stack_free(thread_ptr);

#ifdef __LP64__
/* a timer's parameter is a ULONG, too short for the thread it times out: kept as a pointer */
#define TX_TIMER_INTERNAL_EXTENSION VOID *tx_timer_internal_extension_ptr;
#define TX_THREAD_CREATE_TIMEOUT_SETUP(t)                                                  \
	(t) -> tx_thread_timer.tx_timer_internal_timeout_function = &(_tx_thread_timeout); \
	(t) -> tx_thread_timer.tx_timer_internal_timeout_param = 0;                        \
	(t) -> tx_thread_timer.tx_timer_internal_extension_ptr = (VOID *) (t);
#define TX_THREAD_TIMEOUT_POINTER_SETUP(t) \
	(t) = (TX_THREAD *) _tx_timer_expired_timer_ptr -> tx_timer_internal_extension_ptr;
#endif

/* Interrupt lockout: a flag of this process. A signal that finds it set is kept, and taken by whoever
 * clears it, so neither half is a system call. The barriers are the compiler's alone: a signal
 * handler runs on the CPU it interrupts. */
extern volatile UINT _tx_linux_int_off;
extern volatile UINT _tx_linux_pending;
extern volatile UINT _tx_linux_sigs_blocked;
VOID _tx_linux_int_take(VOID);

static inline UINT _tx_linux_int_disable(VOID) {
	UINT was = _tx_linux_int_off;
	_tx_linux_int_off = 1;
	__asm__ volatile("" ::: "memory");
	return was;
}

static inline VOID _tx_linux_int_restore(UINT was) {
	__asm__ volatile("" ::: "memory");
	_tx_linux_int_off = was;
	__asm__ volatile("" ::: "memory");
	if (was == 0 && (_tx_linux_pending | _tx_linux_sigs_blocked)) _tx_linux_int_take();
}

#define TX_INTERRUPT_SAVE_AREA       UINT tx_saved_posture;
#define TX_DISABLE                   tx_saved_posture = _tx_linux_int_disable();
#define TX_RESTORE                   _tx_linux_int_restore(tx_saved_posture);
#define TX_BLOCK_POOL_DISABLE        TX_DISABLE
#define TX_BYTE_POOL_DISABLE         TX_DISABLE
#define TX_EVENT_FLAGS_GROUP_DISABLE TX_DISABLE
#define TX_MUTEX_DISABLE             TX_DISABLE
#define TX_QUEUE_DISABLE             TX_DISABLE
#define TX_SEMAPHORE_DISABLE         TX_DISABLE

#ifdef TX_THREAD_INIT
CHAR _tx_version_id[] = "ThreadX Linux, one kernel per core (blobly_emb osal/txport_linux) *";
#else
extern CHAR _tx_version_id[];
#endif

#endif
