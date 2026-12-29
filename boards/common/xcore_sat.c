/* xcore_sat.c — a satellite's half of a two-core board's shared window (xcore_map.h; the
 * H755's CM4, the S32K358's CM7_2), one implementation for every board (xcore_api.h).
 *
 * First the window the owner writes, which this core reads. The reader state is the caller's:
 * st[0] the owner nonce it was filled under, st[1] the channel read sequence, st[2..] the
 * last-good lanes. Then what this core writes: the boot handshake, the pair pool and the wide
 * channels, the layout acknowledgement, its load slot, the trace handoff. Plain loads, stores
 * and barriers only (xioc.h), so the host tests run the first part (tools/xioc). */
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

static void down_reset(uint32_t words, uint32_t *st) {
	st[1] = 0u;
	for (uint32_t i = 0; i < words; i++) {
		st[2u + i] = 0u;
	}
}

/* read the owner-written channel at `off` of the window at `base` (`cells` word cells) behind the
 * window's gate. 1 = the lanes hold a value the owner
 * published in its current boot; 0 = default, lanes zero */
static int gated_read(uintptr_t base, uint32_t cells, uint32_t off, uint32_t words, uint32_t *st) {
	uint32_t ack = XIOC_LD((volatile uint32_t *)(uintptr_t)XCORE_OW_ACK_ADDR);
	uint32_t nonce = XIOC_LD((volatile uint32_t *)(uintptr_t)XCORE_OW_NONCE_ADDR);
	/* gate closed: retracted, a different build, or a torn view of an owner re-init */
	if (ack == 0u || ack != xcore_ow_ack(nonce ^ XCORE_LAYOUT_ID)) {
		st[0] = 0u;
		down_reset(words, st);
		return 0;
	}
	XIOC_DMB();
	/* a new owner boot starts from the default, never the previous boot's value */
	if (st[0] != nonce) {
		st[0] = nonce;
		down_reset(words, st);
	}
	(void)xioc_win_read(base, cells, off, words, &st[1], &st[2]);
	/* the gate again, after the read — fresh or not: an owner re-init that began meanwhile (it
	 * retracts the ack first) must leave neither a new copy nor the kept value standing under the
	 * old nonce */
	XIOC_DMB();
	if (XIOC_LD((volatile uint32_t *)(uintptr_t)XCORE_OW_ACK_ADDR) != ack ||
	    XIOC_LD((volatile uint32_t *)(uintptr_t)XCORE_OW_NONCE_ADDR) != nonce) {
		st[0] = 0u;
		down_reset(words, st);
		return 0;
	}
	return st[1] != 0u;
}

/* 1 = the lanes hold a value the owner published in its current boot; 0 = default, lanes zero */
int xcore_down_read(uint32_t off, uint32_t words, uint32_t *st) {
	return gated_read((uintptr_t)XCORE_OW_CH_ADDR, XCORE_OW_CELLS, off, words, st);
}

/* the owner's window stands, made by this build: not retracted, not another layout's */
static int ow_gate_open(void) {
	uint32_t ack = XIOC_LD((volatile uint32_t *)(uintptr_t)XCORE_OW_ACK_ADDR);
	uint32_t nonce = XIOC_LD((volatile uint32_t *)(uintptr_t)XCORE_OW_NONCE_ADDR);
	XIOC_DMB();
	return ack != 0u && ack == xcore_ow_ack(nonce ^ XCORE_LAYOUT_ID);
}

static uint32_t g_sat_boot; /* the owner nonce this satellite was released under */

/* the identity this satellite takes part in the lifecycle under: the one its clocks-ready release
 * carried (xcore_clk_released_id), and only while the owner window's gate is open for that boot — 0
 * otherwise, which no command carries (a release not taken or cleared by a later owner boot, a
 * different build, a torn view of an owner re-init). Called once, right after xcore_clk_take. */
