/* xcore_map.h — the memory the two cores of a board share (docs/xcore.md), one layout for every
 * two-core board: the board's xcore.h states XCORE_BASE and XCORE_SIZE and includes this. Both images
 * compile it, and neither core's linker script claims a byte of it.
 *
 * Both cores reach it, UNCACHED on both by policy (D-caches off), so plain volatile accesses are
 * coherent. It keeps its contents across a reset, which is why every handshake below has the shape it has.
 *
 * TWO HALVES OF 32 KB, ONE PER WRITING CORE. The owner writes the first and the satellite reads it; the
 * satellite writes the second. So one region of a memory map closes the other core's cells for writing
 * (docs/memory-protection.md "The helper core"), and no cell has two writers. What a core leaves of its own
 * end lies in the first half whichever core it is (crash.c): it is written with the memory map off.
 *
 * The owner's half:
 *   +0x0008 the clock release: its magic, and +0x000C the identity it carries
 *   +0x0010 layout REQ
 *   +0x0200 the trace handoff's request {req_seq, op}
 *   +0x0C00 bench-only control cells of a board (its xcore.h)
 *   +0x0F00 the crash records and boot cells of a board that keeps them here (its bootmap.h)
 *   +0x1000 the owner window: layout ack, boot nonce, the lifecycle command channel, then the
 *           owner -> satellite channels (generated offsets, gen/xcore_gen.h XCORE_OW_*)
 *   +0x2000 the producer's part of the pools the owner fills, the consumer's of those it empties
 * The satellite's half:
 *   +0x8000 the identity of the release it took
 *   +0x8004 its sign of life: one more at every tick it finds its threads well (the watchdog)
 *   +0x8014 layout ACK, +0x8018 its retained boot epoch
 *   +0x8020 cross-core IOC pool: xioc_t[XCORE_IOC_N] (xioc.h; slots are generated, XCORE_SLOT_*)
 *   +0x8200 the trace handoff's answer {ack_seq, count, svc_us}, its records from +0x8220
 *   +0x8C10 per-core load, +0x8C20 per-core busy share, +0x8C40 lifecycle acknowledgements
 *   +0x9000 the satellite -> owner channels (generated offsets, XCORE_XW_*): word cells, then rings
 *   +0xA000 the producer's part of the pools the satellite fills, the consumer's of those it empties */
#ifndef BLOBLY_XCORE_MAP_H
#define BLOBLY_XCORE_MAP_H

#include <stdint.h>

#define XCORE_HALF     0x8000u
#define XCORE_SAT_BASE (XCORE_BASE + 0x8000u) /* the satellite's half */
#if XCORE_BASE % (2u * XCORE_HALF) != 0u || XCORE_SIZE < 2u * XCORE_HALF
#error "each half is one region of a memory map: the window starts at a multiple of 64 KB and has as much"
#endif

#define XCORE_CLK_MAGIC 0x434C4B52u /* "CLKR" */
/* the release cells, overridable so the host test can place them in an ordinary array */
#ifndef XCORE_CLK_ADDR
#define XCORE_CLK_ADDR       (XCORE_BASE + 0x0008u)
#define XCORE_CLK_ID_ADDR    (XCORE_BASE + 0x000Cu)
#define XCORE_CLK_TAKEN_ADDR (XCORE_SAT_BASE + 0x0000u)
#endif

/* the store barrier of the release cells: DSB on Arm, a fence where the host test compiles them */
#if defined(__arm__) || defined(__ARM_ARCH)
#define XCORE_DSB() __asm__ volatile("dsb" ::: "memory")
#define XCORE_ISB() __asm__ volatile("isb" ::: "memory")
#else
#define XCORE_DSB() __atomic_thread_fence(__ATOMIC_SEQ_CST)
#define XCORE_ISB() __atomic_thread_fence(__ATOMIC_SEQ_CST)
#endif

