/* irq_mask.h — hold this core's interrupts off, and put back what was: PRIMASK on a board, the
 * interrupt flag of the ThreadX port on the PC's board (boards/linux, osal/txport_linux). And the
 * number of the exception running: 15 is the tick, 16 + n interrupt n, 0 none. */
#ifndef BLOBLY_IRQ_MASK_H
#define BLOBLY_IRQ_MASK_H

#if defined(__arm__)

static inline unsigned irq_mask(void)
{
    unsigned prim;
    __asm__ volatile("mrs %0, primask; cpsid i" : "=r"(prim) : : "memory");
    return prim;
}

static inline void irq_restore(unsigned prim)
{
    __asm__ volatile("msr primask, %0" : : "r"(prim) : "memory");
}

static inline unsigned irq_active(void)
{
    unsigned v;
    __asm__ volatile("mrs %0, ipsr" : "=r"(v));
    return v & 0x1FFu;
}

#else

#include "tx_api.h"
#include "tx_linux.h"

static inline unsigned irq_mask(void) { return _tx_linux_int_disable(); }
static inline void irq_restore(unsigned was) { _tx_linux_int_restore(was); }
static inline unsigned irq_active(void) { return (unsigned)_tx_linux_vector; }

#endif
#endif
