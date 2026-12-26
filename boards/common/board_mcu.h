/* board_mcu.h — the part's CMSIS device header, for shared C that touches the core's own
 * registers (NVIC, SCB, DWT) or a peripheral by its header name. The board's board.mk names the
 * part (BOARD_DEFS) and the include path (CMSIS): ST's family dispatcher for an STM32H7, hal_nxp's
 * headers for the S32K358, the core's own for the simulated board. */
#ifndef BLOBLY_BOARD_MCU_H
#define BLOBLY_BOARD_MCU_H

#if defined(S32K358)
#include "S32K358.h"
/* hal_nxp's S32K358_COMMON.h states the core's features but not its revision: the part reads
 * CPUID 0x411FC272, r1p2 (docs/s32k358.md) */
#ifndef __CM7_REV
#define __CM7_REV 0x0102U
#endif
#include "core_cm7.h"
#elif defined(BLOB_LINUX)
#include "linux_mcu.h" /* boards/linux: no such registers */
#elif defined(MPS2_AN500)
#include "mps2_an500.h"
#include "core_cm7.h"
#else
#include <stm32h7xx.h> /* CMSIS family dispatcher (build sets -DSTM32H72x/H75x); no HAL */
#endif

#endif
