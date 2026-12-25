/* evq — the event queue under a queued [[signal]] (docs/communication.md "Queued signals").
 *
 * ioc.h and xioc.h carry the LATEST value: a write nobody read yet is replaced by the next one.
 * That is right for a speed or a temperature and wrong for an event, where each one counts. This
 * ring keeps every item in order until the consumer takes it, and when it is full it drops the
 * NEW item and counts it, so a loss is a number at the consumer and never silent (REQ-EVQ-002).
 *
 * One producer thread, one consumer thread, wait-free on both sides: each field has one writer,
 * and only plain aligned 32-bit loads and stores plus barriers are used (the XIOC seams), so it
 * needs no exclusive access and is the same code on every MCU and on the host.
 *
 * A queue is `EVQ_WORDS(cap, size)` u32s of zeroed memory (comm/evq's arena): no init call, and
 * therefore no order between the two sides at boot. `cap` and `size` are the build's constants,
 * the same at every call. Layout:
 *   word 0  head   producer: where the next item goes
 *   word 1  lost   producer: items dropped so far (wraps)
 *   word 2  peak   producer: the deepest the queue has been, for sizing it
 *   word 3  tail   consumer: the next item to take
 *   then cap slots, each one u32 (`lost` as it stood when the item was queued) + the item
 *
 * head and tail count 0 .. 2*cap-1 and wrap there, so full and empty differ without a spare slot
 * and any cap works (a free-running counter would need a power of two to survive its own wrap).
 *
 * The stamp is what puts a loss in its place: the consumer learns of dropped items with the first
 * item queued after them, not while it is still taking older ones.
 */
#ifndef BLOBLY_EVQ_H
#define BLOBLY_EVQ_H

#include <stdint.h>
#include <string.h>
#include "xioc.h" /* XIOC_LD / XIOC_ST / XIOC_DMB: volatile + DMB on Arm, atomics on the host */

#define EVQ_HDR_WORDS 4u
#define EVQ_ITEM_WORDS(size) (((uint32_t)(size) + 3u) / 4u)
#define EVQ_WORDS(cap, size) (EVQ_HDR_WORDS + (cap) * (1u + EVQ_ITEM_WORDS(size)))

static inline uint32_t evq_next(uint32_t i, uint32_t cap)
{
	return (i + 1u == 2u * cap) ? 0u : i + 1u;
}

static inline volatile uint32_t *evq_slot(volatile uint32_t *q, uint32_t i, uint32_t cap, uint32_t size)
{
	return &q[EVQ_HDR_WORDS + ((i >= cap) ? i - cap : i) * (1u + EVQ_ITEM_WORDS(size))];
}

/* items waiting, as either side sees it */
static inline uint32_t evq_fill(uint32_t head, uint32_t tail, uint32_t cap)
{
	return (head >= tail) ? head - tail : head + 2u * cap - tail;
}

/* evq_drop — PRODUCER: count n items that never reached the queue. */
static inline void evq_drop(uint32_t *mem, uint32_t n)
{
	volatile uint32_t *q = mem;
	XIOC_ST(&q[1], XIOC_LD(&q[1]) + n);
}

/* an item into and out of its slot, a whole word at a time: a slot may be in memory two cores
 * share (xevq.h), where every access is one aligned word. The last word's spare bytes are 0. */
static inline void evq_copy_in(volatile uint32_t *slot, const void *item, uint32_t size)
{
	for (uint32_t at = 0; at < size; at += 4u) {
		uint32_t w = 0u;
		memcpy(&w, (const uint8_t *)item + at, (size - at < 4u) ? size - at : 4u);
		XIOC_ST(&slot[at / 4u], w);
	}
}

static inline void evq_copy_out(void *item, const volatile uint32_t *slot, uint32_t size)
{
	for (uint32_t at = 0; at < size; at += 4u) {
		uint32_t w = XIOC_LD(&slot[at / 4u]);
		memcpy((uint8_t *)item + at, &w, (size - at < 4u) ? size - at : 4u);
	}
}

/* evq_put — PRODUCER: queue one item, the consumer having taken up to `tail`; 0 when the queue is
 * full, the item then counted lost. */
static inline int evq_put(uint32_t *mem, uint32_t tail, uint32_t cap, uint32_t size, const void *item)
{
	volatile uint32_t *q = mem;
	uint32_t head = XIOC_LD(&q[0]);
	uint32_t fill = evq_fill(head, tail, cap);
	if (fill >= cap) {
		evq_drop(mem, 1u);
		return 0;
	}
	XIOC_DMB(); /* the consumer was done with this slot before the tail we just read */
	volatile uint32_t *s = evq_slot(q, head, cap, size);
	XIOC_ST(&s[0], XIOC_LD(&q[1]));
	evq_copy_in(&s[1], item, size); /* this side's until head moves */
	XIOC_DMB(); /* the whole slot is visible before the head that names it */
	XIOC_ST(&q[0], evq_next(head, cap));
	if (fill + 1u > XIOC_LD(&q[2])) {
		XIOC_ST(&q[2], fill + 1u);
	}
	return 1;
}

/* evq_push — PRODUCER: evq_put, where the tail is in the queue itself. */
static inline int evq_push(uint32_t *mem, uint32_t cap, uint32_t size, const void *item)
{
	volatile uint32_t *q = mem;
	return evq_put(mem, XIOC_LD(&q[3]), cap, size, item);
}

/* evq_pending — CONSUMER: an item is waiting. */
static inline int evq_pending(uint32_t *mem)
{
	volatile uint32_t *q = mem;
	return XIOC_LD(&q[0]) != XIOC_LD(&q[3]);
}

/* evq_look — CONSUMER: copy out the oldest item, which stays queued until the tail moves; *stamp is
 * the producer's loss count when it was queued. 0 when nothing is waiting. */
static inline int evq_look(uint32_t *mem, uint32_t tail, uint32_t cap, uint32_t size, void *item,
			   uint32_t *stamp)
{
	volatile uint32_t *q = mem;
	if (XIOC_LD(&q[0]) == tail) {
		return 0;
	}
	XIOC_DMB(); /* the slot was written before the head we just read */
	volatile uint32_t *s = evq_slot(q, tail, cap, size);
	*stamp = XIOC_LD(&s[0]);
	evq_copy_out(item, &s[1], size);
	XIOC_DMB(); /* the copy is complete before the producer may reuse the slot */
	return 1;
}

/* evq_pop — CONSUMER: take the oldest item. *lost is how many were dropped between the item taken
 * before it and this one; *seen is the consumer's own memory of the last stamp (start it at 0).
 * 0 when nothing is waiting, and then nothing is written. */
static inline int evq_pop(uint32_t *mem, uint32_t cap, uint32_t size, void *item, uint32_t *seen,
			  uint32_t *lost)
{
	volatile uint32_t *q = mem;
	uint32_t tail = XIOC_LD(&q[3]);
	uint32_t stamp;
	if (!evq_look(mem, tail, cap, size, item, &stamp)) {
		return 0;
	}
	XIOC_ST(&q[3], evq_next(tail, cap));
	*lost = stamp - *seen;
	*seen = stamp;
	return 1;
}

/* evq_lost / evq_peak — the producer's totals, for anyone to read. */
static inline uint32_t evq_lost(uint32_t *mem)
{
	volatile uint32_t *q = mem;
	return XIOC_LD(&q[1]);
}

static inline uint32_t evq_peak(uint32_t *mem)
{
	volatile uint32_t *q = mem;
	return XIOC_LD(&q[2]);
}

#endif
