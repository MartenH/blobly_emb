/* mu2.h — how CM7_2 interrupts CM7_0: message unit 2, whose side A CM7_0 uses and whose side B CM7_2 does
 * ([HAL] S32K358_MU.h:115-121). What the unit has is in its PAR, read on the chip (0x03010404): ONE
 * general-purpose request, and four transmit registers, each with a receive register on the other side. The
 * header names 32 requests, but bits past the first do not take a write.
 *
 * The doorbell is the request. Side B raises it (GCR.GIR0), side A finds it pending (GSR.GIP0) and is
 * interrupted where it enabled it (GIER.GIE0), on MU_A_2_IRQn (204). Side A clears it by writing a 1 to
 * GSR.GIP0, and only then does GIR0 read 0 again: until it does, raising it once more changes nothing.
 *
 * What CM7_2 asks once is a transmit register each: a write of TRn fills side A's RRn (RSR.RFn), which
 * interrupts where side A enabled it (RCR.RIEn), on MU_A_1_IRQn (203). Side A empties it by reading RRn, and
 * TSR.TEn says so on side B. What the word holds says nothing.
 *
 * Each side has registers of its own, in a peripheral slot of its own, so each core reaches one side and
 * not the other (mpu_map.h). MSCM's core-to-core interrupts have no such line between the cores: the same
 * registers route every interrupt of the chip.
 *
 * CM7_0 opens both sides' clocks before it starts CM7_2 (board_core2_open) and handles both interrupts in
 * xcore_release.c. docs/s32k358.md lists what the bench has shown. */
#ifndef BLOBLY_S32K358_MU2_H
#define BLOBLY_S32K358_MU2_H

#include "board_mcu.h"

/* the transmit registers CM7_2 asks by */
#define MU2_RESTART 1u /* the restart of the chip, which only CM7_0 can do (sys_reset.c) */
#define MU2_GUARDED 2u /* CM7_2 was refused the read that it may not do, and waits (xrdc.c) */

#ifdef BOARD_SATELLITE
/* A buffer of a shared pool moved (doorbell.c). What this core wrote before it is in memory before the
 * request is seen. */
static inline void mu2_ring(void) {
	__asm__ volatile("dsb" ::: "memory");
	IP_MU_2__MUB->GCR = MU_GCR_GIR0_MASK;
	__asm__ volatile("dsb" ::: "memory");
}

/* The same of what CM7_2 asks. One asked before and not taken yet stands, and is not asked again. */
static inline void mu2_ask(uint32_t what) {
	__asm__ volatile("dsb" ::: "memory");
	if ((IP_MU_2__MUB->TSR & (1u << what)) != 0u) IP_MU_2__MUB->TR[what] = 1u;
	__asm__ volatile("dsb" ::: "memory");
}

/* CM7_0 has taken what was asked */
static inline int mu2_taken(uint32_t what) { return (IP_MU_2__MUB->TSR & (1u << what)) != 0u; }
#endif

#endif