/* The clock release is taken ONCE (the ONE statement of it: the owner, the satellite and the boot manager
 * all go through these). The memory survives a system reset, so a release left behind would start the
 * next boot's satellite before anybody set the clocks, and a boot manager that STAYS for programming
 * changes the clocks under a satellite that already started its kernel. So a release carries an
 * identity, the owner nonce of the boot that releases, written before the magic; the satellite notes the
 * one it took in its own half and never takes it again; and the owner retracts what stands at every
 * boot's start (xcore_owner_begin) and before it touches the clocks on any path that does not release
 * (boot/target/main.v).
 * The identity is also the boot the satellite takes part in the lifecycle under (xcore_sat_boot). One
 * that takes a release LEFT OVER from an earlier boot before this boot's begin (the warm-reset hazard,
 * docs/xcore.md "Boundaries") binds that boot's identity, which no command of this boot carries: it
 * takes nothing, and startup fails naming it. */
static inline void xcore_clk_release(uint32_t id) {
	*(volatile uint32_t *)XCORE_CLK_ID_ADDR = id;
	XCORE_DSB();
	*(volatile uint32_t *)XCORE_CLK_ADDR = XCORE_CLK_MAGIC;
	XCORE_DSB();
}

/* owner, or a boot manager parking the satellite: no release stands */
static inline void xcore_clk_retract(void) {
	*(volatile uint32_t *)XCORE_CLK_ADDR = 0u;
	*(volatile uint32_t *)XCORE_CLK_ID_ADDR = 0u;
	XCORE_DSB();
}

/* satellite: the identity of a release that stands and it has not taken, 0 when there is none */
static inline uint32_t xcore_clk_waiting(void) {
	if (*(volatile uint32_t *)XCORE_CLK_ADDR != XCORE_CLK_MAGIC) {
		return 0u;
	}
	XCORE_DSB();
	uint32_t id = *(volatile uint32_t *)XCORE_CLK_ID_ADDR;
	return id != *(volatile uint32_t *)XCORE_CLK_TAKEN_ADDR ? id : 0u;
}

/* satellite: park until released, then note the release as taken */
static inline void xcore_clk_take(void) {
	uint32_t id;
	while ((id = xcore_clk_waiting()) == 0u) {
	}
	*(volatile uint32_t *)XCORE_CLK_TAKEN_ADDR = id;
	XCORE_DSB();
}

/* the identity of the release that stands, once the satellite has taken it: 0 when none stands (retracted
 * by a new owner boot) or it is a LATER one than the satellite's */
static inline uint32_t xcore_clk_released_id(void) {
	uint32_t id = *(volatile uint32_t *)XCORE_CLK_ID_ADDR;
	return id == *(volatile uint32_t *)XCORE_CLK_TAKEN_ADDR ? id : 0u;
}

/* The second core's sign of life (docs/watchdog.md): one more at every tick of its kernel that finds its
 * threads well, and nothing else is said by it. The owner's tick only compares it with what it was. */
#ifndef XCORE_ALIVE_ADDR /* overridable for the host test */
#define XCORE_ALIVE_ADDR (XCORE_SAT_BASE + 0x0004u)
#endif

/* satellite, at every tick */
static inline void xcore_alive(void) {
	volatile uint32_t *word = (volatile uint32_t *)XCORE_ALIVE_ADDR;
	*word = *word + 1u;
}

/* The layout handshake is TWO SPSC cells, one writer each, per the transport's own hard invariant (a
 * single shared cell had both cores writing it):
 *   REQ (owner):     a retained per-owner-boot nonce; a new owner boot bumps it, instantly
 *                    invalidating every previous acknowledgement.
 *   ACK (satellite): req ^ XCORE_LAYOUT_ID (gen/xcore_gen.h), recomputed every service tick and ZEROED
 *                    first thing at satellite boot, so polls stop while channels re-init. The owner
 *                    polls nothing until ACK matches.
 * The epoch is the satellite's retained boot counter, bumped once per boot: restart-unique seeds for its
 * channels' sequences, where a clock that restarts at 0 could repeat. */
