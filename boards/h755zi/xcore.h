/* xcore.h — the H755 dual-core shared-memory map (D3 SRAM4, 0x38000000, 64 KB).
 *
 * SRAM4 is reachable from both cores and UNCACHED on both by policy (D-caches off), so
 * plain volatile accesses are coherent. Nothing here is claimed by either core's linker:
 * the layout is this header, included by both images — one convention, two consumers.
 *
 *   +0x00  heartbeat: magic 'CM4R' + free-running counter — reserved: no current image writes it
 *   +0x08  clocks-ready: magic 'CLKR' the CM7 writes AFTER board_clock_init — the CM4
 *          parks until it appears (and consumes it: xcore_clk_take), so its SysTick is configured against the final
 *          200 MHz HCLK, never the 64 MHz boot clock
 *   +0x0C  the release's identity: the releasing owner boot's nonce, written before the magic
 *   +0xC40 lifecycle acknowledgements: one xioc_n channel per satellite core, each written by
 *          that core alone (XCORE_LIFE_ACK_*, ecu/link.v); the busy slots end at +0xC40
 *   +0x200 dtrace handoff (two-core trace): {req_seq, op, ack_seq, count, svc_us, rsvd[3]}
 *          then the wire-form records at +0x220 (XCORE_TRC_MAX_REC * 8 B). The bus owner
 *          requests (op 1 = arm, 2 = freeze+snapshot); the satellite's app loop services it
 *          and acks; the owner imports the snapshot as that core's dump block
 *          (TraceModule.load_remote). Single writer per field.
 *          svc_us is the satellite's trace_now_us() AT SERVICE TIME — the middle stamp of
 *          the owner's request/ack round trip, which is what makes the two cores' records
 *          comparable at all (REQ-TRACE-011). Each core's trace clock counts from its own
 *          first tick, so without this the blocks share no timeline; the owner brackets the
 *          exchange with its own t1/t3 and derives offset + error bound from the three.
 *   +0x20  cross-core IOC pool: xioc_t[XCORE_IOC_N] (96 B each, line-aligned — see
 *          boards/common/xioc.h: plain-store seq-stamped slots; ioc.h's exchange-based
 *          triple buffer is NOT cross-core safe on this fabric, measured 2026-07-12).
 *          Satellite-written; slot assignments are generated (gen/xcore_gen.h XCORE_SLOT_*)
 *   +0x1000 wide xioc_n channels, satellite-written (XCORE_XW_*)
 *   +0x2000 cross-core bulk pools (XCORE_BULK_*)
 *   +0xF000 owner-written window (XCORE_OW_*): the owner's layout ack + boot nonce, the lifecycle
 *          command channel, then the owner -> satellite xioc_n channels (generated offsets,
 *          gen/xcore_gen.h XCORE_OW_*)
 */
#ifndef BLOBLY_H755_XCORE_H
#define BLOBLY_H755_XCORE_H

#include <stdint.h>
#include <stddef.h> /* offsetof, for the checks against the vendor header */

#define XCORE_HB_MAGIC   0x434D3452u /* "CM4R" */
#define XCORE_CLK_MAGIC  0x434C4B52u /* "CLKR" */
#define XCORE_STRESS_K   2654435761u /* Knuth hash: stress payload b = n * K (tear check) */

#define XCORE_HB_ADDR    0x38000000u
/* the release cells, overridable so the host test can place them in an ordinary array */
#ifndef XCORE_CLK_ADDR
#define XCORE_CLK_ADDR    0x38000008u
#define XCORE_CLK_ID_ADDR 0x3800000Cu /* the identity the release carries (below) */
#endif

/* the store barrier of the release cells: DSB on Arm, a fence where the host test compiles them */
#if defined(__arm__) || defined(__ARM_ARCH)
#define XCORE_DSB() __asm__ volatile("dsb" ::: "memory")
#else
#define XCORE_DSB() __atomic_thread_fence(__ATOMIC_SEQ_CST)
#endif
/* The layout handshake is TWO SPSC cells — one writer each, per the transport's own
 * hard invariant (a single shared cell had both cores writing it — codex #211 r15):
 *   REQ (owner-owned):  a retained per-owner-boot nonce; a new owner boot bumps it,
 *                       instantly invalidating every previous acknowledgement.
 *   ACK (sat-owned):    req ^ XCORE_LAYOUT_ID (gen/xcore_gen.h), recomputed every service
 *                       tick and ZEROED first thing at satellite boot, so polls stop
 *                       while channels re-init. Owner polls nothing until ACK matches. */
