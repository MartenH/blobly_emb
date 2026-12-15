/* keep.c — the keep cell: what a [[signal]] retain holds, kept across a reset and lost at power-on
 * (docs/nvm.md). The board's bootmap.h says where (KEEP_ADDR, KEEP_WORDS), in RAM a
 * system reset leaves alone. Each retained signal has a slot at the word offset the generator gives
 * it: [magic, id, its words, check], the id naming the signal and its fields so a slot another
 * image left is not read as this one. Linked by gen/loom_build.mk (LOOM_GLUE_SRCS) into a node
 * that retains a signal.
 *
 *   keep_save — the signal's words after its writer's activation; the slot is written only when
 *               they change, its magic cleared while it is, so a reset then keeps nothing.
 *   keep_load — the words before the first activation, copied only from a slot whose magic, id
 *               and check hold; else nothing is copied and the signal starts at its default. */
#include <stdint.h>
#include "bootmap.h"

#if !defined(KEEP_ADDR) || !defined(KEEP_WORDS)
#error "[[signal]] retain: this board's bootmap.h names no keep cell (KEEP_ADDR, KEEP_WORDS)"
#endif

#define KEEP_MAGIC 0x5045454Bu /* 'KEEP' */

static uint32_t keep_check(uint32_t id, const volatile uint32_t *w, uint32_t n) {
	uint32_t c = KEEP_MAGIC ^ id;
	for (uint32_t i = 0; i < n; i++) c = (c << 5 | c >> 27) ^ w[i];
	return ~c;
}

void keep_save(uint32_t off, uint32_t id, const uint32_t *w, uint32_t n) {
	if (off + n + 3u > KEEP_WORDS) return;
	volatile uint32_t *c = (volatile uint32_t *)KEEP_ADDR + off;
	uint32_t i = 0;
	if (c[0] == KEEP_MAGIC && c[1] == id) {
		while (i < n && c[2 + i] == w[i]) i++;
		if (i == n) return;
	}
	c[0] = 0;
	__asm__ volatile("dsb" ::: "memory");
	c[1] = id;
	for (i = 0; i < n; i++) c[2 + i] = w[i];
	c[2 + n] = keep_check(id, w, n);
	__asm__ volatile("dsb" ::: "memory");
	c[0] = KEEP_MAGIC;
	__asm__ volatile("dsb" ::: "memory");
}

void keep_load(uint32_t off, uint32_t id, uint32_t *w, uint32_t n) {
	if (off + n + 3u > KEEP_WORDS) return;
	const volatile uint32_t *c = (const volatile uint32_t *)KEEP_ADDR + off;
	if (c[0] != KEEP_MAGIC || c[1] != id || c[2 + n] != keep_check(id, c + 2, n)) return;
	for (uint32_t i = 0; i < n; i++) w[i] = c[2 + i];
}
