/* tools/xrdc/xrdc_host.c — boards/s32k358frdm/xrdc.c, CM7_0's part, on the host, with the crash record's
 * writer beside it (boards/common/crash.c). xrdc_test.v builds the three and runs the result: the controller's
 * registers as plain memory, a model of what it does with them, and the checks. The model is what NXP's
 * reference manual states (xrdc_map.h, [RM]) and no more: a locked word keeps its value, a write to a row's
 * other words takes it out of force, a domain's entries of the log are read and cleared by that domain alone,
 * a slot whose row does not count is open to all, and an access is let through by the rows as written, whoever
 * wrote them. */
#define _GNU_SOURCE
#include <setjmp.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include "xrdc.h"
#include "xrdc_map.h"
#include "S32K358_MC_ME.h"
#include "S32K358_MU.h"
#include "xrdc_host.h"

void XRDC_IRQHandler(void);

#define WORDS (sizeof(XRDC_Type) / 4u)
uint32_t g_host_xrdc[WORDS];
MC_ME_Type g_host_mc_me;
MU_Type g_host_mu2a;
int g_host_debugged, g_host_stops, g_host_irq;
uint32_t g_host_primask;
volatile uint32_t g_boot_des;

/* what CM7_2 asked over message unit 2 and is not taken yet: read-only to CM7_0 */
#define host_mu2a_asked (*(uint32_t *)(uintptr_t)&g_host_mu2a.RSR)

static uint32_t held[WORDS];                   /* the registers as the chip has them */
static uint32_t dead_word = WORDS, dead_bits; /* bits of one word that no write reaches */
static int log_sticks;                         /* a log that nothing clears */
static int stuck;                              /* a domain that CM7_0 does not leave */
static uint32_t fault, fault_reg;              /* board_core2_fault */
static int unlocks, resets, half_table, locked_writes, writes_in_force;
static uint32_t cm7_0_is;                         /* the domain the controller takes CM7_0 for */
static uint32_t entries[XRDC_DERRLOC_COUNT][XRDC_DERRW0_COUNT][2]; /* the log: a refusal's address and access */
static int lost, interruptible; /* what CM7_0 cannot reach from another domain, and an interrupt let in there */
static uint64_t now, restart_at; /* when CM7_2 has written its record and asks for its restart */
static jmp_buf reset;
static int failed;

