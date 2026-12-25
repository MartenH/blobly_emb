#ifndef BLOBLY_OSAL_NATIVE_H
#define BLOBLY_OSAL_NATIVE_H

/* Host/sim OSAL primitives. The target build replaces these with ThreadX
 * equivalents, one kernel per core (AMP, no MPU configured); the V side
 * (osal/osal.v) stays identical. */

void blob_pin_to_cpu(int cpu);

/* A service's wake (boards/common/service.c on target): one binary semaphore per index, with a
 * timed wait. BLOB_SERVICE_N equals ecumodel's service_max. */
#define BLOB_SERVICE_N 8
void blob_service_wake(int idx);
void blob_service_wait(int idx, unsigned long long us);

/* AMP core bring-up (multi-process). Call blob_ioc_shared_init() BEFORE forking
 * so all per-core processes share one IOC region (host equivalent of shared
 * SRAM). blob_start_core forks a process per core, pins it, and runs entry. */
void blob_ioc_shared_init(void);
void *blob_shared_scratch(void);
int  blob_start_core(int core_id, void (*entry)(int, void *), void *arg);
int  blob_wait_core(int pid);

/* IOC: inter-core communication. Fixed static slots, seqlock, last-is-best.
 * This is the ONLY memory shared between partitions — on target it lives in an
 * MPU region with directional (writer RW / reader RO) permissions per channel. */
void blob_ioc_write(int idx, const unsigned char *src, unsigned char len);
int  blob_ioc_read(int idx, unsigned char *dst, unsigned char max_len); /* 1=value, 0=never written */

/* IOC variant 2: lock-free TRIPLE BUFFER. Wait-free for BOTH writer and reader
 * (no retry, ever) for arbitrary non-scalar payloads. Single-writer/single-
 * reader, last-is-best. Costs 3x the payload memory; use when a reader must
 * never spin (e.g. hard-real-time) rather than the seqlock's rare retry. */
void blob_ioc_pub(int idx, const unsigned char *src, unsigned char len);
int  blob_ioc_acq(int idx, unsigned char *dst, unsigned char max_len); /* 1=value, 0=none yet */
/* Like blob_ioc_acq, but 1 only when it consumed a buffer the writer published since this reader's
 * previous acquire (and the value is not empty); 0 when it served the last good value again. */
int  blob_ioc_acq_fresh(int idx, unsigned char *dst, unsigned char max_len);

/* IOC variant 3: DOUBLE BUFFER (2x memory). Wait-free both sides, but tear-free
 * only when the reader keeps up (read latency < write interval) — the common
 * "signals at intervals" case. The memory-conscious middle ground between the
 * 1x seqlock and the 3x triple buffer. On target this slot maps naturally onto
 * a HW-semaphore- or DMA-backed double buffer. */
void blob_ioc_pub2(int idx, const unsigned char *src, unsigned char len);
int  blob_ioc_acq2(int idx, unsigned char *dst, unsigned char max_len);

/* The event queues of the region: the words from `off` on. The ring in them (one writer per word)
 * is boards/common/evq.h, reached through comm/evq. */
unsigned *blob_evq_at(unsigned off);
/* The buffer pools of the region: the bytes from `off` on. The pool in them is boards/common/bulk.h's,
 * reached through comm/bulk. */
void *blob_bulk_at(unsigned off);

#ifdef BLOBLY_THREADX
/* The ThreadX backend (osal_threadx.c): start a core's entry, and sleep through the scheduler. */
int  blob_tx_start_core(int core_id, void (*entry)(int, void *), void *arg);
void blob_tx_sleep_us(unsigned long long us);
#endif

#endif
