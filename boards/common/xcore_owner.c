/* xcore_owner.c — the owner's half of a two-core board's shared window (xcore_map.h; the
 * H755's CM7, the S32K358's CM7_0), one implementation for every board (xcore_api.h).
 *
 * First the window the owner writes: generated owner boot calls xcore_owner_begin, xcore_ow_init
 * per channel and xcore_owner_commit before it releases the satellite; the writing thread then
 * publishes with xcore_opub_n. Then what the satellites write and the owner reads: the layout
 * handshake, the pair and wide readers, the load slots, the trace handoff. Plain stores and
 * barriers only (xioc.h), so the host tests run the first part (tools/xioc). */
#include <stdint.h>
#include "xcore.h"
#include "xioc.h"
#include "xevq.h"
#include "xcore_gen.h"

#ifndef XCORE_XW_CELLS
#define XCORE_XW_CELLS 0u /* no one-word channel in the satellite-written window */
#endif
#ifndef XCORE_OW_CELLS
#define XCORE_OW_CELLS 0u /* none in the owner-written one */
#endif

static uint32_t g_ow_nonce; /* this owner boot's nonce */
static uint32_t g_ow_seed;  /* this owner boot's xioc_n sequence seed */
static uint32_t g_busy_seen[8]; /* each busy slot's publish count at the last load window */
static uint8_t g_busy_live[8];  /* it moved in that window: the core is reporting */

_Static_assert(XIOC_N_BYTES(XCORE_LIFE_CMD_WORDS) == XCORE_LIFE_CMD_BYTES, "lifecycle command channel size");
_Static_assert(XIOC_N_BYTES(XCORE_LIFE_ACK_WORDS) == XCORE_LIFE_ACK_STRIDE, "lifecycle ack channel size");

static xioc_n_t *life_cmd(void) {
	return (xioc_n_t *)(uintptr_t)XCORE_OW_LIFE_ADDR;
}

/* retract the gate, then take a new odd nonce (retained cell) and derive the sequence seed */
void xcore_owner_begin(void) {
	volatile uint32_t *ack = (volatile uint32_t *)(uintptr_t)XCORE_OW_ACK_ADDR;
	volatile uint32_t *nonce = (volatile uint32_t *)(uintptr_t)XCORE_OW_NONCE_ADDR;
	xcore_clk_retract(); /* no release of an earlier boot stands */
	XIOC_ST(ack, 0u);
	XIOC_DMB();
	g_ow_nonce = (XIOC_LD(nonce) + 2u) | 1u;
	XIOC_ST(nonce, g_ow_nonce);
	g_ow_seed = (g_ow_nonce * 2654435761u) | 1u;
	/* the lifecycle command channel is every satellite owner's: a command retained from an earlier
	 * boot must not read in this one */
	xioc_n_init(life_cmd(), XCORE_LIFE_CMD_WORDS, g_ow_seed);
	/* no satellite has reported its load in this boot yet: what its slot kept is where its count
	 * starts, not a report */
	for (uint32_t c = 0; c < 8u; c++) {
		g_busy_seen[c] = XIOC_LD((volatile uint32_t *)(uintptr_t)XCORE_BUSY_ADDR + c) >> 16;
		g_busy_live[c] = 0u;
	}
}

/* once per load window (trace_hooks.c core_load_tick, the owner's comm thread): a core is reporting
 * while its publish count moved since the last window */
void xcore_busy_watch(void) {
	for (uint32_t c = 0; c < 8u; c++) {
		uint32_t n = XIOC_LD((volatile uint32_t *)(uintptr_t)XCORE_BUSY_ADDR + c) >> 16;
		g_busy_live[c] = n != 0u && n != g_busy_seen[c];
		g_busy_seen[c] = n;
	}
}

/* a satellite core's total busy share (basis points, 0.01 %), -1 = not reported, or not since the last window */
int xcore_busy_get(int core) {
	if (core < 0 || core >= 8 || !g_busy_live[core])
		return -1;
	uint32_t bp = XIOC_LD((volatile uint32_t *)(uintptr_t)XCORE_BUSY_ADDR + core) & 0xFFFFu;
	return bp == 0xFFFFu ? -1 : (int)bp;
}

const volatile uint32_t *xcore_alive_word(void) {
	return (const volatile uint32_t *)(uintptr_t)XCORE_ALIVE_ADDR;
}