#define CHECK(ok)                                                        \
	do {                                                                 \
		if (!(ok)) {                                                     \
			printf("%s:%d: %s\n", __func__, __LINE__, #ok);              \
			failed = 1;                                                  \
		}                                                                \
	} while (0)

int board_core2_fault(uint32_t code, uint32_t reg) {
	fault = code;
	fault_reg = reg;
	return 0;
}
void board_unlock(void) { unlocks++; }

/* the crash records, at their address */
#define RECORD(core) ((volatile uint32_t *)(uintptr_t)CRASH_ADDR + (core) * CRASH_WORDS)

/* CM7_2's record of a fault of its own, as crash.c writes it there */
static void core2_crashes(uint32_t cfsr) {
	volatile uint32_t *r = RECORD(1u);
	for (uint32_t i = 0; i < CRASH_WORDS; i++) r[i] = 0u;
	r[CRASH_W_COUNT] = 1u, r[CRASH_W_EXCEPTION] = 3u, r[CRASH_W_PC] = 0x00481234u, r[CRASH_W_CFSR] = cfsr;
	r[CRASH_W_CHECK] = crash_check(r);
	r[CRASH_W_MAGIC] = CRASH_MAGIC;
	host_mu2a_asked |= MU_RSR_RF1_MASK;
}

uint64_t board_now_us(void) {
	now += 10;
	if (restart_at != 0u && now >= restart_at) core2_crashes(1u << 9), restart_at = 0u;
	return now;
}
void diag_sys_reset(void) {
	resets++;
	longjmp(reset, 1);
}

#define AT(field) ((uint32_t)(offsetof(XRDC_Type, field) / 4u))
#define ADDRESS(word) (IP_XRDC_BASE + 4u * (word))
#define MASTER(n) (AT(MDA_W0_0_DFMT0) + 8u * (n))
#define SLOT(n) (AT(PDAC_SLOT) + 0x100u * ((n) / 128u) + 2u * ((n) % 128u))
#define ROW(mrc, n) (AT(MRGDN) + 0x80u * (mrc) + 8u * (n))
#define ENTRY(n) (AT(DERRW0) + 4u * (n))
#define ROW_IN_FORCE (XRDC_PDAC_W1_VLD_MASK | XRDC_PDAC_W1_LK2(3u))

/* the word that locks word w: a master's and CR themselves, a row's last; none for the rest */
static uint32_t lock_of(uint32_t w) {
	if (w == AT(CR) || (w >= MASTER(0) && w <= MASTER(7) && (w - MASTER(0)) % 8u == 0u)) {
		return held[w] & XRDC_CR_LK1_MASK;
	}
	if (w >= AT(PDAC_SLOT) && w < AT(PDAC_SLOT) + 0x300u) return held[w | 1u] & XRDC_PDAC_W1_LK2_MASK;
	if (w >= AT(MRGDN) && w < WORDS) return held[w | 3u] & XRDC_PDAC_W1_LK2_MASK;
	return 0;
}

/* slots of no register block that xrdc_map.h knows: the chip has the first three all the same, not the rest */
static int exists(uint32_t slot) {
	uint32_t needs;
	return xrdc_slot_kind(slot, &needs) != XRDC_SLOT_UNKNOWN || slot == 189u || slot == 190u || slot == 284u;
}

static int whole_table(void) {
	for (uint32_t n = 0; n < XRDC_SLOTS; n++) {
		if (exists(n) && lock_of(SLOT(n)) == 0u) return 0;
	}
	for (uint32_t n = 1; n < 8u; n++) {
		if (lock_of(MASTER(n)) == 0u) return 0;
	}
	return (held[MASTER(0)] & XRDC_MDA_W0_0_DFMT0_VLD_MASK) != 0u && lock_of(ROW(0, 4)) != 0u && lock_of(ROW(1, 2)) != 0u
		&& lock_of(ROW(2, 0)) != 0u && lock_of(ROW(3, 5)) != 0u;
}

/* What the chip lets a master do, from its registers alone, with privileges or without. A master is secure as
 * the chip is wired ([RM] table 73), one that is no core as its word says. */
enum { NOTHING, READS, ANYTHING };
static int code_lets(uint32_t code, int secure) {
	static const int lets[8][2] = {
		/* not secure, secure */
		{NOTHING, NOTHING}, {NOTHING, READS}, {NOTHING, NOTHING}, {NOTHING, ANYTHING},
		{NOTHING, ANYTHING}, {READS, ANYTHING}, {NOTHING, ANYTHING}, {ANYTHING, ANYTHING},
	};
	return lets[code][secure];
}
static int may(uint32_t master, uint32_t address) {
	uint32_t word = held[MASTER(master)], domain = word & 3u;
	int secure = (word & XRDC_MDA_W0_1_DFMT1_DFMT_MASK) != 0u ? (word & XRDC_MDA_W0_1_DFMT1_SA_MASK) == 0u : master != 6u;
	if (address >= 0x40000000u) {
		uint32_t w = SLOT(XRDC_SLOT(address));
		return (held[w + 1u] & XRDC_PDAC_W1_VLD_MASK) == 0u ? ANYTHING : code_lets(held[w] >> 3u * domain & 7u, secure);
	}
	uint32_t mrc = address < 0x20000000u ? 0u : address < XCORE_BASE ? 1u : 3u;
	int most = NOTHING;
	for (uint32_t n = 0; n < XRDC_MRCN_MRGDN_COUNT; n++) {
		const uint32_t *row = &held[ROW(mrc, n)];
		if ((row[3] & XRDC_PDAC_W1_VLD_MASK) == 0u || address < (row[0] & ~0x1Fu) || address > (row[1] | 0x1Fu)) continue;
		int lets = code_lets(row[2] >> 3u * domain & 7u, secure);
		if (lets > most) most = lets;
	}
	return most;
}
#define CM7_0 0u
#define DMA 1u
#define HSE 3u
#define CM7_2 6u

/* the log as CM7_0 sees it, which is that of the domain it is in */
static void show_log(void) {
	for (uint32_t n = 0; n < XRDC_DERRW0_COUNT; n++) {
		held[ENTRY(n)] = g_host_xrdc[ENTRY(n)] = entries[cm7_0_is][n][0];
		held[ENTRY(n) + 1u] = g_host_xrdc[ENTRY(n) + 1u] = entries[cm7_0_is][n][1];
	}
}

/* what CM7_0 uses while it is in another domain: its program, its stack, the controller, and the log's reader's
 * records */
static void check_reach(void) {
	static const uint32_t uses[] = {BOOT_BASE, XRDC_SRAM_0, XRDC_SRAM_1 - 4u, XCORE_BASE, IP_XRDC_BASE};
	for (uint32_t i = 0; i < sizeof uses / sizeof uses[0]; i++) {
		if (may(CM7_0, uses[i]) != ANYTHING) lost++;
	}
	if (g_host_primask == 0u) interruptible++;
}

void host_sync(void) {
	static uint32_t before[WORDS];
	uint32_t moves_to = (held[AT(CR)] & XRDC_CR_GVLD_MASK) != 0u ? held[MASTER(0)] & 3u : 0u;
	int off = (held[AT(CR)] & XRDC_CR_GVLD_MASK) == 0u;
	memcpy(before, held, sizeof before);
	for (uint32_t w = 0; w < WORDS; w++) {
		if (g_host_xrdc[w] == before[w]) continue;
		if (w >= AT(DERRW0) && w < AT(DERRW0) + 4u * XRDC_DERRW0_COUNT && w % 4u == 3u) {
			uint32_t n = (w - AT(DERRW0)) / 4u;
			if (g_host_xrdc[w] == XRDC_DERR_W3_RECR(1u) && !log_sticks) {
				held[AT(DERRLOC) + cm7_0_is] &= ~(1u << n);
				entries[cm7_0_is][n][0] = entries[cm7_0_is][n][1] = 0u;
			}
		} else if (lock_of(w) != 0u) {
			locked_writes++; /* it keeps its value */
		} else if (w < AT(PDAC_SLOT) || w >= AT(MRGDN) || exists((w - AT(PDAC_SLOT)) / 2u)) {
			if (!off && w > MASTER(0)) writes_in_force++;
			held[w] = w == dead_word ? g_host_xrdc[w] & ~dead_bits : g_host_xrdc[w];
			if (w >= AT(MRGDN) && w % 4u != 3u) held[w | 3u] &= ~XRDC_PDAC_W1_VLD_MASK;
			if (w >= AT(PDAC_SLOT) && w < AT(MRGDN) && w % 2u == 0u) held[w + 1u] &= ~XRDC_PDAC_W1_VLD_MASK;
		}
	}
	if (!stuck) cm7_0_is = moves_to; /* a write of its domain is in force at the SYNC after the next */
	held[AT(HWCFG1)] = cm7_0_is;
	show_log();
	memcpy(g_host_xrdc, held, sizeof held);
	if ((held[AT(CR)] & XRDC_CR_GVLD_MASK) != 0u && (held[MASTER(0)] & 3u) != 0u) check_reach();
	if (off && (held[AT(CR)] & XRDC_CR_GVLD_MASK) != 0u && !whole_table()) half_table = 1;
}

/* a word as the chip has it, whatever the locks say */
static void set(uint32_t w, uint32_t value) { held[w] = g_host_xrdc[w] = value; }

/* a refusal in the log, in entry n: memory controller n, or peripheral controller n - 16 */
static void log_refusal(uint32_t domain, uint32_t n, uint32_t address, uint32_t access) {
	set(AT(DERRLOC) + domain, held[AT(DERRLOC) + domain] | 1u << n);
	entries[domain][n][0] = address;
	entries[domain][n][1] = access | domain;
	show_log();
}

/* the slots that the chip's own start-up code locks, and what for */
static const uint32_t chips[] = {155u, 187u, 188u, 231u};
#define FOR_ALL 0xFFFu
static void chips_rows(uint32_t rights) {
	for (uint32_t i = 0; i < sizeof chips / sizeof chips[0]; i++) {
		set(SLOT(chips[i]), rights);
		set(SLOT(chips[i]) + 1u, ROW_IN_FORCE);
	}
}

/* and the rows of the flash that it fills, bit 0 of the start as the chip reads it back */
static void chips_flash(uint32_t n, uint32_t first, uint32_t last, uint32_t rights) {
	set(ROW(0, n), first), set(ROW(0, n) + 1u, last), set(ROW(0, n) + 2u, rights), set(ROW(0, n) + 3u, ROW_IN_FORCE);
}

/* a chip fresh out of a reset of everything, as the bench read it and as [RM] has it where the bench did not look */
static void power_on(void) {
	memset(g_host_xrdc, 0, sizeof g_host_xrdc);
	memset(held, 0, sizeof held);
	crash_clear(0u);
	crash_clear(1u);
	static const uint32_t masters[8] = {0u, 0x20000000u, 0x20000000u, 0xC0000003u, 0u, 0x20000000u, 0u, 0x20000000u};
	for (uint32_t n = 0; n < 8u; n++) set(MASTER(n), masters[n]);
	set(AT(CR), 0x8Au);
	set(AT(MRCFG), 0x10041010u); /* 16 rows behind a memory controller, 4 behind the external flash's */
	for (uint32_t n = 0; n < 64u; n++) set(ROW(n / 16u, n % 16u), 1u), set(ROW(n / 16u, n % 16u) + 1u, 0x1Fu);
	for (uint32_t w = ROW(2, 4); w < ROW(3, 0); w++) set(w, ~0u); /* not there: whoever asks is told nonsense */
	chips_flash(14u, 0x1B000001u, 0x1B0006FFu, FOR_ALL); /* row 13 is as the rest */
	chips_flash(15u, 0x00BF4001u, 0x00BFFFFFu, FOR_ALL);
	chips_rows(FOR_ALL);
	*(uint32_t *)(uintptr_t)&g_host_mc_me.PRTN1_COFB0_STAT = MC_ME_PRTN1_COFB0_STAT_BLOCK30_MASK;
	host_mu2a_asked = 0u;
	dead_word = WORDS, dead_bits = 0u, log_sticks = stuck = 0;
	memset(entries, 0, sizeof entries);
	cm7_0_is = 0u;
	g_host_primask = 0u;
	fault = fault_reg = 0u;
	unlocks = resets = half_table = locked_writes = writes_in_force = lost = interruptible = 0;
	g_host_debugged = g_host_stops = g_host_irq = 0;
	now = restart_at = 0u;
	g_boot_des = 1u;
}

/* the table goes in whole, locked, and then in force */
static void test_a_start(void) {
	power_on();
	CHECK(xrdc_start() == 1);
	CHECK(fault == 0u && unlocks == 0 && whole_table() && !half_table && locked_writes == 0);
	CHECK((held[AT(CR)] & 0x40000001u) == 0x40000001u);
	CHECK(held[MASTER(3)] == 0xC0000003u);
	CHECK(may(CM7_0, XRDC_SRAM_1 - 4u) == ANYTHING && may(CM7_2, XRDC_SRAM_1 - 4u) == NOTHING);
	CHECK(may(CM7_0, XRDC_SRAM_1) == READS && may(CM7_2, XRDC_SRAM_1) == ANYTHING);
	CHECK(may(CM7_0, XCORE_SAT_BASE - 4u) == ANYTHING && may(CM7_2, XCORE_SAT_BASE - 4u) == READS);
	CHECK(may(CM7_2, 0x40278000u) == NOTHING && may(CM7_2, 0x40260000u) == NOTHING);
	CHECK(may(CM7_2, 0x400BC000u) == ANYTHING && may(CM7_0, 0x400BC000u) == NOTHING);
	CHECK(may(CM7_2, BOARD_SAT_VTOR) == READS && may(CM7_2, BOARD_SAT_VTOR - 4u) == NOTHING);
	CHECK(may(DMA, XRDC_SRAM_0) == NOTHING && may(DMA, 0x40304000u) == NOTHING && may(HSE, XRDC_SRAM_0) == ANYTHING);
	/* what the chip itself keeps open, and no more of the flash than that */
	CHECK(may(CM7_2, 0x1B0006FCu) == ANYTHING && may(CM7_2, 0x1B000700u) == NOTHING);
	CHECK(may(CM7_2, 0x00BF4000u) == ANYTHING && may(CM7_2, 0x00BF3FFCu) == NOTHING);
	/* a slot whose row does not count would be open to all: the chip has some that the memory map does not list */
	for (uint32_t slot = 0; slot < XRDC_SLOTS; slot++) {
		int chips_own = slot == 155u || slot == 187u || slot == 188u || slot == 231u;
		if (exists(slot) && !chips_own) CHECK(may(DMA, 0x40000000u + (slot << 14)) == NOTHING);
	}
	CHECK(may(CM7_2, 0x40000000u + (189u << 14)) == NOTHING && may(CM7_2, 0x40000000u + (284u << 14)) == NOTHING);
	/* nobody changes it, CM7_0 neither */
	g_host_xrdc[ROW(1, 0) + 2u] = 0xFFFu;
	g_host_xrdc[SLOT(0x78) + 0u] = 0xFFFu;
	g_host_xrdc[MASTER(6)] = 0u;
	g_host_xrdc[AT(CR)] = 0u;
	host_sync();
	CHECK(may(CM7_2, XRDC_SRAM_1 - 4u) == NOTHING && (held[AT(CR)] & 1u) == 1u);
}

/* what is not as it should be leaves the controller off and says where */
static void test_a_table_that_does_not_hold(void) {
	static const struct {
		uint32_t word, bits;
	} dead[] = {
		{MASTER(0), XRDC_MDA_W0_0_DFMT0_VLD_MASK},    /* CM7_0 in no domain of its own */
		{MASTER(6), 1u},                              /* CM7_2 in CM7_0's */
		{MASTER(5), XRDC_MDA_W0_1_DFMT1_SA(1u)},      /* a master that counts as secure */
		{MASTER(1), XRDC_MDA_W0_1_DFMT1_LK1_MASK},    /* a master not locked */
		{SLOT(32), 1u << 9},                          /* a right */
		{SLOT(313) + 1u, XRDC_PDAC_W1_VLD_MASK},      /* a row that does not count */
		{ROW(0, 1), 1u << 19},                        /* where a memory starts */
		{ROW(1, 1) + 1u, 1u << 5},                    /* and ends */
		{ROW(3, 0) + 2u, 1u << 3},                    /* its rights */
		{ROW(3, 5) + 3u, XRDC_PDAC_W1_LK2(1u)},       /* its lock */
	};
	for (uint32_t i = 0; i < sizeof dead / sizeof dead[0]; i++) {
		power_on();
		dead_word = dead[i].word, dead_bits = dead[i].bits;
		CHECK(xrdc_start() == 0);
		CHECK(fault == CORE2_FAULT_TABLE && fault_reg == ADDRESS(dead[i].word));
		CHECK((held[AT(CR)] & XRDC_CR_GVLD_MASK) == 0u);
	}
	power_on(); /* the security core's word is the chip's own */
	set(MASTER(3), 0x80000002u);
	CHECK(xrdc_start() == 0 && fault == CORE2_FAULT_TABLE && fault_reg == ADDRESS(MASTER(3)));
	power_on(); /* a row that nobody here wrote, and that stays */
	set(ROW(1, 9) + 3u, XRDC_PDAC_W1_VLD_MASK | XRDC_PDAC_W1_LK2(1u));
	CHECK(xrdc_start() == 0 && fault == CORE2_FAULT_TABLE && fault_reg == ADDRESS(ROW(1, 9) + 3u));
	power_on(); /* one of the security core's, open to CM7_2 or to DMA as well, further than the chip is known to */
	chips_flash(14u, 0x1B000001u, 0x1B00071Fu, 7u << 9 | 5u << 3);
	CHECK(xrdc_start() == 0 && fault == CORE2_FAULT_TABLE && fault_reg == ADDRESS(ROW(0, 14) + 2u));
	power_on();
	chips_flash(15u, 0x00BF3FE1u, 0x00BFFFFFu, FOR_ALL);
	CHECK(xrdc_start() == 0 && fault == CORE2_FAULT_TABLE && fault_reg == ADDRESS(ROW(0, 15) + 2u));
	power_on();
	chips_flash(13u, BOOT_BASE | 1u, BOOT_BASE + 0x1Fu, 7u << 9 | 4u << 6);
	CHECK(xrdc_start() == 0 && fault == CORE2_FAULT_TABLE && fault_reg == ADDRESS(ROW(0, 13) + 2u));
	power_on(); /* and one that opens nothing to them may say what it likes */
	chips_flash(13u, BOOT_BASE | 1u, 0x00BFFFFFu, 7u << 9);
	CHECK(xrdc_start() == 1 && fault == 0u);
	power_on(); /* the switch itself */
	dead_word = AT(CR), dead_bits = XRDC_CR_LK1_MASK;
	CHECK(xrdc_start() == 0 && fault == CORE2_FAULT_TABLE && fault_reg == ADDRESS(AT(CR)));
	power_on(); /* no clock: not one register is touched */
	*(uint32_t *)(uintptr_t)&g_host_mc_me.PRTN1_COFB0_STAT = 0u;
	CHECK(xrdc_start() == 0 && fault == CORE2_FAULT_CLOCK && g_host_xrdc[SLOT(32)] == 0u);
}

/* the slots that the chip has locked before this code runs: taken as they are, as long as each core reaches what
 * it uses of them */
static void test_the_chips_own_slots(void) {
	power_on();
	chips_rows(7u << 9 | 7u); /* to the application, that is to CM7_0, but not to the others */
	CHECK(xrdc_start() == 0 && fault == CORE2_FAULT_TABLE && fault_reg == ADDRESS(SLOT(231)));
	power_on();
	chips_rows(7u << 9); /* to nobody but the security core */
	CHECK(xrdc_start() == 0 && fault == CORE2_FAULT_TABLE && fault_reg == ADDRESS(SLOT(187)));
	CHECK((held[AT(CR)] & XRDC_CR_GVLD_MASK) == 0u && unlocks == 0);
	power_on(); /* the two that no core uses */
	chips_rows(7u << 9);
	set(SLOT(187), FOR_ALL), set(SLOT(231), FOR_ALL);
	CHECK(xrdc_start() == 1 && fault == 0u && locked_writes == 0);
	CHECK(may(CM7_0, 0x4026C000u) == NOTHING && may(CM7_2, 0x402F0000u) == NOTHING);
	power_on(); /* and a chip that leaves them alone gets this table's */
	for (uint32_t i = 0; i < sizeof chips / sizeof chips[0]; i++) set(SLOT(chips[i]), 0u), set(SLOT(chips[i]) + 1u, 0u);
	CHECK(xrdc_start() == 1 && fault == 0u && whole_table());
	CHECK(may(CM7_2, 0x402EC000u) == NOTHING && may(CM7_0, 0x402EC000u) == ANYTHING && may(CM7_2, 0x4039C000u) == READS);
}

/* the rows' locks gone, the masters' too; what they say stays */
static void unlock_rows(void) {
	for (uint32_t n = 0; n < 8u; n++) {
		if (n != HSE) set(MASTER(n), held[MASTER(n)] & ~XRDC_MDA_W0_0_DFMT0_LK1_MASK);
	}
	for (uint32_t n = 0; n < 384u; n++) set(SLOT(n) + 1u, held[SLOT(n) + 1u] & ~XRDC_PDAC_W1_LK2_MASK);
	for (uint32_t n = 0; n < 64u; n++) {
		uint32_t last = ROW(n / 16u, n % 16u) + 3u;
		set(last, held[last] & ~XRDC_PDAC_W1_LK2_MASK);
	}
}

/* the domains with a refusal in the log, a bit each */
static uint32_t refused_to(void) {
	uint32_t domains = 0;
	for (uint32_t d = 0; d < XRDC_DERRLOC_COUNT; d++) domains |= (held[AT(DERRLOC) + d] != 0u ? 1u : 0u) << d;
	return domains;
}

/* A restart that left the controller as it was, or a part of it: what is ours stays without a write to what is
 * locked, what is not locked is written anew, and another image's table, locked, asks for a restart in full. */
static void test_a_table_found_there(void) {
	static const uint32_t switches[4] = {0u, XRDC_CR_GVLD_MASK, XRDC_CR_LK1_MASK, XRDC_CR_GVLD_MASK | XRDC_CR_LK1_MASK};
	for (uint32_t i = 0; i < 8u; i++) {
		uint32_t left = switches[i / 2u];
		power_on();
		CHECK(xrdc_start() == 1);
		log_refusal(1u, 1u, 0x20400000u, 0x800u); /* what the restart was for */
		set(AT(CR), left);
		set(MASTER(0), XRDC_CM7_0_IN(1u)); /* and it came while CM7_0 read that */
		if (i % 2u != 0u) unlock_rows();
		if (left == XRDC_CR_LK1_MASK) { /* off, and it cannot be switched on */
			CHECK(xrdc_start() == 0 && unlocks == 1 && fault == CORE2_FAULT_TABLE && fault_reg == ADDRESS(AT(CR)));
		} else {
			CHECK(xrdc_start() == 1 && fault == 0u && unlocks == 0 && whole_table() && !half_table);
			CHECK(held[AT(CR)] == (XRDC_CR_GVLD_MASK | XRDC_CR_LK1_MASK) && held[AT(DERRLOC) + 1u] == 0u);
			CHECK(held[MASTER(0)] == XRDC_CM7_0_IN(0u) && cm7_0_is == 0u && lost == 0 && interruptible == 0);
		}
		CHECK(locked_writes == 0);
	}
	static const struct {
		uint32_t word, value;
	} others[] = {
		{ROW(1, 0) + 1u, 0x20440FFFu},                                 /* a memory's end */
		{ROW(1, 9) + 3u, XRDC_PDAC_W1_VLD_MASK | XRDC_PDAC_W1_LK2(3u)}, /* a row more */
		{SLOT(32), XRDC_RIGHTS(ALL, ALL)},                              /* one slot open to CM7_2 */
		{MASTER(6), XRDC_CORE(0u)},
	};
	for (uint32_t i = 0; i < 2u * sizeof others / sizeof others[0]; i++) {
		power_on();
		CHECK(xrdc_start() == 1);
		set(others[i / 2u].word, others[i / 2u].value);
		if (i % 2u == 0u) {
			CHECK(xrdc_start() == 0 && unlocks == 1);
			CHECK(fault == CORE2_FAULT_TABLE && fault_reg == ADDRESS(others[i / 2u].word));
		} else {
			unlock_rows();
			set(AT(CR), XRDC_CR_GVLD_MASK);
			writes_in_force = 0;
			CHECK(xrdc_start() == 1 && unlocks == 0 && whole_table() && !half_table && writes_in_force == 0);
			CHECK(may(CM7_2, XRDC_SRAM_1 - 4u) == NOTHING && may(CM7_2, 0x40080000u) == NOTHING);
		}
		CHECK(locked_writes == 0);
	}
	power_on();
	log_refusal(0u, 17u, 0x40278000u, 0u);
	log_sticks = 1;
	CHECK(xrdc_start() == 0 && fault == CORE2_FAULT_LOG && fault_reg == ADDRESS(AT(DERRLOC)));
	power_on(); /* every domain's refusals go, and each is CM7_0's to clear in that domain only */
	for (uint32_t domain = 0; domain < XRDC_DERRLOC_COUNT; domain++) log_refusal(domain, 1u, XRDC_SRAM_0, 0u);
	CHECK(xrdc_start() == 1 && refused_to() == 0u && cm7_0_is == 0u && lost == 0 && interruptible == 0);
	power_on(); /* CM7_0 does not get into another domain, so what is logged there stays */
	log_refusal(2u, 1u, XRDC_SRAM_0, 0u);
	stuck = 1;
	CHECK(xrdc_start() == 0 && fault == CORE2_FAULT_LOG && fault_reg == ADDRESS(AT(DERRLOC) + 2u) && g_host_primask == 0u);
}

/* CM7_2's word that it was refused is held against the log, which is then empty and watched */
static void test_the_proof(void) {
	power_on();
	CHECK(xrdc_start() == 1);
	fault = CORE2_FAULT_UNPROVEN;
	log_refusal(1u, 1u, XRDC_SRAM_1 - 4u, 0u);
	log_refusal(1u, 3u, XCORE_BASE + 0x800u, 0u); /* read ahead, before its MPU was on */
	xrdc_proven();
	CHECK(fault == 0u && g_host_irq && held[AT(DERRLOC) + 1u] == 0u);

	power_on(); /* nothing refused: the controller did not see that read */
	CHECK(xrdc_start() == 1);
	xrdc_proven();
	CHECK(fault == CORE2_FAULT_LOG && fault_reg == ADDRESS(AT(DERRLOC) + 1u) && !g_host_irq);

	power_on();
	CHECK(xrdc_start() == 1);
	log_refusal(1u, 1u, XRDC_SRAM_1 - 4u, 0u);
	log_sticks = 1;
	xrdc_proven();
	CHECK(fault == CORE2_FAULT_LOG && !g_host_irq);
}

static uint32_t rec[CRASH_WORDS];
static void interrupt(void) {
	if (setjmp(reset) == 0) XRDC_IRQHandler();
}

/* the table in force and CM7_2's proof taken */
static void held_core2(void) {
	power_on();
	CHECK(xrdc_start() == 1);
	log_refusal(1u, 1u, XRDC_SRAM_1 - 4u, 0u);
	xrdc_proven();
}

/* the record says that the chip refused an access, and what it says of the program */
static int says(uint32_t core, uint32_t address, uint32_t access, uint32_t pc) {
	return crash_read(core, rec) && rec[CRASH_W_EXCEPTION] == CRASH_REFUSED && rec[CRASH_W_ADDRESS] == address
		&& rec[CRASH_W_HFSR] == access && rec[CRASH_W_PC] == pc;
}

/* what was refused to somebody else while CM7_2 started is not cleared with CM7_2's proof */
static void test_a_refusal_before_the_proof(void) {
	power_on();
	CHECK(xrdc_start() == 1);
	log_refusal(2u, 3u, XCORE_BASE, 0x800u);
	log_refusal(1u, 1u, XRDC_SRAM_1 - 4u, 0u);
	if (setjmp(reset) == 0) xrdc_proven();
	CHECK(resets == 1 && says(0u, XCORE_BASE, 0x802u, 0u) && !crash_read(1u, rec));
	CHECK(lost == 0 && interruptible == 0);
}

/* a refused access ends in one record and a restart */
static void test_a_refusal(void) {
	held_core2(); /* DMA's: the log is all there is */
	log_refusal(2u, 1u, 0x20400100u, 0x800u);
	interrupt();
	CHECK(resets == 1 && g_host_stops == 0 && says(0u, 0x20400100u, 0x802u, 0u) && !crash_read(1u, rec));
	CHECK(crash_read(0u, rec) && rec[CRASH_W_COUNT] == 1u && rec[CRASH_W_THREAD] == CRASH_NO_THREAD
		&& rec[CRASH_W_HANDLER] == CRASH_NO_HANDLER);
	interrupt(); /* and once more, before a start has told of it */
	CHECK(says(0u, 0x20400100u, 0x802u, 0u) && rec[CRASH_W_COUNT] == 2u);

	held_core2(); /* CM7_2's: its own record, told whose fault it was */
	log_refusal(1u, 17u, 0x402B8000u, 0x800u);
	log_refusal(0u, 0u, 0x00480100u, 0u); /* it has more to say than CM7_0's read ahead */
	restart_at = 500u;
	interrupt();
	CHECK(resets == 1 && says(1u, 0x402B8000u, 0x801u, 0x00481234u) && rec[CRASH_W_COUNT] == 1u && !crash_read(0u, rec));

	held_core2(); /* and where it writes none */
	log_refusal(1u, 0u, 0x00420000u, 0u);
	interrupt();
	CHECK(resets == 1 && says(1u, 0x00420000u, 1u, 0u) && now >= 1000u && now < 2000u && !crash_read(0u, rec));
	CHECK(cm7_0_is == 0u && lost == 0 && interruptible == 0 && g_host_primask == 0u);

	power_on(); /* one behind CM7_0 that it took no fault for: a debugger's read */
	log_refusal(0u, 16u, 0x400BC000u, 0u);
	g_host_debugged = 1;
	interrupt();
	CHECK(g_host_stops == 1 && resets == 1 && says(0u, 0x400BC000u, 0u, 0u));

	power_on(); /* an interrupt for nothing does not come again */
	g_host_irq = 1;
	interrupt();
	CHECK(resets == 0 && !g_host_irq && fault == CORE2_FAULT_LOG && !crash_read(0u, rec));
}

/* CM7_2 asks for the restart after a crash: refused, or its own */
static void test_core2s_restart(void) {
	power_on();
	CHECK(xrdc_start() == 1);
	log_refusal(1u, 1u, XRDC_SRAM_1 - 4u, 0u); /* its proof, not taken yet: a crash has another reason */
	core2_crashes(1u << 9);
	xrdc_name_crash();
	CHECK(crash_read(1u, rec) && rec[CRASH_W_EXCEPTION] == 3u);

	held_core2();
	xrdc_name_crash();
	CHECK(!crash_read(1u, rec));
	core2_crashes(1u << 9);
	xrdc_name_crash();
	CHECK(crash_read(1u, rec) && rec[CRASH_W_EXCEPTION] == 3u); /* a bus fault that nobody refused */
	log_refusal(1u, 3u, XCORE_BASE, 0x800u);
	core2_crashes(1u << 16);
	xrdc_name_crash();
	CHECK(crash_read(1u, rec) && rec[CRASH_W_EXCEPTION] == 3u); /* an undefined instruction is one */
	core2_crashes(1u << 9);
	xrdc_name_crash();
	CHECK(says(1u, XCORE_BASE, 0x801u, 0x00481234u));
}

/* CM7_0's own bus fault, through crash.c */
static void crashes(uint32_t cfsr) {
	struct crash_regs f = {.cfsr = cfsr, .hfsr = 1u << 30, .bfar = 0x20440010u, .pc = 0x00428000u, .psr = 1u << 24};
	if (setjmp(reset) == 0) crash_record(&f);
}

static void test_core0s_record(void) {
	power_on();
	crashes(1u << 9 | 1u << 15); /* nothing in the log: a bus fault that nobody refused */
	CHECK(resets == 1 && crash_read(0u, rec) && rec[CRASH_W_EXCEPTION] == 3u && rec[CRASH_W_HFSR] == 1u << 30);
	log_refusal(0u, 1u, 0x20440010u, 0x800u);
	*(uint32_t *)(uintptr_t)&g_host_mc_me.PRTN1_COFB0_STAT = 0u;
	crashes(1u << 10); /* no clock: its registers would fault */
	CHECK(crash_read(0u, rec) && rec[CRASH_W_EXCEPTION] == 3u);
	*(uint32_t *)(uintptr_t)&g_host_mc_me.PRTN1_COFB0_STAT = MC_ME_PRTN1_COFB0_STAT_BLOCK30_MASK;
	log_refusal(0u, 3u, XCORE_SAT_BASE, 0u);
	crashes(1u << 10); /* a write, refused after the core went on: the log knows the address */
	CHECK(says(0u, 0x20440010u, 0x800u, 0x00428000u) && rec[CRASH_W_CFSR] == 1u << 10 && rec[CRASH_W_COUNT] == 3u);
	/* a fault whose address the core knows is that refusal or none: the core read ahead, too */
	log_refusal(0u, 0u, 0x00480100u, 0u);
	log_refusal(0u, 1u, 0x20440000u, 0x800u); /* a line is read from its start */
	crashes(1u << 9 | 1u << 15);
	CHECK(says(0u, 0x20440000u, 0x800u, 0x00428000u));
	log_refusal(0u, 1u, 0x20440030u, 0x800u);
	crashes(1u << 9 | 1u << 15);
	CHECK(crash_read(0u, rec) && rec[CRASH_W_EXCEPTION] == 3u && rec[CRASH_W_ADDRESS] == 0x20440010u);
	crashes(1u << 16);
	CHECK(crash_read(0u, rec) && rec[CRASH_W_EXCEPTION] == 3u);
}
_Static_assert(CRASH_ACCESS_WRITE == XRDC_DERR_W1_ERW_MASK && CRASH_ACCESS_WHO == XRDC_DERR_W1_EDID_MASK,
	"the record's word is the controller's");

int main(void) {
	uintptr_t page = CRASH_ADDR & ~0xFFFu;
	int how = MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED_NOREPLACE;
	if (mmap((void *)page, 0x1000u, PROT_READ | PROT_WRITE, how, -1, 0) != (void *)page) {
		perror("the crash records' memory");
		return 1;
	}
	test_a_start();
	test_a_table_that_does_not_hold();
	test_the_chips_own_slots();
	test_a_table_found_there();
	test_the_proof();
	test_a_refusal_before_the_proof();
	test_a_refusal();
	test_core2s_restart();
	test_core0s_record();
	if (!failed) printf("xrdc_host: ok\n");
	return failed;
}
