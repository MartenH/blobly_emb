/* Wait-free triple-buffer IOC for cross-THREAD signals — the ONE copy every target
 * example compiles against (it is a platform CONTRACT: generated V code and each
 * example's glue C share the handoff protocol, so per-example copies could only
 * drift into an ABI bug).
 *
 * A single-producer / single-consumer "latest value wins" channel: the writer always has
 * a private buffer to fill and the reader always gets the most recent COMPLETE value —
 * neither ever waits on the other or tears a value (the blobly IOC invariant, ioc-perf memory).
 * Three buffers + one atomically-exchanged index byte (2 index bits + a fresh flag) hand
 * ownership over without a lock. The writer and reader are two ThreadX threads on ONE
 * core (a context switch can land mid-operation, so the exchange must be atomic): ioc_swap
 * below, which on a Cortex-M masks interrupts around a byte load and store and uses no
 * load/store-exclusive instruction (the S32K358 does not support them, docs/s32k358.md, and
 * scripts/check_exclusives.sh refuses an image that holds one).
 * CROSS-CORE this exchange is NOT sound: masking interrupts on one core does not stop the
 * other, and the LDREX/STREX exchange it replaced did not arbitrate between the H755's cores
 * either (162/200k torn reads measured 2026-07-12) — cross-core signals use
 * boards/common/xioc.h (plain-store seq-stamped slots) instead.
 *
 * A signal of ONE WORD (IOC_WORD bytes or fewer) needs none of that: an aligned 32-bit store
 * cannot tear, so its cell is the word itself and a flag, written and read with plain stores and
 * loads — no slots, no exchange, no interrupt masked. ioc_init picks the form from the size, and
 * the calls below are the same for both. The flag answers "has it ever been published": the
 * writer sets it AFTER the value and nobody ever clears it, so no read can use up the one publish
 * another read is waiting for.
 *
 * Arenas are SIZE-PROPORTIONAL: each channel carries 3 x the SIGNAL's byte size (caller-
 * owned arena, sized at the call site where the signal type is known), never 3 x the
 * ceiling — copies and RAM stay proportional to the signal. IOC_MAX is the loud upper
 * bound (the host slot bound, osal_native.c, and the eth PDU bound, comm.com max_pdu);
 * anything bigger is not signal state and rides an owner-buffer path (trace ring,
 * ISO-TP link), never an IOC cell.
 */
#ifndef BLOBLY_IOC_H
#define BLOBLY_IOC_H

#include <stdint.h>

/* The IOC payload ceiling. The validator rejects wider signals at build time; this
 * bound exists so glue arenas have a named limit, not so channels allocate it. */
#define IOC_MAX 64

/* IOC_ARENA_BYTES: one channel's arena size, rounded to a full Cortex-M7 cache
 * line (and the arena storage must be aligned(32)) so independent channels never
 * share a line — the documented no-false-sharing invariant. Same-core threads
 * with D-cache off don't strictly need it, but the contract must hold everywhere
 * ioc.h is compiled (shared-SRAM placements included), so the rounding is part
 * of the arena contract, not a per-example choice. */
#define IOC_LINE 32u
#define IOC_ARENA_BYTES(size) ((3u * (uint32_t)(size) + (IOC_LINE - 1u)) & ~(IOC_LINE - 1u))

/* The SCALAR wrapper shape (two u32s) the existing glue pools expose to generated
 * code (ioc_pub/ioc_get by index); struct-bearing channels use the byte API. */
typedef struct {
	uint32_t a;
	uint32_t b;
} sig_t;

#define IOC_FRESH 0x04u /* bit2 of `shared`: the middle buffer holds an unread value; in a
                           one-word cell: a value was published (never cleared) */

/* The widest payload one aligned store carries whole: a cell this size or smaller is one word. */
#define IOC_WORD 4u

