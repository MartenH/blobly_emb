/* boards/common/iocb.c — the byte-IOC pool: the struct-bearing twin of ioc_pool.c's scalar cells,
 * for the eth signals (SOME/IP and beyond), the checked received signals, the fault and routine
 * cells and the signals between FBs on two threads (one cell a reader thread where wider than a word). A pool of wait-free channels (boards/common/ioc.h) the generator assigns by index; V,
 * which can't express the atomics, publishes and reads whole structs through it. loom2v wires which
 * index carries which struct (fn C.iocb_*) and sizes the pool to them (gen/ioc_cells.h: IOCB_N
 * cells, IOCB_MEM_BYTES of storage), so this file is the same for every node. A cell of one word
 * is 8 bytes, a wider one 8 and three slots of its size. A host program compiles this file too
 * (osal/osal_cells.c), so its threads exchange signals by the same code. */
#include <stdint.h>
#include "ioc.h"
#ifndef IOCB_N /* osal/osal_cells.c, the host's build of this file, brings its own pool */
#include "ioc_cells.h"
#endif
#ifndef IOCB_PLACE
#define IOCB_PLACE /* where the pool lies: the host aligns it to pages, to share it with a fork */
#endif

/* a cell's storage: its word, or the triple buffer's control bytes and slots (loom2v
 * iocb_mem_bytes) */
#define IOCB_MEM(size) ((size) <= IOC_WORD ? 4u : 4u + 3u * IOC_STRIDE(size))

typedef struct {
	uint16_t at;                 /* the word of g_iocb_mem its storage starts at */
	unsigned char size;          /* one struct's bytes, below 128; else IOCB_LARGE and their high bits */
	volatile unsigned char seen; /* a one-word cell's published flag; a large one's low size bits */
} iocb_t;
#define IOCB_LARGE 0x80u
_Static_assert(sizeof(iocb_t) == 4u && sizeof(ioc_ctl_t) == 4u, "a cell's bookkeeping is 4 bytes");
_Static_assert(IOC_MAX < 0x8000, "iocb_t holds 15 bits of size");
_Static_assert(IOCB_MEM_BYTES / 4u <= 0xFFFFu, "iocb_t.at is 16 bits");

static iocb_t g_iocb[IOCB_N] IOCB_PLACE;
static volatile uint32_t g_iocb_mem[IOCB_MEM_BYTES / 4u] IOCB_PLACE;
static uint32_t g_iocb_used; /* words of it handed out */

static inline ioc_ctl_t *iocb_ctl(const iocb_t *c)
{
	return (ioc_ctl_t *)&g_iocb_mem[c->at]; /* its members are bytes, which may alias the word */
}

/* the bytes of one struct; a large cell is never of one word, so its `seen` is free to hold them */
static inline uint16_t iocb_size(const iocb_t *c)
{
	return (c->size & IOCB_LARGE) ? (uint16_t)((c->size & 0x7Fu) << 8 | c->seen) : c->size;
}

/* iocb_cfg gives channel i its storage and starts the protocol. Called from the generated boot()
 * before any thread runs. A pool the generator sized short halts boot, never a silent alias. */
void iocb_cfg(int i, unsigned short size)
{
	uint32_t need = IOCB_MEM(size) / 4u;
	if (i < 0 || i >= IOCB_N || size == 0u || size > IOC_MAX || g_iocb_used + need > IOCB_MEM_BYTES / 4u) {
		for (;;) {
		}
	}
	iocb_t *c = &g_iocb[i];
	c->at = (uint16_t)g_iocb_used;
	c->size = (unsigned char)(size < IOCB_LARGE ? size : IOCB_LARGE | size >> 8);
	c->seen = (unsigned char)(size < IOCB_LARGE ? 0u : size);
	g_iocb_used += need;
	if (size <= IOC_WORD)
		g_iocb_mem[c->at] = 0u;
	else
		ioc_tri_init(iocb_ctl(c), &g_iocb_mem[c->at + 1u], size);
}

void iocb_pub(int i, const void *src)
{
	if (i < 0 || i >= IOCB_N)
		return;
	iocb_t *c = &g_iocb[i];
	if (c->size <= IOC_WORD) {
		uint32_t w;
		ioc_copy_in(&w, src, c->size);
		ioc_word_put(&g_iocb_mem[c->at], &c->seen, w);
	} else {
		ioc_tri_put(iocb_ctl(c), &g_iocb_mem[c->at + 1u], iocb_size(c), src);
	}
}

/* iocb_get_ever — ioc_pool.c's ever-published gate, byte-channel form: the latest struct into
 * `dst` (zeros before the first), 1 once one was ever published. The eth thread's tx gate: a frame
 * whose signals were never published sends nothing (the host bridge's any_ rule). */
int iocb_get_ever(int i, void *dst)
{
	if (i < 0 || i >= IOCB_N)
		return 0;
	iocb_t *c = &g_iocb[i];
	if (c->size <= IOC_WORD) {
		uint32_t w;
		int ever = ioc_word_get(&g_iocb_mem[c->at], &c->seen, &w);
		ioc_copy_out(dst, &w, c->size);
		return ever;
	}
	return ioc_tri_get(iocb_ctl(c), &g_iocb_mem[c->at + 1u], iocb_size(c), dst);
}

void iocb_get(int i, void *dst)
{
	(void)iocb_get_ever(i, dst);
}
