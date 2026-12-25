/* boards/common/ioc_pool.c — the cross-thread signal cells of a ThreadX image (ioc.h): every scalar
 * signal two threads of one core share rides one, so it crosses without a lock (the blobly IOC
 * invariant). A bus->app rx signal decoded by the comm thread, an app->bus signal it encodes,
 * persist staging, a parameter, the io thread's points, a signal a [display] screen reads. V can't
 * express the atomics, so generated code calls these by cell index; loom2v wires which index carries
 * which signal, and links this file into an image that has one.
 *
 * The pool is exactly the node's: gen/ioc_cells.h says how many cells carry one word (the first
 * IOC_ONE_N, 5 bytes each) and how many carry two (the IOC_TWO_N after them, 28 bytes each). A
 * thousand one-word signals are 5 KB, and a node with nineteen pays for nineteen. A one-word cell
 * carries `a` alone; loom2v refuses to generate a publish whose `b` it would lose.
 *
 * Every index the generated code passes is in range by construction; one that is not is dropped. */
#include "ioc.h"
#include "ioc_cells.h"

static volatile uint32_t g_ioc_word[IOC_ONE_N];      /* the values... */
static volatile unsigned char g_ioc_set[IOC_ONE_N];  /* ...and whether each was ever published */

typedef struct {
	volatile uint32_t mem[3u * IOC_STRIDE(sizeof(sig_t)) / 4u];
	ioc_ctl_t ctl;
} ioc_two_t;
static ioc_two_t g_ioc_two[IOC_TWO_N];

/* Before any thread runs. The one-word cells start as .bss leaves them: zero, never published. */
void ioc_pool_init(void)
{
	for (int i = 0; i < IOC_TWO_N; i++)
		ioc_tri_init(&g_ioc_two[i].ctl, g_ioc_two[i].mem, sizeof(sig_t));
}

void ioc_pub(int i, unsigned a, unsigned b)
{
	if (i < 0)
		return;
	if (i < IOC_ONE_N) {
		ioc_word_put(&g_ioc_word[i], &g_ioc_set[i], a);
	} else if (i - IOC_ONE_N < IOC_TWO_N) {
		sig_t v = { a, b };
		ioc_two_t *c = &g_ioc_two[i - IOC_ONE_N];
		ioc_tri_put(&c->ctl, c->mem, sizeof v, &v);
	}
}

/* ioc_get_ever — the ever-published gate (docs/io.md, REQ-IO-009; REQ-COM-011): returns 1 once
 * the cell has EVER been published; `a` and `b` always get the latest value. Until then the io
 * thread keeps the driver-established init on an output pin, an FB handler keeps an input port's
 * declared default (a zero cell is not a sample), and a comm-thread producer sends its frame's
 * initial payload. ioc_get latches it too, so a plain read of a cell (a DID refresh on the comm
 * thread) cannot use up the one publish the gate is waiting for (emb#150). */
int ioc_get_ever(int i, unsigned *a, unsigned *b)
{
	sig_t v = { 0, 0 };
	int ever = 0;
	if (i >= 0 && i < IOC_ONE_N) {
		ever = ioc_word_get(&g_ioc_word[i], &g_ioc_set[i], &v.a);
	} else if (i >= IOC_ONE_N && i - IOC_ONE_N < IOC_TWO_N) {
		ioc_two_t *c = &g_ioc_two[i - IOC_ONE_N];
		ever = ioc_tri_get(&c->ctl, c->mem, sizeof v, &v);
	}
	*a = v.a;
	*b = v.b;
	return ever;
}

void ioc_get(int i, unsigned *a, unsigned *b)
{
	(void)ioc_get_ever(i, a, b);
}