/* The clock-release cell is a CONSUMED handshake (the ONE statement of it — the owner, the
 * satellite and the boot manager all go through these): SRAM4 survives a system reset, so a magic
 * left behind would release the next boot's satellite before anybody set the clocks — and a boot
 * manager that STAYS for programming reconfigures the clocks under a CM4 that already started its
 * kernel. So the satellite consumes the magic as it takes it, and the CM7 retracts it before it
 * touches the clocks on any path that does not release it (boot/target/main.v).
 * The release CARRIES an identity — the owner nonce of the boot that releases (`id`), written before
 * the magic — which is the boot the satellite takes part in the lifecycle under (xcore_sat_boot). A
 * new owner boot clears it at its start (xcore_owner_begin), so a satellite that took an earlier
 * release and binds after that reads no identity, or the next release's with its magic not yet taken
 * — none either way (xcore_clk_released_id). One that takes a release LEFT OVER from an earlier boot
 * before this boot's begin (the warm-reset hazard, docs/xcore.md "Boundaries") binds that boot's
 * identity, which no command of this boot carries: it takes nothing, and startup fails naming it. */
static inline void xcore_clk_release(uint32_t id) {
	*(volatile uint32_t *)XCORE_CLK_ID_ADDR = id;
	XCORE_DSB();
	*(volatile uint32_t *)XCORE_CLK_ADDR = XCORE_CLK_MAGIC;
	XCORE_DSB();
}

static inline void xcore_clk_retract(void) {
	*(volatile uint32_t *)XCORE_CLK_ADDR = 0u;
	*(volatile uint32_t *)XCORE_CLK_ID_ADDR = 0u;
	XCORE_DSB();
}

/* owner: a new boot — no earlier release's identity stands */
static inline void xcore_clk_forget(void) {
	*(volatile uint32_t *)XCORE_CLK_ID_ADDR = 0u;
	XCORE_DSB();
}

/* satellite, after xcore_clk_take: the identity of the release it consumed — 0 when there is none
 * (cleared by a new owner boot) or the cell already holds a LATER release, whose magic is still
 * waiting to be taken */
static inline uint32_t xcore_clk_released_id(void) {
	uint32_t id = *(volatile uint32_t *)XCORE_CLK_ID_ADDR;
	XCORE_DSB();
	if (*(volatile uint32_t *)XCORE_CLK_ADDR == XCORE_CLK_MAGIC) {
		return 0u;
	}
	return id;
}

/* satellite: the CM4's ART accelerator, the cache in front of its flash fetches. It is off at
 * reset, and off every fetch from bank 2 waits on the flash: the same work measured 19.6 % of the
 * CM4 with it off and 7.5 % on (system_full's domain_m4). Its clock goes on through the CM4's own
 * RCC view (RCC_C2_AHB1ENR.ARTEN), so no read-modify-write races the CM7's, and it caches the 1 MB
 * page this code runs from (PCACHEADDR = address bits 31:20). The CM7's NvM journal shares bank 2,
 * but the CM4 never reads it, so a journal write leaves no stale line the CM4 could fetch. The
 * numbers are spelled out so the host tests can include this header; where the vendor header is
 * in, they are checked against it. */
#define XCORE_RCC_C2_AHB1ENR 0x58024598u
#define XCORE_RCC_ARTEN      (1u << 14)
#define XCORE_ART_CTR        0x40024400u
#define XCORE_ART_EN         1u
#define XCORE_ART_PAGE_MSK   0x000FFF00u
#ifdef RCC_C2_BASE
_Static_assert(XCORE_RCC_C2_AHB1ENR == RCC_C2_BASE + offsetof(RCC_Core_TypeDef, AHB1ENR), "RCC_C2 AHB1ENR");
_Static_assert(XCORE_RCC_ARTEN == RCC_AHB1ENR_ARTEN, "ARTEN");
_Static_assert(XCORE_ART_CTR == ART_BASE + offsetof(ART_TypeDef, CTR), "ART CTR");
_Static_assert(XCORE_ART_EN == ART_CTR_EN && XCORE_ART_PAGE_MSK == ART_CTR_PCACHEADDR_Msk, "ART CTR bits");
#endif