#ifndef XCORE_LAYOUT_REQ_ADDR /* the three together, overridable for the host test */
#define XCORE_LAYOUT_REQ_ADDR (XCORE_BASE + 0x0010u)
#define XCORE_LAYOUT_ACK_ADDR (XCORE_SAT_BASE + 0x0014u)
#define XCORE_EPOCH_ADDR      (XCORE_SAT_BASE + 0x0018u)
#endif

/* xioc_t slots of 96 B, plain-store and seq-stamped: ioc.h's exchange-based triple buffer is NOT safe
 * between the cores of the H755 (measured 2026-07-12) */
#define XCORE_IOC_ADDR (XCORE_SAT_BASE + 0x0020u)
#define XCORE_IOC_N    4

/* The two-core trace handoff. The bus owner requests (op 1 = arm, 2 = freeze and snapshot); the
 * satellite's app loop services it, writes its records in wire form and acknowledges; the owner imports
 * the snapshot as that core's dump block (TraceModule.load_remote).
 * svc_us is the satellite's trace_now_us() AT SERVICE TIME, the middle stamp of the owner's round trip,
 * which is what makes the two cores' records comparable at all (REQ-TRACE-011): each core's trace clock
 * counts from its own first tick. The owner brackets the exchange with its own t1/t3 and derives offset
 * and error bound from the three. */
#define XCORE_TRC_REQ_ADDR (XCORE_BASE + 0x0200u)     /* owner: {req_seq, op} */
#define XCORE_TRC_ANS_ADDR (XCORE_SAT_BASE + 0x0200u) /* satellite: {ack_seq, count, svc_us} */
#define XCORE_TRC_BUF_ADDR (XCORE_SAT_BASE + 0x0220u)
#define XCORE_TRC_MAX_REC  256u /* = the satellite recorder's RING_CAP */
#define XCORE_TRC_OP_ARM   1u
#define XCORE_TRC_OP_SNAP  2u

/* Per-mille processor load of each satellite core's FBs (loom sched.load_permille(), 0..1000): u16[8],
 * indexed by core. The owner's comm thread reads the slots into the CpuLoad frame, so it reports EVERY
 * core. */
#ifndef XCORE_LOAD_ADDR /* overridable for the host test */
#define XCORE_LOAD_ADDR (XCORE_SAT_BASE + 0x0C10u)
#endif
#if XCORE_TRC_BUF_ADDR + XCORE_TRC_MAX_REC * 8u > XCORE_SAT_BASE + 0x0C10u
#error "the trace records run into the load slots"
#endif

/* Each satellite core's TOTAL busy share (basis points, every thread and ISR: trace_hooks.c
 * core_load_tick), published every tick: u32[8], indexed by core, the share in the low half (0xFFFF =
 * not measurable on that image) and a publish count in the high half. The owner notes the counts at its
 * boot, and once per load window marks a core whose count did not move as not reporting, so an absent
 * or stopped core never reads as idle or as its last value. */
#ifndef XCORE_BUSY_ADDR
#define XCORE_BUSY_ADDR (XCORE_SAT_BASE + 0x0C20u)
#endif

/* The satellite-written signal channels (every remote signal but the {u32, u32} ones in the pair
 * pool, REQ-INV-006): the generator lays out per-signal offsets inside this window
 * (gen/xcore_gen.h XCORE_XW_<SIG>_OFF; the one-word cells first, then 32 B-aligned rings) and
 * static-checks the budget against XCORE_XW_MAX. */
#ifndef XCORE_XW_ADDR /* overridable for the host test */
#define XCORE_XW_ADDR (XCORE_SAT_BASE + 0x1000u)
#endif
#define XCORE_XW_MAX  0x1000u

