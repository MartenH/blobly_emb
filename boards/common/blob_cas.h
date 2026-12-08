/* blob_cas_u32: one compare-and-swap of a 32-bit cell, with no load/store-exclusive instruction on
 * a Cortex-M target (docs/s32k358.md: the S32K358's RM does not support LDREX/STREX, and
 * scripts/check_exclusives.sh refuses any image that holds one).
 *
 * On ARMv7E-M (Cortex-M4/M7) the compare and the store run with interrupts masked (PRIMASK saved
 * and restored, so it nests inside a masked region), between DMBs. That is a CAS between the
 * threads and handlers of ONE core, in privileged code (CPSID does nothing unprivileged), which is
 * all a target asks of it: comm/trace's freeze word is the one user, and it is shared between cores
 * only in the host's multi-core runner. A freeze shared between a target's cores (the H755's two,
 * the S32K358's CM7_0 and CM7_2) would need a cross-core primitive instead. Elsewhere —
 * the host — it is the compiler's atomic compare-exchange, sequentially consistent, which the
 * trace tests run.
 *
 * True when *p held `expected` and now holds `desired`; false, and *p unchanged, otherwise. */
#ifndef BLOB_CAS_H
#define BLOB_CAS_H

#include <stdbool.h>
#include <stdint.h>

static inline bool blob_cas_u32(volatile uint32_t *p, uint32_t expected, uint32_t desired) {
#if defined(__ARM_ARCH_7EM__)
	uint32_t primask;
	__asm volatile("mrs %0, primask\n\tcpsid i\n\tdmb" : "=r"(primask) : : "memory");
	bool ok = *p == expected;
	if (ok) *p = desired;
	__asm volatile("dmb\n\tmsr primask, %0" : : "r"(primask) : "memory");
	return ok;
#else
	return __atomic_compare_exchange_n(p, &expected, desired, false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
#endif
}

#endif