static inline void xcore_sat_art_on(void) {
	volatile uint32_t *en = (volatile uint32_t *)(uintptr_t)XCORE_RCC_C2_AHB1ENR;
	volatile uint32_t *ctr = (volatile uint32_t *)(uintptr_t)XCORE_ART_CTR;
	*en |= XCORE_RCC_ARTEN;
	(void)*en; /* read back: the clock is on before the ART is written */
	uint32_t page = (uint32_t)(uintptr_t)&xcore_sat_art_on;
	*ctr = (page >> 12) & XCORE_ART_PAGE_MSK; /* the page first, with the cache off */
	*ctr |= XCORE_ART_EN;
	__asm__ volatile("dsb; isb");
}

/* satellite: park until released, then consume the release — the satellite's start, so its ART
 * cache goes on here, in every satellite image (threadx_makefiles_test.v pins that each calls this) */
static inline void xcore_clk_take(void) {
	volatile uint32_t *clk = (volatile uint32_t *)XCORE_CLK_ADDR;
	while (*clk != XCORE_CLK_MAGIC) {
	}
	*clk = 0u;
	__asm__ volatile("dsb");
	xcore_sat_art_on();
}

#define XCORE_LAYOUT_REQ_ADDR 0x38000010u
#define XCORE_LAYOUT_ACK_ADDR 0x38000014u
#define XCORE_EPOCH_ADDR      0x38000018u /* retained satellite boot-epoch: bumped once per
                                         * boot (SRAM4 survives resets) -> restart-unique
                                         * wide-channel sequence seeds (DWT restarts at 0) */
#define XCORE_IOC_ADDR   0x38000020u
#define XCORE_IOC_N      4

#define XCORE_TRC_ADDR     0x38000200u
#define XCORE_TRC_SVC_IDX  4u        /* cell word 4 = the satellite's service-time stamp (µs) */
#define XCORE_TRC_BUF_ADDR 0x38000220u /* cell is 8 words; records start after it */
#define XCORE_TRC_MAX_REC  256u /* = the satellite recorder's RING_CAP */
#define XCORE_TRC_OP_ARM   1u
#define XCORE_TRC_OP_SNAP  2u

/* Wide xioc_n channels (remote signals past the {a,b} pair cell — REQ-INV-006): the
 * generator lays out per-signal offsets inside this window (gen/xcore_gen.h
 * XCORE_XW_<SIG>_OFF, 32 B-aligned) and static-checks the budget against XCORE_XW_MAX.
 * 0x38001000 clears the dtrace record buffer (0x38000220 + 256*8 = 0x38000A20). */
#define XCORE_XW_ADDR 0x38001000u
#define XCORE_XW_MAX  0x1000u

/* Cross-core BULK pools (docs/bulk-transport.md, ROADMAP "bulk ecu.toml surface"): a
 * [[bulk]] whose producer and consumer sit on DIFFERENT cores places its bulk_t pool in
 * this window instead of a per-image global, so both images address the SAME bytes. The
 * generator lays out per-pool offsets (32 B-aligned) and static-checks the total against
 * XCORE_BULK_MAX. Starts after the wide-xioc window and runs to the owner-written window. */
#define XCORE_BULK_ADDR 0x38002000u
#define XCORE_BULK_MAX  0xD000u

/* Owner-written window (owner -> satellite signals): the top 4 KB of SRAM4, above the bulk pools.
 * The OWNER is the only writer of every cell here; the satellite only reads. The gate:
 *   NONCE  a retained per-owner-boot value, odd, new every boot (xcore_owner_begin)
 *   ACK    xcore_ow_ack(NONCE ^ XCORE_LAYOUT_ID), written after every channel is initialised
 *          (xcore_owner_commit); 0 = retracted (owner re-initialising, or a boot manager parked
 *          the satellite). A reader opens the gate only on an exact match, so a different build
 *          or a previous owner boot reads as never-fresh.
 * The channels are xioc_n channels at generated 32 B-aligned offsets from XCORE_OW_CH_ADDR
 * (gen/xcore_gen.h XCORE_OW_<SIG>_OFF), budgeted against XCORE_OW_MAX. The base is overridable so
 * the host test can place the window in an ordinary array. */
