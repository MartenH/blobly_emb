/* osal_cells.c — the signal cells of a host program: the BOARDS' code, compiled here, so a value
 * crosses the PC's threads through what carries it between a board's. A board's pool is sized to its
 * node (gen/ioc_cells.h); this one is one size for every host program, and tools/ecumodel cells.v
 * holds the same two numbers, by which loom2v refuses a node that needs more. Its own file, because
 * ioc.h's sig_t is also a name of the system's <signal.h>, which osal_native.c's headers bring. */
#include "osal_native.h"

/* GCC's memory-order macros, when nothing else supplied them. This file uses the __atomic_*
 * builtins, whose orders normally arrive with the system <stdatomic.h>; TinyCC ships no
 * __ATOMIC_* macros of its own (vlib/sync/stdatomic/tcc_compat_restore.h says so), so a
 * translation unit that also pulls V's stdatomic compat headers — any image whose V code
 * imports sync.stdatomic, e.g. a traced ECU — loses them and fails with '__ATOMIC_RELAXED'
 * undeclared. The values are C11's memory_order numbering, which the builtins share. */
#ifndef __ATOMIC_RELAXED
#define __ATOMIC_RELAXED 0
#endif
#ifndef __ATOMIC_ACQUIRE
#define __ATOMIC_ACQUIRE 2
#endif
#ifndef __ATOMIC_RELEASE
#define __ATOMIC_RELEASE 3
#endif
#ifndef __ATOMIC_ACQ_REL
#define __ATOMIC_ACQ_REL 4
#endif
#ifndef __ATOMIC_SEQ_CST
#define __ATOMIC_SEQ_CST 5
#endif

#define CELLS_PAGE 4096
#define IOCB_N 4096
#define IOCB_MEM_BYTES 245760
#define IOCB_PLACE __attribute__((aligned(CELLS_PAGE)))
#include "../boards/common/iocb.c"

/* The pool's two arrays are whole pages, so blob_ioc_shared_init can put them in shared memory. */
_Static_assert(sizeof(g_iocb) % CELLS_PAGE == 0 && sizeof(g_iocb_mem) % CELLS_PAGE == 0, "whole pages");

void blob_cells_each(void (*share)(void *, size_t))
{
	share(g_iocb, sizeof(g_iocb));
	share((void *)g_iocb_mem, sizeof(g_iocb_mem));
}
