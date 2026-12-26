/* bulk — the portable pool + descriptor-ring transport for payloads that must arrive
 * WHOLE (docs/bulk-transport.md). Signals are latest-value-wins and ride ioc/xioc; bulk
 * is the other species: a log window, a measurement block, an object. The payload never
 * moves through a channel — a REFERENCE does:
 *
 *   producer:  bulk_loan()    -> a free buffer index (FAILS when the pool is empty —
 *                                the producer decides drop-newest / count, REQ-BULK-002)
 *              fill           -> write the payload IN PLACE via bulk_buf()
 *              bulk_publish() -> ownership moves to the consumer (descriptor ring)
 *   consumer:  bulk_take()    -> the OLDEST published buffer index, by reference
 *              read           -> same bytes, same address — zero copies end to end
 *              bulk_release() -> the buffer returns to the pool
 *
 * Ownership rules, stated once: a producer either PUBLISHES a loaned buffer or keeps it
 * for a future fill — it never returns one to the pool itself (bulk_release writes the
 * consumer's part). Release is the consumer's half, for buffers it took.
 *
 * A pool is two parts, each written by ONE side (REQ-BULK-005): the producer's (bulk_tx_t: the
 * buffers, their lengths, the ring of published ones) and the consumer's (bulk_rx_t: the ring of
 * buffers given back). The other side only reads. So on a two-core board each part lies in the
 * memory its own core writes, and memory protection can close it to the other core; on one core
 * the two lie one after the other. The producer sets its part up; the consumer sets up its own when
 * it meets a pool set up since it last looked.
 *
 * Two SPSC rings carry buffer indices, each with exactly one writing side per field
 * (REQ-BULK-003, the xioc lesson generalized): the READY ring (producer writes head,
 * consumer writes tail) and the FREE ring (consumer writes head, producer writes tail).
 * Plain aligned volatile 32-bit stores + barriers only — no LDREX/STREX anywhere, so
 * the scheme is sound between sides whose exclusive monitors do not arbitrate (H755
 * cores, a DMA engine, two processes over mmap). On Arm the volatile access IS the
 * mechanism (single-copy atomic; the compiler may never cache a cross-side cursor in a
 * poll loop); off-Arm the seams compile to relaxed atomics. Ring capacity equals the
 * pool size: with N buffers at most N descriptors are ever in flight per ring, so a
 * slot is always consumed before it can be rewritten — bounded by construction. A cursor
 * counts 0 .. 2 * nbuf - 1, as evq.h's do.
 *
 * What the other side writes is checked before it is used (REQ-BULK-004): a core that has gone
 * wrong can put anything in the memory it writes. So no address is made from what is read there: each
 * side passes the pool's geometry (nbuf, bufsz) as it knows it from its own build, a buffer index read
 * from a ring is used only when it is below nbuf, a length only when it fits a buffer, and a ring
 * whose cursors are no state of it reads as empty. An entry refused is
 * counted by the side that refused it. A wrong index that is still a buffer of the pool is not
 * found: the content is then wrong, and no byte outside the pool is touched.
 *
 * Both parts must be memory both sides address identically and coherently (uncached
 * shared SRAM on target — same policy as xioc; MAP_SHARED memory on the host), and
 * 32-byte aligned (an underaligned byte arena is UB — align the backing storage or round the
 * base up). The doorbell and cache hooks of the
 * survey are deliberately NOT here: the ring state is the only truth, polling is the
 * P1 baseline, and a board seam can add notify later without touching this contract.
 *
 * Layout (bufsz a multiple of 32):
 *   producer's part, BULK_TX_BYTES(nbuf, bufsz): bulk_tx_t | ready ring: nbuf u32 | len: nbuf u32 |
 *                    pad to 32 | nbuf * bufsz buffers
 *   consumer's part, BULK_RX_BYTES(nbuf): bulk_rx_t | free ring: nbuf u32 | pad to 32
 */
#ifndef BLOBLY_BULK_H
#define BLOBLY_BULK_H