#ifndef XCORE_OW_BASE
#define XCORE_OW_BASE 0x3800F000u
#if XCORE_BULK_ADDR + XCORE_BULK_MAX > XCORE_OW_BASE
#error "cross-core bulk window overlaps the owner-written window"
#endif
#if XCORE_OW_BASE + 0x1000u > 0x38010000u
#error "owner-written window runs past the end of SRAM4"
#endif
#endif
#define XCORE_OW_ACK_ADDR   (XCORE_OW_BASE + 0x00u) /* owner: xcore_ow_ack(nonce ^ LAYOUT_ID), 0 = retracted */
#define XCORE_OW_NONCE_ADDR (XCORE_OW_BASE + 0x04u) /* owner: retained boot nonce, odd, new per boot */
#define XCORE_OW_LIFE_OFF   0x20u
#define XCORE_OW_CH_OFF     0xA0u
#define XCORE_OW_LIFE_ADDR  (XCORE_OW_BASE + XCORE_OW_LIFE_OFF) /* the lifecycle command channel, below */
#define XCORE_OW_CH_ADDR    (XCORE_OW_BASE + XCORE_OW_CH_OFF)   /* xioc_n channels, generator offsets from here */
#define XCORE_OW_MAX        0x0F60u
#if XCORE_OW_CH_OFF + XCORE_OW_MAX > 0x1000u
#error "the owner window's channels run past the window"
#endif

/* The lifecycle link (ecu/link.v, docs/xcore.md): the ECU manager's COMMAND to every core and each
 * satellite core's ACKNOWLEDGEMENT of it, as u32 lanes in xioc_n channels — the encoding is
 * ecu.Command.lanes / ecu.Ack.lanes, one rule both images compile.
 *   command  XCORE_LIFE_CMD_WORDS lanes {boot, wake, seq, mode} at XCORE_OW_LIFE_ADDR, in the
 *            owner-written window and behind its gate: every satellite owner has one, initialised
 *            by xcore_owner_begin, so a retained command never reads in a new boot
 *   acks     XCORE_LIFE_ACK_WORDS lanes {boot, wake, seq} per satellite core 1..7, core c's at
 *            XCORE_LIFE_ACK_ADDR + (c - 1) * XCORE_LIFE_ACK_STRIDE, written by that core alone. A
 *            retained acknowledgement names the previous boot, which the manager ignores.
 * The identity a satellite takes part under is the owner nonce it was released with (xcore_sat_boot).
 * The geometry is checked against xioc.h where both are in (xcore_owner.c). */
#define XCORE_LIFE_CMD_WORDS  4u
#define XCORE_LIFE_ACK_WORDS  3u
#define XCORE_LIFE_CMD_BYTES  0x80u /* XIOC_N_BYTES(XCORE_LIFE_CMD_WORDS) */
#define XCORE_LIFE_ACK_STRIDE 0x60u /* XIOC_N_BYTES(XCORE_LIFE_ACK_WORDS) */
#define XCORE_LIFE_CORES      8u    /* cores 1..7 have a cell; core 0 is the owner's */
#if XCORE_OW_LIFE_OFF + XCORE_LIFE_CMD_BYTES > XCORE_OW_CH_OFF
#error "the lifecycle command channel overlaps the owner window's channels"
#endif
/* XCORE_LIFE_ACK_ADDR: after the busy slots, below */

/* the ack value for nonce ^ layout id: never 0, which is the retraction */
static inline uint32_t xcore_ow_ack(uint32_t v) {
	return v != 0u ? v : 0x4C594F31u; /* 'LYO1' */
}

/* owner side (xcore_owner.c, board.mk BOARD_XCORE_OWNER): begin, init each channel, commit —
 * all before xcore_clk_release; then publish */
void xcore_owner_begin(void);
void xcore_ow_init(uint32_t off, uint32_t words);
void xcore_owner_commit(void);
void xcore_opub_n(uint32_t off, const uint32_t *src);
uint32_t xcore_owner_nonce(void);                   /* this boot's identity (the lifecycle's boot) */
void xcore_life_pub(const uint32_t *lanes);          /* publish the command (XCORE_LIFE_CMD_WORDS lanes) */
int xcore_life_ack_read(int core, uint32_t *st);    /* st = {rd_seq, lanes[3]}: 1 = a newer ack */
/* satellite side (xcore_sat.c, board.mk BOARD_XCORE_SAT): st = {owner nonce, rd_seq, lanes[words]};
 * 1 = the lanes hold a value published in this owner boot, 0 = default (lanes zero) */