uint32_t xcore_sat_boot(void) {
	volatile uint32_t *ackp = (volatile uint32_t *)(uintptr_t)XCORE_OW_ACK_ADDR;
	volatile uint32_t *noncep = (volatile uint32_t *)(uintptr_t)XCORE_OW_NONCE_ADDR;
	uint32_t id = xcore_clk_released_id();
	uint32_t ack = XIOC_LD(ackp);
	uint32_t nonce = XIOC_LD(noncep);
	XIOC_DMB();
	int open = id != 0u && nonce == id && ack != 0u && ack == xcore_ow_ack(id ^ XCORE_LAYOUT_ID) &&
	           XIOC_LD(ackp) == ack && XIOC_LD(noncep) == nonce && xcore_clk_released_id() == id;
	g_sat_boot = open ? id : 0u;
	return g_sat_boot;
}

/* the ECU manager's command: st = {owner nonce, rd_seq, lanes[XCORE_LIFE_CMD_WORDS]}, the
 * caller's; as xcore_down_read */
int xcore_life_cmd_read(uint32_t *st) {
	return gated_read((uintptr_t)XCORE_OW_LIFE_ADDR, 0u, 0u, XCORE_LIFE_CMD_WORDS, st);
}

static xioc_n_t *life_ack(int core) {
	return (xioc_n_t *)(uintptr_t)(XCORE_LIFE_ACK_ADDR + (uint32_t)(core - 1) * XCORE_LIFE_ACK_STRIDE);
}

/* this core's acknowledgement cell, initialised once per boot before the first acknowledgement; core
 * 0 is the owner's and has none. Its sequence CONTINUES from the retained cell's: the owner's reader
 * keeps the last sequence it read across a restart of this core alone, and an acknowledgement
 * numbered like one it has already read would never be seen (after a power-on the cell holds
 * garbage, as good a start as any). */
void xcore_life_ack_init(int core) {
	if (core < 1 || core >= (int)XCORE_LIFE_CORES)
		return;
	xioc_n_t *c = life_ack(core);
	xioc_n_init(c, XCORE_LIFE_ACK_WORDS, c->wseq);
}

/* this core's acknowledgement (ecu.Ack.lanes) — one writer per cell, this core */
void xcore_life_ack_pub(int core, const uint32_t *lanes) {
	if (core < 1 || core >= (int)XCORE_LIFE_CORES)
		return;
	xioc_n_write(life_ack(core), XCORE_LIFE_ACK_WORDS, lanes);
}

/* this core's total busy share (basis points, 0.01 %; -1 = not measurable) into its XCORE_BUSY_ADDR slot with
 * the next publish count, which the owner reads (xcore_owner.c) — one writer per slot, this core */
void xcore_busy_pub(int core, int bp) {
	static uint32_t n;
	if (core < 0 || core >= 8)
		return;
	n++;
	if ((n & 0xFFFFu) == 0u)
		n++; /* 0 is never a count */
	uint32_t v = (bp < 0 ? 0xFFFFu : (uint32_t)bp & 0xFFFFu) | (n << 16);
	XIOC_ST((volatile uint32_t *)(uintptr_t)XCORE_BUSY_ADDR + core, v);
}

/* --- the satellite -> owner half: the boot handshake, the pair pool and the wide channels this
 * core writes, the layout acknowledgement, its load slot and the two-core trace handoff. --- */

/* Park until the owner signals clocks-ready (xcore_map.h), and note its release as taken: one left in the
 * window across a reset can never start this core again. On the H755 the kernel's SysTick is configured
 * against the final HCLK, so starting before the owner's PLL switch would make the tick wrong. */
void xcore_wait_clocks(void) {
	/* this core's load slots, before the owner takes them for this boot's (xcore_load_get) */
	for (int c = 0; c < 8; c++) {
		((volatile uint16_t *)XCORE_LOAD_ADDR)[c] = 0u;
	}
	XCORE_DSB();
	xcore_clk_take();
}

/* The pair pool lives at a fixed address of the window (xcore_map.h), in neither image's bss. The
 * channel is xioc (xioc.h), plain-store seq-stamped slots: the satellite writes, the owner reads.
 * The generated wrappers publish through xcore_pub with slots from gen/xcore_gen.h. */
#define XCORE_POOL ((xioc_t *)XCORE_IOC_ADDR)