typedef struct __attribute__((aligned(32))) {
	volatile uint8_t *arena; /* caller-owned, 3 * size bytes; unused by a one-word cell */
	uint16_t size;           /* one signal's byte size (<= IOC_MAX) */
	volatile unsigned char shared; /* bits0-1: index of the latest published slot; bit2: fresh */
	unsigned char wr;              /* writer's private slot (writer-only) */
	unsigned char rd;              /* reader's private slot (reader-only) */
	uint32_t word;                 /* a one-word cell's value, the whole of it (size <= IOC_WORD) */
} ioc_t;

/* ioc_swap: *p takes `v` and what it held is returned, as one step against every thread and
 * handler of this core. On ARMv7E-M (Cortex-M4/M7) the load and the store run with interrupts
 * masked (PRIMASK saved and restored, so it nests inside a masked region), between DMBs, in
 * privileged code (CPSID does nothing unprivileged; every ThreadX thread here is privileged). It
 * never repeats and never waits, so the wait-free promise above holds. Elsewhere — the host —
 * it is the compiler's atomic exchange, which tools/xioc's ioc_test runs between two threads. */
static inline unsigned char ioc_swap(volatile unsigned char *p, unsigned char v)
{
#if defined(__ARM_ARCH_7EM__)
	uint32_t primask;
	__asm volatile("mrs %0, primask\n\tcpsid i\n\tdmb" : "=r"(primask) : : "memory");
	unsigned char prev = *p;
	*p = v;
	__asm volatile("dmb\n\tmsr primask, %0" : : "r"(primask) : "memory");
	return prev;
#else
	return __atomic_exchange_n(p, v, __ATOMIC_ACQ_REL);
#endif
}

/* Volatile byte copy: the payload is copied element-by-element through volatile
 * pointers (never a plain aggregate assignment) so the compiler cannot cache or
 * reorder a payload access relative to the atomic index publish — the invariant
 * that keeps the protocol correct beyond the coherent single-core case. */
static inline void ioc_vcopy(volatile uint8_t *dst, const volatile uint8_t *src, uint16_t n)
{
	for (uint16_t i = 0; i < n; i++)
		dst[i] = src[i];
}

/* A one-word cell. The value goes in before the flag (release) and is read after it (acquire), so
 * a reader that sees the flag sees the first published value or a later one; before the flag it
 * reads the zero the cell started with. Both sides are straight-line loads and stores of one
 * aligned word: wait-free, and nothing a context switch can split. */
static inline int ioc_is_word(const ioc_t *b)
{
	return b->size <= IOC_WORD;
}

static inline void ioc_word_put(ioc_t *b, uint32_t v)
{
	__atomic_store_n(&b->word, v, __ATOMIC_RELEASE);
	__atomic_store_n(&b->shared, (unsigned char)IOC_FRESH, __ATOMIC_RELEASE);
}

static inline uint32_t ioc_word_get(ioc_t *b, int *ever)
{
	*ever = __atomic_load_n(&b->shared, __ATOMIC_ACQUIRE) != 0u;
	return *ever ? __atomic_load_n(&b->word, __ATOMIC_ACQUIRE) : 0u;
}

/* Init to three distinct zeroed slots so writer, reader, and the shared middle never
 * alias. The arena must hold 3 * size bytes and belongs to this channel alone; a one-word
 * cell (size <= IOC_WORD) takes none, and `arena` may be 0. */
static inline void ioc_init(ioc_t *b, volatile uint8_t *arena, uint16_t size)
{
	b->arena = arena;
	b->size = size;
	b->word = 0u;
	b->shared = 0u; /* slot 0 is the middle, not fresh */
	b->wr = 1u;
	b->rd = 2u;
	if (ioc_is_word(b))
		return;
	for (uint32_t i = 0; i < 3u * (uint32_t)size; i++)
		arena[i] = 0u;
}

/* Publish the value at `v` (size bytes) as the latest. Fill the private back buffer
 * (volatile copy), then atomically swap it into `shared` (marking it fresh) and take
 * whatever slot was there as the new back. The exchange (ioc_swap) orders the payload
 * store before the index publish. */