#include <stdint.h>
#include "evq.h" /* a ring's cursors (evq_next, evq_fill), and through it the XIOC_DMB / XIOC_LD /
                  * XIOC_ST seams: Arm = plain volatile + DMB, host = relaxed atomics + fence — one
                  * discipline, compiled + tested on both (REQ-BULK-003) */

/* The cross-side fields are volatile: on Arm the seams are plain accesses, and a non-
 * volatile cursor could be cached across a service loop's polls (codex #213). */
typedef struct __attribute__((aligned(32))) {
	volatile uint32_t epoch; /* odd: the pool stands, and which setting-up of it this is; even: none */
	volatile uint32_t nbuf;  /* buffers in the pool (= each ring's capacity), for bulk_valid */
	volatile uint32_t bufsz; /* bytes per buffer, multiple of 32, for bulk_valid */
	volatile uint32_t r_head;     /* ready ring */
	volatile uint32_t f_tail;     /* free ring */
	volatile uint32_t fresh;      /* buffers loaned for the first time: below nbuf, the next one is it */
	volatile uint32_t overflows;  /* failed loans — loss is counted, never silent (REQ-BULK-002) */
	volatile uint32_t p_rejected; /* free-ring entries that name no buffer */
} bulk_tx_t;

typedef struct __attribute__((aligned(32))) {
	volatile uint32_t seen; /* the epoch the rest of this part belongs to */
	volatile uint32_t r_tail;     /* ready ring */
	volatile uint32_t f_head;     /* free ring */
	volatile uint32_t c_rejected; /* ready-ring entries that name no buffer, or more bytes than one holds */
	volatile uint32_t past; /* an epoch this side takes nothing of (bulk_forget) */
	volatile uint32_t released; /* buffers given back since this part was set up: what has gone through */
	uint32_t pad[2];
} bulk_rx_t;

/* bulk_t — a pool, as either side holds it: where its two parts are. Tagged: V3 declares a V
 * `struct C.bulk_t` as `typedef struct bulk_t bulk_t;` */
typedef struct bulk_t {
	bulk_tx_t *tx;
	bulk_rx_t *rx;
} bulk_t;

/* the ready ring and the lengths, to the 32 B line, before the buffers */
#define BULK_TX_ARRAYS(nbuf) (((2u * 4u * (nbuf)) + 31u) & ~31u)
#define BULK_TX_BYTES(nbuf, bufsz) ((uint32_t)sizeof(bulk_tx_t) + BULK_TX_ARRAYS(nbuf) + (nbuf) * (bufsz))
#define BULK_RX_BYTES(nbuf) ((uint32_t)sizeof(bulk_rx_t) + (((4u * (nbuf)) + 31u) & ~31u))
/* both, one after the other (bulk_in) */
#define BULK_BYTES(nbuf, bufsz) (BULK_TX_BYTES(nbuf, bufsz) + BULK_RX_BYTES(nbuf))

/* bulk_parts — the pool whose parts are at these two addresses. */
static inline bulk_t bulk_parts(void *tx, void *rx)
{
	bulk_t b = {(bulk_tx_t *)tx, (bulk_rx_t *)rx};
	return b;
}

/* bulk_in — the pool in one piece of memory, BULK_BYTES of it. */
static inline bulk_t bulk_in(void *mem, uint32_t nbuf, uint32_t bufsz)
{
	return bulk_parts(mem, (uint8_t *)mem + BULK_TX_BYTES(nbuf, bufsz));
}

static inline volatile uint32_t *bulk_ready_ring(bulk_t b)
{
	return (volatile uint32_t *)(b.tx + 1);
}
static inline volatile uint32_t *bulk_len_arr(bulk_t b, uint32_t nbuf)
{
	return bulk_ready_ring(b) + nbuf;
}
static inline volatile uint32_t *bulk_free_ring(bulk_t b)
{
	return (volatile uint32_t *)(b.rx + 1);
}
/* bulk_buf — the bytes of buffer idx, an index bulk_loan or bulk_take returned. */
static inline uint8_t *bulk_buf(bulk_t b, uint32_t nbuf, uint32_t bufsz, uint32_t idx)
{
	return (uint8_t *)(b.tx + 1) + BULK_TX_ARRAYS(nbuf) + idx * bufsz;
}