void xcore_ioc_init(void) {
	for (int i = 0; i < XCORE_IOC_N; i++) {
		xioc_init(&XCORE_POOL[i]);
	}
}

void xcore_pub(int i, uint32_t a, uint32_t b) {
	if (i >= 0 && i < XCORE_IOC_N) {
		xioc_write(&XCORE_POOL[i], a, b);
	}
}

/* Every signal but a {u32, u32} pair rides the XCORE_XW window: one of a single lane as a word
 * cell, a wider one as a ring of its width (xioc.h). Per-signal offsets are generated (gen/xcore_gen.h
 * XCORE_XW_<SIG>_OFF) and the generated boot inits each channel this image writes. */
static uint32_t g_boot_seed; /* set by xcore_layout_retract, boot's first act */

void xcore_xw_init(uint32_t off, uint32_t words) {
	/* the sequence space is seeded per BOOT from the retained epoch (xcore_layout_retract, which
	 * boot runs first): a reader preempted across this core's restart can never meet a colliding
	 * sequence number from the new boot */
	xioc_win_init((uintptr_t)XCORE_XW_ADDR, XCORE_XW_CELLS, off, words, g_boot_seed);
}

void xcore_pub_n(uint32_t off, uint32_t words, const uint32_t *src) {
	xioc_win_write((uintptr_t)XCORE_XW_ADDR, XCORE_XW_CELLS, off, words, src);
}

/* --- event queues (xevq.h; gen/xcore_gen.h XCORE_UQ_* satellite -> owner, XCORE_OQ_* down):
 * offsets of the ring in its sender's window and of the end in its reader's --- */
/* an empty queue to the owner, after xcore_layout_retract and before xcore_layout_publish */
void xcore_uq_init(uint32_t ring) {
	xevq_init(XEVQ_AT(XCORE_XW_ADDR, ring), g_boot_seed);
}

int xcore_uq_push(uint32_t ring, uint32_t end, uint32_t cap, uint32_t size, const void *item) {
	return xevq_push(XEVQ_AT(XCORE_XW_ADDR, ring), XEVQ_AT(XCORE_OW_CH_ADDR, end), cap, size, item);
}

/* n events that never reached the queue */
void xcore_uq_drop(uint32_t ring, uint32_t n) {
	evq_drop(XEVQ_AT(XCORE_XW_ADDR, ring), n);
}

/* a queue from the owner: nothing is waiting while the owner's window is not open for this build */
int xcore_oq_pending(uint32_t ring, uint32_t end, uint32_t cap) {
	return ow_gate_open() && xevq_pending(XEVQ_AT(XCORE_OW_CH_ADDR, ring), XEVQ_AT(XCORE_XW_ADDR, end), cap);
}

/* whether this core passes on at once what the owner queues from here on (xcore_oq_room's answer) */
void xcore_oq_taking(uint32_t ring, uint32_t end, int on) {
	xevq_taking(XEVQ_AT(XCORE_OW_CH_ADDR, ring), XEVQ_AT(XCORE_XW_ADDR, end), on && ow_gate_open());
}

int xcore_oq_pop(uint32_t ring, uint32_t end, uint32_t cap, uint32_t size, void *item, uint32_t *lost) {
	return ow_gate_open() && xevq_pop(XEVQ_AT(XCORE_OW_CH_ADDR, ring), XEVQ_AT(XCORE_XW_ADDR, end), cap, size, item, lost);
}

/* xcore_layout_retract — the satellite's FIRST act at boot, before any channel init: on a
 * satellite-only restart beside a live owner, the retained (same-build) id would otherwise keep
 * polling open while init clears slots and restarts wseq under the reader — an ABA window.
 * Retract, init, then publish. The owner's per-signal read state may skip exactly one
 * post-restart publish (rd_seq == 1 collision); latest-value semantics self-heal at the
 * producer's next cadence. */
