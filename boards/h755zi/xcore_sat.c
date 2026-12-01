/* xcore_sat.c — the satellite (CM4) half of the owner -> satellite signals (xcore.h, the
 * owner-written window). The reader state is the caller's: st[0] the owner nonce it was filled
 * under, st[1] the xioc_n read sequence, st[2..] the last-good lanes. Plain loads and barriers
 * only (xioc.h), so the host test runs it. */
#include <stdint.h>
#include "xcore.h"
#include "xioc.h"
#include "xcore_gen.h"

static void down_reset(uint32_t words, uint32_t *st) {
	st[1] = 0u;
	for (uint32_t i = 0; i < words; i++) {
		st[2u + i] = 0u;
	}
}

/* read one owner-written channel behind the window's gate. 1 = the lanes hold a value the owner
 * published in its current boot; 0 = default, lanes zero */
static int gated_read(xioc_n_t *ch, uint32_t words, uint32_t *st) {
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
	(void)xioc_n_read(ch, &st[1], &st[2], words);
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
	return gated_read((xioc_n_t *)(uintptr_t)(XCORE_OW_CH_ADDR + off), words, st);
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
	return gated_read((xioc_n_t *)(uintptr_t)XCORE_OW_LIFE_ADDR, XCORE_LIFE_CMD_WORDS, st);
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
	xioc_n_write(life_ack(core), lanes);
}

/* this core's total busy share (basis points, 0.01 %; -1 = not measurable) into its XCORE_BUSY_ADDR slot with
 * the next publish count, which the owner reads (xcore_owner.c) — one writer per slot, this core */
void xcore_busy_pub(int core, int bp) {
	static uint32_t n;
	if (core < 0 || core >= 8)
		return;
	n++;
	if ((n & 0xFFFFu) == 0u)
		n++; /* 0 is the owner's 'never published' */
	uint32_t v = (bp < 0 ? 0xFFFFu : (uint32_t)bp & 0xFFFFu) | (n << 16);
	XIOC_ST((volatile uint32_t *)(uintptr_t)XCORE_BUSY_ADDR + core, v);
}
