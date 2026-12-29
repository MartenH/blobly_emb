/* xevq — the event queue (evq.h) between two cores (docs/xcore.md "Event queues").
 *
 * The ring, its order and its loss count are evq.h's. What differs is where the consumer's tail is:
 * each shared window has one writing core, so the queue is two pieces, one in each window:
 *
 *   the ring, in the PRODUCER's window: EVQ_WORDS(cap, size) words as in evq.h, word 3 not the
 *   tail but `boot`: this boot of the producer (xcore's seeds: never 0, new at each boot), 0 while
 *   the ring is being made
 *
 *   the end, in the CONSUMER's window, XEVQ_END_WORDS words:
 *   word 0  boot  the producer's boot the other two belong to
 *   word 1  tail  the next item to take
 *   word 2  seen  the loss stamp of the last item taken
 *   word 3  taking  the producer's boot while the consumer takes at once (xevq_taking), else 0; read by
 *   xevq_room alone
 *
 * `boot` is what lets either core restart without the other. Producer restarted: it makes an empty
 * ring under a new boot, and an end naming another boot counts as tail 0 on both sides, so an old
 * tail is never held against a new head. An item copied out while that happens is not taken: the
 * consumer asks for the boot again after the copy. Consumer restarted, or not yet started: the end
 * stands in shared memory, so it goes on where it was and the events sent meanwhile wait for it, up
 * to the queue's depth. No step of either side waits for the other.
 *
 * Whether the producer's image is of this build at all is the window's gate (xcore_owner.c,
 * xcore_sat.c), asked before the ring is read. A core that has gone wrong can put anything into either
 * piece: `cap` and `size` are each side's own, from its build, and a position is used only where evq.h
 * finds it one of the queue, and put right where it does not. What an item holds is the reader's to judge. */
#ifndef BLOBLY_XEVQ_H
#define BLOBLY_XEVQ_H

#include "evq.h"

#define XEVQ_END_WORDS 4u
/* a piece of a queue, by its byte offset in a window */
#define XEVQ_AT(base, off) ((uint32_t *)((uintptr_t)(base) + (off)))

/* xevq_init — PRODUCER, at boot: an empty ring under this boot. */
static inline void xevq_init(uint32_t *ring, uint32_t boot)
{
	volatile uint32_t *q = ring;
	XIOC_ST(&q[3], 0u);
	XIOC_DMB(); /* the consumer sees the ring leave before anything in it changes */
	XIOC_ST(&q[0], 0u);
	XIOC_ST(&q[1], 0u);
	XIOC_ST(&q[2], 0u);
	XIOC_DMB();
	XIOC_ST(&q[3], boot);
}

/* the tail as far as this boot of the producer goes: 0 until the consumer has met it */
static inline uint32_t xevq_tail(uint32_t *end, uint32_t boot)
{
	volatile uint32_t *e = end;
	if (XIOC_LD(&e[0]) != boot) {
		return 0u;
	}
	XIOC_DMB(); /* the tail was written before the boot that names it */
	return XIOC_LD(&e[1]);
}

/* xevq_push — PRODUCER: queue one item; 0 when the queue is full, the item then counted lost. */
static inline int xevq_push(uint32_t *ring, uint32_t *end, uint32_t cap, uint32_t size, const void *item)
{
	volatile uint32_t *q = ring;
	return evq_put(ring, xevq_tail(end, XIOC_LD(&q[3])), cap, size, item);
}

/* xevq_taking — CONSUMER: whether it passes on at once what is queued from here on. For a producer that
 * builds an item only when it will be used now (xevq_room). Named by the producer's boot, so one said
 * to an earlier boot of it is no answer to this one. */
static inline void xevq_taking(uint32_t *ring, uint32_t *end, int on)
{
	volatile uint32_t *q = ring;
	volatile uint32_t *e = end;
	XIOC_ST(&e[3], on ? XIOC_LD(&q[3]) : 0u);
}

/* xevq_room — PRODUCER: the consumer is taking, and an item pushed now is queued. For a sender that
 * asks before it builds the item, as it asks a controller. */
static inline int xevq_room(uint32_t *ring, uint32_t *end, uint32_t cap)
{
	volatile uint32_t *q = ring;
	volatile uint32_t *e = end;
	uint32_t boot = XIOC_LD(&q[3]);
	uint32_t tail = xevq_tail(end, boot);
	return XIOC_LD(&e[3]) == boot && evq_fill(evq_head(ring, tail, cap), tail, cap) < cap;
}

/* xevq_pending — CONSUMER: xevq_pop has something to do, nearly always an item to take. */
static inline int xevq_pending(uint32_t *ring, uint32_t *end, uint32_t cap)
{
	volatile uint32_t *q = ring;
	uint32_t boot = XIOC_LD(&q[3]);
	if (boot == 0u) {
		return 0;
	}
	XIOC_DMB();
	return evq_due(XIOC_LD(&q[0]), xevq_tail(end, boot), cap);
}

/* xevq_pop — CONSUMER: take the oldest item. *lost is how many were dropped between the item taken
 * before it and this one. 0 when there is none, and then what `item` holds is not one. */
static inline int xevq_pop(uint32_t *ring, uint32_t *end, uint32_t cap, uint32_t size, void *item,
			   uint32_t *lost)
{
	volatile uint32_t *q = ring;
	volatile uint32_t *e = end;
	uint32_t boot = XIOC_LD(&q[3]);
	if (boot == 0u) {
		return 0;
	}
	XIOC_DMB();
	if (XIOC_LD(&e[0]) != boot) { /* a ring this end has not met: from its first item */
		XIOC_ST(&e[1], 0u);
		XIOC_ST(&e[2], 0u);
		XIOC_DMB();
		XIOC_ST(&e[0], boot);
	}
	uint32_t tail = XIOC_LD(&e[1]);
	uint32_t head = XIOC_LD(&q[0]);
	uint32_t stamp;
	if (evq_astray(head, tail, cap)) {
		XIOC_ST(&e[2], XIOC_LD(&e[2]) - 1u); /* the next item's *lost is one more */
		XIOC_ST(&e[1], head);
		return 0;
	}
	if (!evq_look(ring, tail, cap, size, item, &stamp)) {
		return 0;
	}
	if (XIOC_LD(&q[3]) != boot) {
		return 0; /* the producer restarted under the copy */
	}
	*lost = stamp - XIOC_LD(&e[2]);
	XIOC_ST(&e[2], stamp);
	XIOC_ST(&e[1], evq_next(tail, cap));
	return 1;
}

#endif