static inline void ioc_write_bytes(ioc_t *b, const void *v)
{
	if (ioc_is_word(b)) {
		uint32_t w = 0u;
		ioc_vcopy((volatile uint8_t *)&w, (const volatile uint8_t *)v, b->size);
		ioc_word_put(b, w);
		return;
	}
	ioc_vcopy(b->arena + (uint32_t)b->wr * b->size, (const volatile uint8_t *)v, b->size);
	unsigned char prev = ioc_swap(&b->shared, (unsigned char)(b->wr | IOC_FRESH));
	b->wr = prev & 0x03u;
}

/* Read the most recent complete value into `out` (size bytes). If a fresh value has
 * been published, atomically swap our front buffer for the middle (clearing fresh);
 * otherwise re-read the last one — either way it never blocks and never sees a
 * half-written value. The ACQUIRE load orders the payload read after the index. */
static inline void ioc_read_bytes(ioc_t *b, void *out)
{
	if (ioc_is_word(b)) {
		int ever;
		uint32_t w = ioc_word_get(b, &ever);
		ioc_vcopy((volatile uint8_t *)out, (const volatile uint8_t *)&w, b->size);
		return;
	}
	if (__atomic_load_n(&b->shared, __ATOMIC_ACQUIRE) & IOC_FRESH) {
		unsigned char prev = ioc_swap(&b->shared, b->rd);
		b->rd = prev & 0x03u;
	}
	ioc_vcopy((volatile uint8_t *)out, b->arena + (uint32_t)b->rd * b->size, b->size);
}

/* ioc_read_bytes_ever: ioc_read_bytes plus a race-free ever-published report
 * (REQ-IO-009). *ever latches from the SAME atomic exchange that consumes the fresh
 * flag — a separate pre-read freshness check can lose the only sample of a short
 * pulse (publisher lands between the check and the read; the read consumes it while
 * the caller still believes "never published"). Only the reader clears FRESH, so
 * exchange-path-taken == a value was truly published. *ever is monotonic only if
 * the caller latches it (see ioc_get_ever in comm_glue.c). A one-word cell's flag is never
 * cleared, so its *ever is monotonic by itself. */
static inline void ioc_read_bytes_ever(ioc_t *b, void *out, int *ever)
{
	*ever = 0;
	if (ioc_is_word(b)) {
		uint32_t w = ioc_word_get(b, ever);
		ioc_vcopy((volatile uint8_t *)out, (const volatile uint8_t *)&w, b->size);
		return;
	}
	if (__atomic_load_n(&b->shared, __ATOMIC_ACQUIRE) & IOC_FRESH) {
		unsigned char prev = ioc_swap(&b->shared, b->rd);
		b->rd = prev & 0x03u;
		if (prev & IOC_FRESH)
			*ever = 1;
	}
	ioc_vcopy((volatile uint8_t *)out, b->arena + (uint32_t)b->rd * b->size, b->size);
}

/* --- the scalar convenience layer: the existing pools' sig_t shape -------------
 * A pool cell is sized sizeof(sig_t) for a signal of two words, IOC_WORD for a signal of one:
 * that one carries `a` alone, and `b` reads 0. */

static inline void ioc_write(ioc_t *b, sig_t v)
{
	if (ioc_is_word(b))
		ioc_word_put(b, v.a);
	else
		ioc_write_bytes(b, &v);
}

static inline sig_t ioc_read_ever(ioc_t *b, int *ever)
{
	sig_t r = {0u, 0u};
	if (ioc_is_word(b))
		r.a = ioc_word_get(b, ever);
	else
		ioc_read_bytes_ever(b, &r, ever);
	return r;
}

static inline sig_t ioc_read(ioc_t *b)
{
	int ever;
	return ioc_read_ever(b, &ever);
}

#endif