void xcore_layout_retract(void) {
	/* this core's HALF of the two-cell handshake: zero the ACK (one writer — the owner's REQ cell
	 * is never the satellite's to touch) so polling stops before any channel re-init */
	*(volatile uint32_t *)XCORE_LAYOUT_ACK_ADDR = 0u;
	/* a restart-UNIQUE epoch: the window retains the counter across resets, so ++ gives every boot
	 * a distinct value (cold-boot garbage is as good as random), where a clock that restarts at 0
	 * each boot could repeat. Knuth-mixed so consecutive epochs land far apart in the sequence
	 * space; |1 avoids the 0 sentinel. */
	uint32_t e = *(volatile uint32_t *)XCORE_EPOCH_ADDR + 1u;
	*(volatile uint32_t *)XCORE_EPOCH_ADDR = e;
	g_boot_seed = (e * 2654435761u) | 1u;
	XIOC_DMB();
}

/* xcore_layout_publish — the satellite's half of the layout handshake: after every channel this
 * image writes is initialized, publish the generated layout id; the owner refuses all remote
 * signals until it matches (stale-image protection). */
void xcore_layout_publish(void) {
	/* in the image's symbols, for scripts/check_fence.sh: this number is no address */
	__asm__(".global xcore_layout_id\n.set xcore_layout_id, %c0" : : "i"(XCORE_LAYOUT_ID));
	XIOC_DMB(); /* channel inits land before the ack */
	/* ack = the owner's CURRENT req nonce bound to THIS build's layout id: a new owner boot (new
	 * req) is re-acked on the next tick; a stale-build satellite acks a value the owner never
	 * accepts. One reader of req, one writer of ack; never the retraction's 0 (xcore_ow_ack). */
	uint32_t req = *(volatile uint32_t *)XCORE_LAYOUT_REQ_ADDR;
	*(volatile uint32_t *)XCORE_LAYOUT_ACK_ADDR = xcore_ow_ack(req ^ XCORE_LAYOUT_ID);
	XIOC_DMB();
}

/* this core's per-mille scheduler load into its slot, once per tick (the generated satellite
 * loop); the owner's comm thread reads it into the CpuLoad frame, so the frame reports every
 * core (the weak no-op of weak_irq.c is a single-core image's) */
void xcore_load_pub(int core, uint16_t pm) {
	if (core >= 0 && core < 8) {
		((volatile uint16_t *)XCORE_LOAD_ADDR)[core] = pm;
	}
}

/* dtrace: the satellite's half of the two-core trace handoff (xcore_map.h). The recorder itself is
 * trace_hooks.c (exec-change + FB hooks into this core's OWN ring). The bus owner never touches
 * that ring: it posts a request in its half of the window and this core's app loop services it here —
 * arm clears the ring, snapshot freezes it and copies up to XCORE_TRC_MAX_REC wire-form records
 * into the shared buffer, acked with the count. */
void trace_arm(void);
void trace_freeze(void);
unsigned trace_snapshot(unsigned char out[][8], unsigned max);
unsigned long trace_now_us(void);

void xcore_trace_service(void) {
	volatile const uint32_t *asked = (volatile const uint32_t *)XCORE_TRC_REQ_ADDR; /* {req_seq, op} */
	volatile uint32_t *answer = (volatile uint32_t *)XCORE_TRC_ANS_ADDR; /* {ack_seq, count, svc_us} */
	uint32_t req = asked[0];
	if (req == answer[0]) {
		return; /* nothing new */
	}
	uint32_t op = asked[1];
	if (op == XCORE_TRC_OP_ARM) {
		trace_arm();
		answer[1] = 0u;
	} else if (op == XCORE_TRC_OP_SNAP) {
		trace_freeze();
		answer[1] = trace_snapshot((unsigned char (*)[8])XCORE_TRC_BUF_ADDR, XCORE_TRC_MAX_REC);
	}
	/* Stamp this core's trace clock as late as possible before the ack: it is the owner's midpoint
	 * sample, and every µs between this store and the ack it observes widens the error bound it
	 * computes (REQ-TRACE-011). The same clock the records above are stamped from, so the offset
	 * it yields is the one those records need. */
	answer[2] = (uint32_t)trace_now_us();
	XIOC_DMB();
	answer[0] = req; /* ack — releases svc_us and the snapshot together */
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
