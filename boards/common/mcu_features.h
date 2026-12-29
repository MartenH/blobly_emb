/* mcu_features.h — what the MCU's core can do that shared C chooses an implementation by. The part's
 * board.mk states each feature once, as a make variable that BOARD_DEFS hands to every compile;
 * this header is where shared code reads it, and where a target that states none stops.
 *
 *   MCU_EXCLUSIVES   1: load/store-exclusive (LDREX/STREX) makes a read-modify-write atomic between
 *                       the threads and handlers of ONE core. Never a claim about two cores.
 *                    0: the part does not support them; shared code masks interrupts instead, and
 *                       scripts/check_exclusives.sh refuses an image of it that holds one.
 *
 * There is no default: a part left unstated would get code its manual may rule out, or a masked
 * path nobody chose. A host build needs none of this and uses the compiler's atomics. */
#ifndef BLOBLY_MCU_FEATURES_H
#define BLOBLY_MCU_FEATURES_H

#if defined(__ARM_ARCH_7EM__)
#if !defined(MCU_EXCLUSIVES)
#error "MCU_EXCLUSIVES is not stated: set it to 1 or 0 in the board's board.mk (boards/common/mcu_features.h)"
#elif MCU_EXCLUSIVES != 0 && MCU_EXCLUSIVES != 1
#error "MCU_EXCLUSIVES is 1 or 0 (boards/common/mcu_features.h)"
#endif
#endif

/* MCU_RMW_MASKED: a read-modify-write of one cell runs with interrupts masked, for want of
 * exclusives. Otherwise it is the compiler's atomic: LDREX/STREX on a Cortex-M. */
#if defined(__ARM_ARCH_7EM__) && !MCU_EXCLUSIVES
#define MCU_RMW_MASKED 1
#else
#define MCU_RMW_MASKED 0
#endif

#endif
