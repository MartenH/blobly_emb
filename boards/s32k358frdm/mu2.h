/* mu2.h — how CM7_2 interrupts CM7_0: message unit 2, whose side A CM7_0 uses and whose side B CM7_2 does
 * ([HAL] S32K358_MU.h:115-121). A flag that side B raises (GCR.GIRn) is pending at side A (GSR.GIPn) and
 * interrupts there where side A enabled it (GIER.GIEn), on the NVIC line of side A's general-purpose
 * flags (MU_A_2_IRQn, 204). Side A clears it by writing a 1 to GSR.GIPn, and only then does GIRn read 0
 * again: until it does, raising the flag once more changes nothing.
 *
 * Each side has registers of its own, in a peripheral slot of its own, so each core reaches one side and
 * not the other (mpu_map.h). MSCM's core-to-core interrupts have no such line between the cores: the same
 * registers route every interrupt of the chip.
 *
 * CM7_0 opens both sides' clocks before it starts CM7_2 (board_core2_open) and handles the interrupt in
 * xcore_release.c. Not run on the chip yet: docs/s32k358.md lists what the bench has to show. */
#ifndef BLOBLY_S32K358_MU2_H
#define BLOBLY_S32K358_MU2_H

#include "board_mcu.h"

#define MU2_DOORBELL 0u /* a buffer of a shared pool moved (doorbell.c) */
#define MU2_RESTART 1u  /* CM7_2 asks for the restart of the chip, which only CM7_0 can do (sys_reset.c) */
#define MU2_GUARDED 2u  /* CM7_2 was refused the read that it may not do (xrdc.c) */

#ifdef BOARD_SATELLITE
/* what this core wrote before it is in memory before the flag is seen */
static inline void mu2_raise(uint32_t flag) {
	__asm__ volatile("dsb" ::: "memory");
	IP_MU_2__MUB->GCR |= 1u << flag;
	__asm__ volatile("dsb" ::: "memory");
}
#endif

#endif
