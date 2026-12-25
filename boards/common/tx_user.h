/* tx_user.h — what this repo asks of ThreadX. The kernel's own files and every file that includes tx_api.h
 * read it (TX_INCLUDE_USER_DEFINE_FILE, boards/common/mpu.mk), so a thread's control block is one layout
 * everywhere. The port's assembly reads it too: nothing here but #define. */
#ifndef BLOBLY_TX_USER_H
#define BLOBLY_TX_USER_H

/* the kernel calls tx_switch.c at every thread switch: the memory protection moves with the thread */
#define TX_ENABLE_EXECUTION_CHANGE_NOTIFY

/* the kernel's timer thread: its usual 1024 bytes and the room its guard takes (mpu.h MPU_GUARD_ROOM) */
#define TX_TIMER_THREAD_STACK_SIZE 1280

/* a thread's application memory (mpu.h), 0 for a thread that runs none */
#define TX_THREAD_USER_EXTENSION struct app_area *tx_thread_app;

#endif