/* bulk_count — entries between a ring's cursors. Cursors that are no state of the ring (evq_fill):
 * 0, so that nothing is taken from it and nothing waits on it. */
static inline uint32_t bulk_count(uint32_t head, uint32_t tail, uint32_t nbuf)
{
	uint32_t n = evq_fill(head, tail, nbuf);
	return n <= nbuf ? n : 0u;
}

/* --- setting up, and meeting the other side --- */

/* bulk_retract — PRODUCER: there is no pool here until the next bulk_init. The epoch goes on counting,
 * so no two pools set up here share one. A shared window keeps its bytes across a reset, so the core
 * that starts first calls this, or bulk_forget where it is the consumer, for each pool it shares before
 * it releases the other: then neither side takes anything from an earlier boot's. */
static inline void bulk_retract(bulk_t b)
{
	XIOC_ST(&b.tx->epoch, (XIOC_LD(&b.tx->epoch) | 1u) + 1u);
	XIOC_DMB();
}

/* bulk_init — the PRODUCER sets the pool up, its own part only: every buffer is its own to loan, and
 * nothing is published. What the consumer still has of an earlier pool here no longer counts. */
static inline void bulk_init(bulk_t b, uint32_t nbuf, uint32_t bufsz)
{
	bulk_retract(b);
	XIOC_ST(&b.tx->nbuf, nbuf);
	XIOC_ST(&b.tx->bufsz, bufsz);
	XIOC_ST(&b.tx->r_head, 0u);
	XIOC_ST(&b.tx->f_tail, 0u);
	XIOC_ST(&b.tx->fresh, 0u);
	XIOC_ST(&b.tx->overflows, 0u);
	XIOC_ST(&b.tx->p_rejected, 0u);
	XIOC_DMB();
	uint32_t e = XIOC_LD(&b.tx->epoch) + 1u;
	if (e == XIOC_LD(&b.rx->past)) {
		e += 2u; /* what the consumer's memory held when the power came on */
	}
	XIOC_ST(&b.tx->epoch, e);
	XIOC_DMB();
}

/* bulk_forget — CONSUMER, before the producer can run: whatever pool stands here now is not taken from,
 * only one set up after this. */
static inline void bulk_forget(bulk_t b)
{
	XIOC_ST(&b.rx->seen, 0u);
	XIOC_ST(&b.rx->past, XIOC_LD(&b.tx->epoch));
	XIOC_DMB();
}

/* bulk_met — the consumer's part is of the pool that stands now. Its cursors count only then. */
static inline int bulk_met(bulk_t b)
{
	uint32_t e = XIOC_LD(&b.tx->epoch);
	int met = (e & 1u) != 0u && XIOC_LD(&b.rx->seen) == e;
	XIOC_DMB(); /* the cursors read next are that pool's: pairs with bulk_attach's */
	return met;
}

/* bulk_attach — CONSUMER: 1 when a pool stands, its own part then being of that pool: set up here when
 * the producer has set the pool up since the last look. What this side held of the earlier one is
 * forgotten (bulk_release). */
static inline int bulk_attach(bulk_t b)
{
	uint32_t e = XIOC_LD(&b.tx->epoch);
	XIOC_DMB(); /* what the producer wrote before that epoch is visible: pairs with bulk_init's */
	if ((e & 1u) == 0u || e == XIOC_LD(&b.rx->past)) {
		return 0;
	}
	if (XIOC_LD(&b.rx->seen) != e) {
		XIOC_ST(&b.rx->seen, 0u); /* no pool's, while the cursors change */
		XIOC_DMB();
		XIOC_ST(&b.rx->r_tail, 0u);
		XIOC_ST(&b.rx->f_head, 0u);
		XIOC_ST(&b.rx->c_rejected, 0u);
		XIOC_ST(&b.rx->released, 0u);
		XIOC_DMB();
		XIOC_ST(&b.rx->seen, e);
	}
	return 1;
}