void xcore_ow_init(uint32_t off, uint32_t words) {
	xioc_win_init((uintptr_t)XCORE_OW_CH_ADDR, XCORE_OW_CELLS, off, words, g_ow_seed);
}

/* open the gate for this build and this boot, after every channel is initialised */
void xcore_owner_commit(void) {
	XIOC_DMB();
	XIOC_ST((volatile uint32_t *)(uintptr_t)XCORE_OW_ACK_ADDR, xcore_ow_ack(g_ow_nonce ^ XCORE_LAYOUT_ID));
	XIOC_DMB();
}

void xcore_opub_n(uint32_t off, uint32_t words, const uint32_t *src) {
	xioc_win_write((uintptr_t)XCORE_OW_CH_ADDR, XCORE_OW_CELLS, off, words, src);
}

/* --- event queues (xevq.h; gen/xcore_gen.h XCORE_OQ_* owner -> satellite, XCORE_UQ_* up): offsets
 * of the ring in its sender's window and of the end in its reader's. The offsets, the depth and the
 * event's size are the generated code's. --- */
/* an empty queue to the satellite, between xcore_owner_begin and xcore_owner_commit */
void xcore_oq_init(uint32_t ring) {
	xevq_init(XEVQ_AT(XCORE_OW_CH_ADDR, ring), g_ow_seed);
}

int xcore_oq_push(uint32_t ring, uint32_t end, uint32_t cap, uint32_t size, const void *item) {
	return xevq_push(XEVQ_AT(XCORE_OW_CH_ADDR, ring), XEVQ_AT(XCORE_XW_ADDR, end), cap, size, item);
}

int xcore_oq_room(uint32_t ring, uint32_t end, uint32_t cap) {
	return xevq_room(XEVQ_AT(XCORE_OW_CH_ADDR, ring), XEVQ_AT(XCORE_XW_ADDR, end), cap);
}

/* n events that never reached the queue */
void xcore_oq_drop(uint32_t ring, uint32_t n) {
	evq_drop(XEVQ_AT(XCORE_OW_CH_ADDR, ring), n);
}

/* a queue from the satellite: nothing is waiting while its image has not acknowledged this build */
int xcore_uq_pending(uint32_t ring, uint32_t end, uint32_t cap) {
	return xcore_layout_ok() && xevq_pending(XEVQ_AT(XCORE_XW_ADDR, ring), XEVQ_AT(XCORE_OW_CH_ADDR, end), cap);
}

int xcore_uq_pop(uint32_t ring, uint32_t end, uint32_t cap, uint32_t size, void *item, uint32_t *lost) {
	return xcore_layout_ok() && xevq_pop(XEVQ_AT(XCORE_XW_ADDR, ring), XEVQ_AT(XCORE_OW_CH_ADDR, end), cap, size, item, lost);
}

/* this boot's identity: the nonce xcore_owner_begin took, the lifecycle's boot (REQ-ECU-016) */
uint32_t xcore_owner_nonce(void) {
	return g_ow_nonce;
}

/* the ECU manager's command to every satellite core (ecu.Command.lanes) */
void xcore_life_pub(const uint32_t *lanes) {
	xioc_n_write(life_cmd(), XCORE_LIFE_CMD_WORDS, lanes);
}

/* satellite core `core`'s acknowledgement: st = {rd_seq, lanes[XCORE_LIFE_ACK_WORDS]}, the
 * caller's; 1 = the lanes hold an acknowledgement newer than the last read. One written in an
 * earlier boot names that boot, which the manager ignores (ecu.Coordinator.ack). */
int xcore_life_ack_read(int core, uint32_t *st) {
	if (core < 1 || core >= (int)XCORE_LIFE_CORES)
		return 0;
	xioc_n_t *ch = (xioc_n_t *)(uintptr_t)(XCORE_LIFE_ACK_ADDR + (uint32_t)(core - 1) * XCORE_LIFE_ACK_STRIDE);
	return xioc_n_read(ch, &st[0], &st[1], XCORE_LIFE_ACK_WORDS);
}

/* --- the satellite -> owner half: the layout handshake, the pair and wide readers, the load
 * slots and the two-core trace handoff. Fixed cells of xcore_map.h, read and written by the owner's
 * comm thread. --- */

#define XCORE_POOL ((xioc_t *)XCORE_IOC_ADDR)

static uint32_t g_layout_req; /* this owner boot's layout request nonce (the REQ cell is the owner's) */

