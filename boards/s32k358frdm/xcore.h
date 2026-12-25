/* xcore.h — the memory the S32K358's two cores share: SRAM_2 (0x20480000, 256 KB; plan D3, D16),
 * reachable from CM7_0 (the owner) and CM7_2 (the satellite). The layout is boards/common/xcore_map.h, in
 * the first 64 KB; the rest is unused but for the boot cells at its end (bootmap.h).
 *
 * What differs from the H755:
 *  - CM7_2 does not run until CM7_0 starts it (board_core2_start), and a reset stops it again, so
 *    the clock release is never waited on for long. It is kept, taken once and carrying its identity
 *    as there: SRAM_2 keeps its contents through a functional reset, and the identity is what a
 *    satellite binds to.
 *  - No exclusive (LDREX/STREX) may be used on this part at all, between the cores or within one
 *    (plan D18, scripts/check_exclusives.sh); xioc.h never used one.
 *  - The doorbell is MSCM's core-to-core interrupt 0 (doorbell.c), not a semaphore.
 *  - After a destructive reset CM7_0's reset.S has zeroed the window with the rest of SRAM (its
 *    ECC init) before either core reads it. */
#ifndef BLOBLY_S32K358_XCORE_H
#define BLOBLY_S32K358_XCORE_H

#include <stdint.h>

#define XCORE_BASE 0x20480000u
#define XCORE_SIZE 0x00040000u

#include "xcore_map.h"

#endif
