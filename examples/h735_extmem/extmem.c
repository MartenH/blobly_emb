/* Tests the H735-DK's external memories and leaves the result in g_extmem (README.md). */
#include <stdint.h>
#include <stm32h735xx.h>
#include "board.h"
#include "hyperram.h"
#include "norflash.h"

#define TEST_BLOCK (NORFLASH_SIZE - NORFLASH_BLOCK) /* the only block the test writes: the last */
#define DONE_MAGIC 0x444F4E45u                      /* 'DONE' */

/* bench_test.sh reads these as 32-bit words, in this order. A check is 1 passed, 0 failed or not
 * reached. */
volatile struct {
	uint32_t done;
	uint32_t ram_init, ram_words, ram_bytes; /* driver self-test; all 16 MB; narrow writes */
	uint32_t ram_write_kbs, ram_read_kbs;
	uint32_t nor_id;
	uint32_t nor_init, nor_erase, nor_program, nor_reinit;
	uint32_t nor_erase_us, nor_program_us, nor_read_kbs;
} g_extmem;

static uint32_t mix(uint32_t i) {
	return (i * 2654435761u) ^ (i >> 7);
}

static uint32_t kb_per_s(uint32_t bytes, uint64_t us) {
	return (uint32_t)((uint64_t)bytes * 1000u / (us ? us : 1u));
}

/* every word of the part, with a pattern and then its complement: each bit holds both values */
static int ram_words(void) {
	volatile uint32_t *m = (volatile uint32_t *)HYPERRAM_BASE;
	const uint32_t words = HYPERRAM_SIZE / 4u;
	for (uint32_t pass = 0; pass < 2u; pass++) {
		const uint32_t inv = pass ? 0xFFFFFFFFu : 0u;
		uint64_t t0 = board_now_us();
		for (uint32_t i = 0; i < words; i++) m[i] = mix(i) ^ inv;
		uint64_t t1 = board_now_us();
		uint32_t bad = 0;
		for (uint32_t i = 0; i < words; i++) bad |= m[i] ^ mix(i) ^ inv;
		g_extmem.ram_write_kbs = kb_per_s(HYPERRAM_SIZE, t1 - t0);
		g_extmem.ram_read_kbs = kb_per_s(HYPERRAM_SIZE, board_now_us() - t1);
		if (bad) return 0;
	}
	return 1;
}

/* a byte or halfword write must leave the rest of its word alone (the bus masks by RWDS). The
 * barriers keep the core from merging it with the word write before it. */
static int ram_bytes(void) {
	volatile uint32_t *w = (volatile uint32_t *)HYPERRAM_BASE;
	for (uint32_t b = 0; b < 4u; b++) {
		*w = 0xFFFFFFFFu;
		__DSB();
		((volatile uint8_t *)w)[b] = 0x00u;
		__DSB();
		if (*w != ~(0xFFu << (b * 8u))) return 0;
	}
	for (uint32_t h = 0; h < 2u; h++) {
		*w = 0u;
		__DSB();
		((volatile uint16_t *)w)[h] = 0xFFFFu;
		__DSB();
		if (*w != 0xFFFFu << (h * 16u)) return 0;
	}
	return 1;
}

static uint32_t g_page[1024]; /* 4 KB, programmed over the block */

static int nor_holds_pattern(void) {
	const volatile uint32_t *m = (const volatile uint32_t *)(NORFLASH_BASE + TEST_BLOCK);
	uint32_t bad = 0;
	uint64_t t0 = board_now_us();
	for (uint32_t i = 0; i < NORFLASH_BLOCK / 4u; i++) bad |= m[i] ^ mix(i);
	g_extmem.nor_read_kbs = kb_per_s(NORFLASH_BLOCK, board_now_us() - t0);
	return bad == 0u;
}

static int nor_program(void) {
	uint64_t t0 = board_now_us();
	for (uint32_t off = 0; off < NORFLASH_BLOCK; off += sizeof g_page) {
		for (uint32_t i = 0; i < 1024u; i++) g_page[i] = mix(off / 4u + i);
		if (norflash_program(TEST_BLOCK + off, (const uint8_t *)g_page, sizeof g_page) != 0) return 0;
	}
	g_extmem.nor_program_us = (uint32_t)(board_now_us() - t0);
	return nor_holds_pattern();
}

static void nor_test(void) {
	g_extmem.nor_init = norflash_init() == 0;
	g_extmem.nor_id = norflash_id;
	if (!g_extmem.nor_init) return;
	uint64_t t0 = board_now_us();
	g_extmem.nor_erase = norflash_erase(TEST_BLOCK) == 0;
	g_extmem.nor_erase_us = (uint32_t)(board_now_us() - t0);
	if (!g_extmem.nor_erase) return;
	g_extmem.nor_program = nor_program();
	/* again, from 8-line DTR: what a reset of the MCU alone leaves the part in */
	g_extmem.nor_reinit = norflash_init() == 0 && nor_holds_pattern();
}

void extmem_entry(void) {
	board_clock_init();
	board_timebase_init();
	g_extmem.ram_init = hyperram_init() == 0;
	if (g_extmem.ram_init) {
		g_extmem.ram_words = ram_words();
		g_extmem.ram_bytes = ram_bytes();
	}
	nor_test();
	g_extmem.done = DONE_MAGIC;
	for (;;) {
	}
}
