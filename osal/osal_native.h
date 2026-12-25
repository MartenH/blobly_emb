#ifndef BLOBLY_OSAL_NATIVE_H
#define BLOBLY_OSAL_NATIVE_H

/* Host/sim OSAL primitives. The target build replaces these with ThreadX
 * equivalents, one kernel per core (AMP, no MPU configured); the V side
 * (osal/osal.v) stays identical. */

#include <stddef.h>

void blob_pin_to_cpu(int cpu);

/* The boards' signal cells (boards/common/iocb.c, compiled by osal_cells.c): the calls the generated
 * code makes, declared for the program V writes. */
void iocb_cfg(int i, unsigned short size);
void iocb_pub(int i, const void *src);
void iocb_get(int i, void *dst);
int  iocb_get_ever(int i, void *dst);

/* `share` called with each array of the signal cells' pool (osal_cells.c) */
void blob_cells_each(void (*share)(void *, size_t));

/* AMP core bring-up (multi-process). Call blob_ioc_shared_init() BEFORE forking
 * so all per-core processes share the signal cells and the scratch (host equivalent of
 * shared SRAM). blob_start_core forks a process per core, pins it, and runs entry. */
void blob_ioc_shared_init(void);
void *blob_shared_scratch(void);
int  blob_start_core(int core_id, void (*entry)(int, void *), void *arg);
int  blob_wait_core(int pid);

/* The event queues of the arena: the words from `off` on. The ring in them (one writer per word)
 * is boards/common/evq.h, reached through comm/evq. */
unsigned *blob_evq_at(unsigned off);

#ifdef BLOBLY_THREADX
/* The ThreadX backend (osal_threadx.c): start a core's entry, and sleep through the scheduler. */
int  blob_tx_start_core(int core_id, void (*entry)(int, void *), void *arg);
void blob_tx_sleep_us(unsigned long long us);
#endif

#endif