/* bulk_valid — CONSUMER: a pool stands, and it is of this side's geometry. One set up with another is
 * no pool of its. */
static inline int bulk_valid(bulk_t b, uint32_t nbuf, uint32_t bufsz)
{
	return bulk_attach(b) && XIOC_LD(&b.tx->nbuf) == nbuf && XIOC_LD(&b.tx->bufsz) == bufsz;
}

/* --- the producer's side --- */

/* bulk_loan — a buffer index the producer may fill: one never used yet, then the oldest given back;
 * -1 when the pool is exhausted (counted in overflows; the producer's value is dropped-newest —
 * drop-OLDEST would mean reclaiming a buffer the consumer may hold, see the survey).
 * A loaned buffer is the producer's until published; there is no un-loan (see the
 * ownership rules above). */
static inline int bulk_loan(bulk_t b, uint32_t nbuf)
{
	uint32_t i = XIOC_LD(&b.tx->fresh);
	if (i < nbuf) {
		XIOC_ST(&b.tx->fresh, i + 1u);
		return (int)i;
	}
	uint32_t t = XIOC_LD(&b.tx->f_tail);
	uint32_t n = bulk_met(b) ? bulk_count(XIOC_LD(&b.rx->f_head), t, nbuf) : 0u;
	XIOC_DMB(); /* the entry write precedes the head we just observed */
	for (; n != 0u; n--) {
		uint32_t idx = XIOC_LD(&bulk_free_ring(b)[t % nbuf]);
		t = evq_next(t, nbuf);
		XIOC_DMB(); /* the entry load completes before the tail advance is visible — without
		             * this, Arm's load->store reordering lets the far side see the slot as
		             * consumable while our read is still in flight */
		XIOC_ST(&b.tx->f_tail, t);
		if (idx < nbuf) {
			return (int)idx;
		}
		XIOC_ST(&b.tx->p_rejected, XIOC_LD(&b.tx->p_rejected) + 1u);
	}
	XIOC_ST(&b.tx->overflows, XIOC_LD(&b.tx->overflows) + 1u);
	return -1;
}

/* bulk_free — buffers a loan could have now (producer side): what a producer that was refused
 * waits for, asked without a loan so without counting another refusal. */
static inline uint32_t bulk_free(bulk_t b, uint32_t nbuf)
{
	uint32_t i = XIOC_LD(&b.tx->fresh);
	uint32_t n = bulk_met(b) ? bulk_count(XIOC_LD(&b.rx->f_head), XIOC_LD(&b.tx->f_tail), nbuf) : 0u;
	return (i < nbuf ? nbuf - i : 0u) + n;
}

/* bulk_publish — transfer a loaned+filled buffer to the consumer. The producer must not
 * touch the buffer afterwards. len rides a per-buffer cell written before the descriptor
 * (so it is in hand when the index becomes visible). */
static inline void bulk_publish(bulk_t b, uint32_t nbuf, uint32_t idx, uint32_t len)
{
	XIOC_ST(&bulk_len_arr(b, nbuf)[idx], len);
	uint32_t h = XIOC_LD(&b.tx->r_head);
	XIOC_ST(&bulk_ready_ring(b)[h % nbuf], idx);
	XIOC_DMB(); /* payload + len + entry visible before the head moves */
	XIOC_ST(&b.tx->r_head, evq_next(h, nbuf));
}

/* --- the consumer's side --- */

/* bulk_ready — published payloads waiting (consumer side; a poll cheap enough to sit in
 * a service loop — the P1 doorbell). */