/* xcore_layout_request — the owner's last step before it releases the satellite (the board's or
 * the image's xcore_clocks_ready calls it). The owner NEVER touches the wide window: channel init
 * is exclusively the WRITER's (satellite) job, and the layout handshake is the owner's barrier.
 * The handshake is two SPSC cells (xcore_map.h): the owner bumps its RETAINED req nonce here — one
 * writer, this core — which instantly stales every previous acknowledgement; a live same-build
 * satellite re-acks within about one service tick, a stale or stopped one never does. */
void xcore_layout_request(void) {
	g_layout_req = (*(volatile uint32_t *)XCORE_LAYOUT_REQ_ADDR + 1u) | 1u;
	*(volatile uint32_t *)XCORE_LAYOUT_REQ_ADDR = g_layout_req;
	XCORE_DSB();
}

/* a satellite core's per-mille scheduler load from its slot, for the CpuLoad frame's per-core
 * byte (the weak 0 of weak_irq.c is a single-core image's). The window keeps its contents across a
 * reset, so the slot counts once the satellite has taken this boot's release, which it does with its
 * slots at 0: one that is absent or never starts reads 0 and not its last boot's load. */
uint16_t xcore_load_get(int core) {
	if (core < 0 || core >= 8 || xcore_clk_released_id() == 0u) {
		return 0u;
	}
	XIOC_DMB();
	return ((volatile uint16_t *)XCORE_LOAD_ADDR)[core];
}

/* xcore_layout_ok — the cross-image layout handshake: the satellite publishes the generated
 * XCORE_LAYOUT_ID (a hash of the whole slot/offset map) after initializing its channels; the
 * owner polls nothing until the ids MATCH. A stale satellite image — any renumbered pair slot,
 * moved wide offset, or resized channel — presents the wrong id and every remote signal reads as
 * never-fresh, instead of slot cross-talk transmitting signal A's data as signal B. The ack is
 * req ^ id with 0 remapped (xcore_ow_ack): a (req, id) pair XORing to exactly 0 would equal the
 * retraction and read an absent satellite as acked. */
int xcore_layout_ok(void) {
	if (*(volatile uint32_t *)XCORE_LAYOUT_ACK_ADDR != xcore_ow_ack(g_layout_req ^ XCORE_LAYOUT_ID)) {
		return 0; /* not acked for THIS owner boot + THIS build's layout */
	}
	/* acquire: pairs with the satellite's release barrier in xcore_layout_publish — without this
	 * the channel loads that follow a match could be satisfied ahead of the flag read and observe
	 * pre-init state */
	XIOC_DMB();
	return 1;
}

/* xcore_poll — the owner-side reader of a pair slot (comm loop tx and/or the owner FB read path):
 * 1 if slot i has a value newer than the last poll (out params always hold the best-known value).
 * Reader state per slot is ONE static here, so a given slot must have a SINGLE owner reader
 * thread — loom2v's build_model rejects a second owner reader. */
int xcore_poll(int i, uint32_t *a, uint32_t *b) {
	static xioc_rd_t rd[XCORE_IOC_N];
	if (i < 0 || i >= XCORE_IOC_N)
		return 0;
	int fresh = xioc_read(&XCORE_POOL[i], &rd[i]);
	*a = rd[i].a;
	*b = rd[i].b;
	return fresh;
}

/* xcore_poll_n — the reader of a satellite's channel, one word or a ring (xioc.h): rd_seq/dst are the CALLER's per-signal state
 * (the generated comm loop declares one seq + lane buffer per wide signal), so this stays
 * stateless — any number of channels, no static table to size. `words` is the READER's
 * build-time lane count: a channel whose shared geometry disagrees (a stale satellite image after
 * a partial reflash) reads as never-fresh instead of overrunning the lane buffer. 1 = dst now
 * holds the newest complete value; on 0 dst is untouched (last-good retention). */
int xcore_poll_n(uint32_t off, uint32_t words, uint32_t *rd_seq, uint32_t *dst) {
	return xioc_win_read((uintptr_t)XCORE_XW_ADDR, XCORE_XW_CELLS, off, words, rd_seq, dst);
}

/* dtrace: the owner's half of the two-core trace handoff (xcore_map.h): the request {req_seq, op} is
 * the owner's, the answer {ack_seq, count, svc_us} and the snapshot buffer the satellite's.
 *
 * The exchange doubles as the cross-core clock measurement (REQ-TRACE-011). Where each core
 * timestamps its records from its own free-running origin, a dump of both is uncomparable until
 * that difference is known. The owner brackets the round trip (t1 = request released, t3 = ack
 * observed) around the satellite's own stamp (t2, written just before it acks) and solves it the
 * way any round-trip clock sync does: t2 sits somewhere in [t1, t3], so the midpoint is the best
 * estimate and half the round trip bounds the error. Re-measured on every snapshot, so a
 * satellite that reset cannot be drawn against a stale offset. */