/* The owner window (owner -> satellite signals). The gate:
 *   NONCE  a retained per-owner-boot value, odd, new every boot (xcore_owner_begin)
 *   ACK    xcore_ow_ack(NONCE ^ XCORE_LAYOUT_ID), written after every channel is initialised
 *          (xcore_owner_commit); 0 = retracted (owner re-initialising, or a boot manager parked
 *          the satellite). A reader opens the gate only on an exact match, so a different build
 *          or a previous owner boot reads as never-fresh.
 * The channels are word cells, then 32 B-aligned xioc_n rings, at generated offsets from XCORE_OW_CH_ADDR
 * (gen/xcore_gen.h XCORE_OW_<SIG>_OFF), budgeted against XCORE_OW_MAX. The base is overridable so
 * the host test can place the window in an ordinary array. */
#ifndef XCORE_OW_BASE
#define XCORE_OW_BASE (XCORE_BASE + 0x1000u)
#endif
#define XCORE_OW_ACK_ADDR   (XCORE_OW_BASE + 0x00u)
#define XCORE_OW_NONCE_ADDR (XCORE_OW_BASE + 0x04u)
#define XCORE_OW_LIFE_OFF   0x20u
#define XCORE_OW_CH_OFF     0xA0u
#define XCORE_OW_LIFE_ADDR  (XCORE_OW_BASE + XCORE_OW_LIFE_OFF) /* the lifecycle command channel, below */
#define XCORE_OW_CH_ADDR    (XCORE_OW_BASE + XCORE_OW_CH_OFF)   /* the channels, generator offsets from here */
#define XCORE_OW_MAX        0x0F60u
#if XCORE_OW_CH_OFF + XCORE_OW_MAX > 0x1000u
#error "the owner window's channels run past the window"
#endif

/* the ack value for nonce ^ layout id: never 0, which is the retraction */
static inline uint32_t xcore_ow_ack(uint32_t v) {
	return v != 0u ? v : 0x4C594F31u; /* 'LYO1' */
}

/* Cross-core BULK pools (docs/bulk-transport.md): a [[bulk]] whose producer and consumer sit on
 * DIFFERENT cores. A pool is two parts (bulk.h), and each lies in the half of the core that writes
 * it. The generator lays out both offsets of each pool (32 B-aligned, from these addresses, so both
 * images address the SAME bytes) and checks each half's total against XCORE_BULK_MAX. */
#define XCORE_BULK_OWN_ADDR (XCORE_BASE + 0x2000u)
#define XCORE_BULK_SAT_ADDR (XCORE_SAT_BASE + 0x2000u)
#define XCORE_BULK_MAX      0x6000u

/* The lifecycle link (ecu/link.v, docs/xcore.md): the ECU manager's COMMAND to every core and each
 * satellite core's ACKNOWLEDGEMENT of it, as u32 lanes in xioc_n channels — the encoding is
 * ecu.Command.lanes / ecu.Ack.lanes, one rule both images compile.
 *   command  XCORE_LIFE_CMD_WORDS lanes {boot, wake, seq, mode} at XCORE_OW_LIFE_ADDR, in the
 *            owner window and behind its gate: every satellite owner has one, initialised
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
#ifndef XCORE_LIFE_ACK_ADDR /* overridable for the host test */
#define XCORE_LIFE_ACK_ADDR (XCORE_SAT_BASE + 0x0C40u)
#if XCORE_LIFE_ACK_ADDR < XCORE_BUSY_ADDR + 8u * 4u || \
    XCORE_LIFE_ACK_ADDR + (XCORE_LIFE_CORES - 1u) * XCORE_LIFE_ACK_STRIDE > XCORE_XW_ADDR
#error "lifecycle acknowledgements overlap the busy slots or the satellite's channels"
#endif
#endif

/* the functions over this map, one implementation for every board: xcore_owner.c and xcore_sat.c
 * (board.mk BOARD_XCORE_OWNER / BOARD_XCORE_SAT) */
#include "xcore_api.h"

#endif
