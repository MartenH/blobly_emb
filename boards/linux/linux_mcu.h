/* linux_mcu.h — what board_mcu.h gives shared C that asks for the core's profiling counters
 * (shell_glue.c, `bmc`): a DWT that says it has none. */
#ifndef BLOBLY_LINUX_MCU_H
#define BLOBLY_LINUX_MCU_H

#include <stdint.h>

typedef struct {
	uint32_t CTRL, CYCCNT, CPICNT, EXCCNT, SLEEPCNT, LSUCNT, FOLDCNT, DEMCR;
} linux_dwt_t;
#define DWT_CTRL_NOPRFCNT_Msk       (1u << 24)
#define DWT_CTRL_CYCCNTENA_Msk      1u
#define DWT_CTRL_CPIEVTENA_Msk      (1u << 17)
#define DWT_CTRL_EXCEVTENA_Msk      (1u << 18)
#define DWT_CTRL_SLEEPEVTENA_Msk    (1u << 19)
#define DWT_CTRL_LSUEVTENA_Msk      (1u << 20)
#define DWT_CTRL_FOLDEVTENA_Msk     (1u << 21)
#define CoreDebug_DEMCR_TRCENA_Msk  (1u << 24)

static linux_dwt_t linux_dwt = {.CTRL = DWT_CTRL_NOPRFCNT_Msk};
#define DWT       (&linux_dwt)
#define CoreDebug (&linux_dwt)

#endif