unsigned long trace_now_us(void);

#define TRC_REQ ((volatile uint32_t *)XCORE_TRC_REQ_ADDR)
#define TRC_ANS ((volatile const uint32_t *)XCORE_TRC_ANS_ADDR)

static uint32_t g_trc_t1;  /* our clock when we released the request */
static uint32_t g_trc_t3;  /* our clock when we first observed the ack */
static int g_trc_have_t3;  /* a round trip completed since the last request */

void xcore_trace_req(uint32_t op) {
	TRC_REQ[1] = op;
	g_trc_have_t3 = 0; /* this request's round trip has not closed yet */
	/* Sample as late as possible before releasing: time spent here is time the bound must cover. */
	g_trc_t1 = (uint32_t)trace_now_us();
	XIOC_DMB();
	TRC_REQ[0] = TRC_REQ[0] + 1u; /* req_seq++ releases the request */
}

int xcore_trace_ready(void) {
	if (TRC_ANS[0] != TRC_REQ[0])
		return 0; /* ack has not caught up */
	/* Stamp t3 on the polling pass that FIRST sees the ack — a later pass would charge our own
	 * poll interval to the satellite and inflate the bound. */
	if (!g_trc_have_t3) {
		g_trc_t3 = (uint32_t)trace_now_us();
		g_trc_have_t3 = 1;
	}
	return 1;
}

/* xcore_trace_offset — the satellite's clock minus ours, in µs, from the round trip that just
 * closed; *bound_us is half that round trip, the residual uncertainty the host should show
 * rather than round away. Returns 0 when no exchange has completed, so the caller emits no
 * correlation at all instead of claiming a 0 skew it never measured.
 *
 * All three stamps come from one clock each, so the u32 subtractions are modular and stay
 * correct across the ~71-minute wrap as long as the true offset fits in an int32 (~35 min) —
 * far beyond any plausible core-release delay. */
int xcore_trace_offset(int32_t *off_us, uint32_t *bound_us) {
	if (!g_trc_have_t3)
		return 0;
	uint32_t rtt = g_trc_t3 - g_trc_t1;
	uint32_t mid = g_trc_t1 + rtt / 2u; /* our clock at the satellite's best-estimate stamp */
	uint32_t raw = TRC_ANS[2] - mid; /* modular u32 difference */
	/* The u32 us clocks wrap every ~71.6 min, so a satellite restart can alias ANY modular
	 * difference back into range — a wide guard band still admits e.g. a 60-min restart aliasing
	 * to +11.6 min. Accept only offsets inside the PLAUSIBLE release-skew window (bench measured
	 * ~50 ms; 60 s is generous), which shrinks the alias exposure to restarts landing within
	 * +/-60 s of a 71.6-min multiple. The residual alias is unfixable with 32-bit stamps — a
	 * 64-bit svc stamp is the real close-out. Out-of-window = refuse: the host shows "not
	 * measured" rather than a confident lie. */
	if (raw > 60000000u && raw < 0xFFFFFFFFu - 60000000u) { /* |offset| > 60 s */
		return 0;
	}
	*off_us = (int32_t)raw;
	*bound_us = rtt / 2u;
	return 1;
}

uint32_t xcore_trace_count(void) {
	uint32_t n = TRC_ANS[1];
	return n > XCORE_TRC_MAX_REC ? XCORE_TRC_MAX_REC : n;
}

unsigned char *xcore_trace_buf(void) {
	return (unsigned char *)XCORE_TRC_BUF_ADDR;
}

/* where the shared [[bulk]] pools lie: an offset the generator gave a pool's part, in the half of the
 * core that writes it. Both images have the two; a host test that compiles both has them once. */
#ifndef XCORE_BULK_PLACES
#define XCORE_BULK_PLACES
void *xcore_bulk_own(uint32_t off) {
	return (void *)(uintptr_t)(XCORE_BULK_OWN_ADDR + off);
}

void *xcore_bulk_sat(uint32_t off) {
	return (void *)(uintptr_t)(XCORE_BULK_SAT_ADDR + off);
}
#endif