static inline uint32_t bulk_ready(bulk_t b, uint32_t nbuf)
{
	return bulk_attach(b) ? bulk_count(XIOC_LD(&b.tx->r_head), XIOC_LD(&b.rx->r_tail), nbuf) : 0u;
}

/* bulk_release — return a taken buffer to the pool; it may be loaned again after this.
 * CONSUMER-side only (it writes f_head): a producer never calls this — see the
 * ownership rules at the top. One taken before the producer set the pool up again is not given back:
 * the new pool has every buffer already. The DMB below also orders every prior payload read
 * before the head move, so a re-loaning producer stays off the bytes until the
 * consumer is done with them. */
static inline void bulk_release(bulk_t b, uint32_t nbuf, uint32_t idx)
{
	uint32_t h = XIOC_LD(&b.rx->f_head);
	if (h == XIOC_LD(&b.rx->r_tail)) {
		return; /* as many given back as were taken from this pool */
	}
	XIOC_ST(&bulk_free_ring(b)[h % nbuf], idx);
	XIOC_DMB(); /* the entry (and every prior payload read) precedes the head move */
	XIOC_ST(&b.rx->f_head, evq_next(h, nbuf));
	XIOC_ST(&b.rx->released, XIOC_LD(&b.rx->released) + 1u);
}

/* bulk_take — pop the oldest published buffer: its index (payload at bulk_buf(), length
 * in *len), or -1 when nothing is pending. The consumer owns the buffer until release. An entry
 * that is refused is passed over for the next one; a buffer refused for its length goes back to
 * the pool (bulk_released tells). */
static inline int bulk_take(bulk_t b, uint32_t nbuf, uint32_t bufsz, uint32_t *len)
{
	uint32_t n = bulk_ready(b, nbuf);
	uint32_t t = XIOC_LD(&b.rx->r_tail);
	XIOC_DMB(); /* entry + len + payload precede the head we just observed */
	for (; n != 0u; n--) {
		uint32_t idx = XIOC_LD(&bulk_ready_ring(b)[t % nbuf]);
		/* one read of each: what is checked is what is returned */
		uint32_t l = idx < nbuf ? XIOC_LD(&bulk_len_arr(b, nbuf)[idx]) : 0u;
		t = evq_next(t, nbuf);
		XIOC_DMB(); /* entry/len loads complete before the tail advance is visible (the
		             * load->store reordering hole — same reasoning as bulk_loan) */
		XIOC_ST(&b.rx->r_tail, t);
		if (idx < nbuf && l <= bufsz) {
			*len = l;
			return (int)idx;
		}
		XIOC_ST(&b.rx->c_rejected, XIOC_LD(&b.rx->c_rejected) + 1u);
		if (idx < nbuf) {
			bulk_release(b, nbuf, idx);
		}
	}
	return -1;
}

/* --- to look, from either side --- */

/* bulk_published — where the producer's ring stands (consumer side): a change since the last look is
 * news, where bulk_ready alone cannot tell a new buffer from one left waiting. */
static inline uint32_t bulk_published(bulk_t b)
{
	return XIOC_LD(&b.tx->r_head);
}

/* bulk_released — how many buffers the consumer has given back since its part was set up, a count and no
 * cursor: the difference of two looks is what went through between them. A take that moved it refused a
 * length and gave that buffer back, which a waiting producer wants to know. */
static inline uint32_t bulk_released(bulk_t b)
{
	return XIOC_LD(&b.rx->released);
}

/* bulk_overflows — the producer's failed-loan count (REQ-BULK-002's observability:
 * back-pressure loss is a number, never silence). */
static inline uint32_t bulk_overflows(bulk_t b)
{
	return XIOC_LD(&b.tx->overflows);
}

/* bulk_rejected — entries refused by either side since the pool was set up: any means that the other
 * side, or whatever else writes this memory, has gone wrong. */
static inline uint32_t bulk_rejected(bulk_t b)
{
	return XIOC_LD(&b.tx->p_rejected) + (bulk_met(b) ? XIOC_LD(&b.rx->c_rejected) : 0u);
}

#endif
