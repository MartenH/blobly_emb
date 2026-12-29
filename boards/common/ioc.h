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
 * below, by what the MCU has (mcu_features.h): LDREXB/STREXB on a part that supports them, a
 * byte load and store with interrupts masked on one that does not (the S32K358).
 * CROSS-CORE neither form is sound: LDREX/STREX did not arbitrate between the H755's cores
 * (162/200k torn reads measured 2026-07-12), and masking interrupts on one core does not
 * stop the other — cross-core signals use
 * boards/common/xioc.h (plain-store seq-stamped slots) instead.
 *
 * A signal of ONE WORD (IOC_WORD bytes or fewer) needs none of that: an aligned 32-bit store
 * cannot tear, so its cell is the word itself and a flag, written and read with plain stores and
 * loads — no slots, no exchange, no interrupt masked. The flag answers "has it ever been
 * published": the writer sets it AFTER the value and nobody ever clears it, so no read can use up
 * the one publish another read is waiting for.
 *
 * RAM is the signal's own (docs/multicore-perf.md, "What a signal costs in RAM"): a one-word cell is its
 * word and its flag, a wider one three slots of its size (rounded to a word) and four control bytes.
 * Nothing is rounded to a cache line: these cells are shared by the threads of ONE core, which see
 * one cache, so two cells in one line cost nothing (the PC, which compiles this file too, runs them
 * on several cores: that costs it some speed, its caches being coherent). The storage is sized by the node's own signals
 * (gen/ioc_cells.h, written by loom2v; boards/common/ioc_pool.c and iocb.c). IOC_MAX is the loud
 * upper bound (one Ethernet packet's payload); anything bigger is not signal state and rides an
 * owner-buffer path (trace ring, ISO-TP link), never an IOC cell.
 */
#ifndef BLOBLY_IOC_H
#define BLOBLY_IOC_H

#include <stdint.h>

#include "mcu_features.h"

/* The IOC payload ceiling, a SOME/IP event's (comm/someip max_event): ecumodel refuses a wider signal
 * at build time. Any other signal is held to 64 bytes there (signal_max). */
#define IOC_MAX 1400

/* The widest payload one aligned store carries whole: a cell this size or smaller is one word. */
#define IOC_WORD 4u

/* The bytes of one slot of a triple buffer. */
#define IOC_STRIDE(size) (((uint32_t)(size) + 3u) & ~3u)

/* The scalar cell's value (two u32s), what generated code publishes and reads by index;
 * struct-bearing channels use the byte API. */
typedef struct {
	uint32_t a;
	uint32_t b;
} sig_t;

#define IOC_FRESH 0x04u /* bit2 of `shared`: the middle slot holds an unread value */

/* The triple buffer's control bytes. Each has one writer but `shared`, which both sides swap. */
typedef struct {
	volatile unsigned char shared; /* bits0-1: index of the latest published slot; bit2: fresh */
	unsigned char wr;              /* writer's private slot (writer-only) */
	unsigned char rd;              /* reader's private slot (reader-only) */
	unsigned char seen;            /* a value was ever published: the reader's latch */
} ioc_ctl_t;

/* ioc_swap: *p takes `v` and what it held is returned, as one step against every thread and
 * handler of this core.
 *
 * Where the MCU has exclusives, and on the host, it is the compiler's atomic exchange. On a
 * Cortex-M that is LDREXB/STREXB between DMBs: no interrupt is held off and it needs no privilege.
 * It repeats only when an exception lands between the two (taking one clears the core's monitor),
 * so a repeat is paid for by an interrupt that was going to run anyway, never by the other side
 * holding something: neither side waits on the other.
 *
 * Where it has none (MCU_RMW_MASKED), the load and the store run with interrupts masked (PRIMASK
 * saved and restored, so it nests inside a masked region), between DMBs, in privileged code (CPSID
 * does nothing unprivileged; only the platform touches a cell, and it is privileged). That never repeats, and
 * delays an interrupt by those few instructions.
 *
 * tools/xioc's ioc_test runs the host's between two threads; scripts/check_exclusives_test.sh
 * compiles both of the target's. */
static inline unsigned char ioc_swap(volatile unsigned char *p, unsigned char v)
{
#if MCU_RMW_MASKED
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

/* The caller's struct may have any alignment; a slot is whole words. */
typedef struct __attribute__((packed, may_alias)) {
	uint32_t w;
} ioc_any32_t;

/* A payload into a slot and out of one, a word at a time. The slot side is volatile (never a plain
 * aggregate assignment), so the compiler cannot cache or move a payload access across the index
 * publish. A size that is not whole words ends in a word padded with zeros. */
static inline void ioc_copy_in(volatile uint32_t *slot, const void *src, uint16_t size)
{
	const uint8_t *s = (const uint8_t *)src;
	uint16_t n = size;
	for (; n >= 4u; n -= 4u, s += 4)
		*slot++ = ((const ioc_any32_t *)s)->w;
	if (n) {
		uint32_t w = 0u;
		for (uint16_t i = 0; i < n; i++)
			((uint8_t *)&w)[i] = s[i];
		*slot = w;
	}
}

static inline void ioc_copy_out(void *dst, const volatile uint32_t *slot, uint16_t size)
{
	uint8_t *d = (uint8_t *)dst;
	uint16_t n = size;
	for (; n >= 4u; n -= 4u, d += 4)
		((ioc_any32_t *)d)->w = *slot++;
	if (n) {
		uint32_t w = *slot;
		for (uint16_t i = 0; i < n; i++)
			d[i] = ((const uint8_t *)&w)[i];
	}
}

/* A one-word cell. The value goes in before the flag (release) and is read after it (acquire), so
 * a reader that sees the flag sees the first published value or a later one; before the flag it
 * reads the zero the cell started with. Both sides are straight-line loads and stores of one
 * aligned word: wait-free, and nothing a context switch can split. */
static inline void ioc_word_put(volatile uint32_t *word, volatile unsigned char *seen, uint32_t v)
{
	__atomic_store_n(word, v, __ATOMIC_RELEASE);
	__atomic_store_n(seen, 1u, __ATOMIC_RELEASE);
}

static inline int ioc_word_get(const volatile uint32_t *word, const volatile unsigned char *seen, uint32_t *v)
{
	int ever = __atomic_load_n(seen, __ATOMIC_ACQUIRE) != 0u;
	*v = ever ? __atomic_load_n(word, __ATOMIC_ACQUIRE) : 0u;
	return ever;
}

/* The triple buffer over `mem` (three slots of IOC_STRIDE(size) bytes). Writer, reader and the
 * shared middle start on three distinct zeroed slots, so they never alias. */
static inline void ioc_tri_init(ioc_ctl_t *c, volatile uint32_t *mem, uint16_t size)
{
	c->shared = 0u; /* slot 0 is the middle, not fresh */
	c->wr = 1u;
	c->rd = 2u;
	c->seen = 0u;
	for (uint32_t i = 0; i < 3u * IOC_STRIDE(size) / 4u; i++)
		mem[i] = 0u;
}

/* Publish: fill the private back slot, then swap it into `shared` (marking it fresh) and take
 * whatever slot was there as the new back. The swap (ioc_swap) orders the payload before the index. */
static inline void ioc_tri_put(ioc_ctl_t *c, volatile uint32_t *mem, uint16_t size, const void *v)
{
	ioc_copy_in(mem + c->wr * (IOC_STRIDE(size) / 4u), v, size);
	c->wr = ioc_swap(&c->shared, (unsigned char)(c->wr | IOC_FRESH)) & 0x03u;
}

/* Read the most recent complete value. If one is fresh, swap our front slot for the middle
 * (clearing fresh); otherwise read the last one again — it never waits and never sees a
 * half-written value. Returns 1 once a value was EVER published (REQ-IO-009): latched here, from the
 * read that consumes the fresh flag, so no read can use up the one publish of a short pulse that a
 * later read is waiting for. Only the reader clears FRESH, so fresh seen == a value published. */
static inline int ioc_tri_get(ioc_ctl_t *c, const volatile uint32_t *mem, uint16_t size, void *out)
{
	if (__atomic_load_n(&c->shared, __ATOMIC_ACQUIRE) & IOC_FRESH) {
		c->rd = ioc_swap(&c->shared, c->rd) & 0x03u;
		c->seen = 1u;
	}
	ioc_copy_out(out, mem + c->rd * (IOC_STRIDE(size) / 4u), size);
	return c->seen;
}

#endif