int xcore_down_read(uint32_t off, uint32_t words, uint32_t *st);
uint32_t xcore_sat_boot(void);                       /* the owner nonce this satellite was released under, 0 = none */
int xcore_life_cmd_read(uint32_t *st);               /* st = {owner nonce, rd_seq, lanes[4]}: as xcore_down_read */
void xcore_life_ack_init(int core);                  /* this core's cell, once per boot, after xcore_sat_boot */
void xcore_life_ack_pub(int core, const uint32_t *lanes); /* this core's acknowledgement (3 lanes) */

/* HSEM semaphore for the cross-core bulk doorbell: the CM4 releases it after each publish to
 * raise IRQ125 (HSEM1) on the CM7, whose ISR wakes the comm thread to drain the pool. ONE source
 * for both sides (m4_glue.c rings it, target_ext.c enables/clears/handles it) so they can't drift. */
#define XCORE_BULK_DOORBELL_SEM 0u

/* Bench-only control cell (NOT part of the transport): the CM7 sets it to 1 to ask the CM4
 * producer to BURST — fill+publish flat-out, word-wise, no doorbell — so bulkperf can measure the
 * pool's raw cross-core throughput unpaced by the M4 service loop; the CM7 clears it after its
 * timing window. Lives in the unused SRAM4 gap (dtrace records end 0x38000A20, XCORE_XW at
 * 0x38001000), so it collides with nothing in the map above. */
#define XCORE_BULK_BURST_ADDR 0x38000C00u

/* Cross-core CpuLoad: each satellite image publishes its own core's per-mille processor load
 * (loom sched.load_permille(), 0..1000) into its slot here; the owner's comm thread reads the
 * satellite slots into the CpuLoad frame so it reports EVERY core, not just its own. u16[8],
 * indexed by core (owner writes nothing — it has its own sched). In the SRAM4 gap. */
#define XCORE_LOAD_ADDR 0x38000C10u

/* Cross-core TOTAL core load: each satellite publishes its core's busy share (basis points, every
 * thread and ISR — trace_hooks.c core_load_tick) into its slot here every tick, beside the FB-only
 * load above: u32[8], indexed by core, the share in the low half (0xFFFF = not measurable on that
 * image) and a publish count in the high half. The owner sets every slot to 0xFFFF before
 * releasing a satellite, and once per load window marks a core whose count did not move as not
 * reporting, so an absent or stopped core never reads as idle or as its last value. Overridable so
 * the host test can place it in an ordinary array. */
#ifndef XCORE_BUSY_ADDR
#define XCORE_BUSY_ADDR 0x38000C20u
#endif

/* The lifecycle acknowledgement cells (above): after the busy slots, clear of the boot cells
 * (bootmap.h, from 0x38000F00) and the wide-signal window. Overridable for the host test. */
#ifndef XCORE_LIFE_ACK_ADDR
#define XCORE_LIFE_ACK_ADDR 0x38000C40u
#if XCORE_LIFE_ACK_ADDR < XCORE_BUSY_ADDR + 8u * 4u || \
    XCORE_LIFE_ACK_ADDR + (XCORE_LIFE_CORES - 1u) * XCORE_LIFE_ACK_STRIDE > 0x38000F00u || \
    XCORE_LIFE_ACK_ADDR + (XCORE_LIFE_CORES - 1u) * XCORE_LIFE_ACK_STRIDE > XCORE_XW_ADDR
#error "lifecycle acknowledgements overlap the busy slots, the boot cells (bootmap.h) or the wide-signal window"
#endif
#endif

/* Platform seam for the cross-core bulk base: generated code externs `xcore_bulk_base()` and adds
 * the per-pool offset, and NEVER includes this board header — so an image that declares a
 * cross-core [[bulk]] pool must DEFINE the seam in its glue C, exactly like xcore_pub/xcore_ioc_init:
 *
 *     #include "xcore.h"
 *     size_t xcore_bulk_base(void) { return (size_t)XCORE_BULK_ADDR; }   // owner AND satellite glue
 *
 * (A `static inline` here would NOT satisfy the generated TU's external reference — internal
 * linkage — so the seam is deliberately left to the glue, not defined in this header.) */

/* Slot assignments are GENERATED — gen/xcore_gen.h (loom2v [duo]) is the one source; both
 * images compile against it. Only the pool geometry lives here. */

#endif
