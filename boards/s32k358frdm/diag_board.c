/* boards/s32k358frdm/diag_board.c — the S32K358's board seam of a node's diagnostic server
 * (boards/common/diag_board.c is the STM32 boards', and says what each function is for).
 *
 * SecurityAccess and Authentication have NO SEED on this board: the part's entropy source is its
 * HSE subsystem, whose firmware is not installed (docs/s32k358.md). diag_sa_init reports no
 * generator and diag_sa_seed draws nothing, so the server answers a 0x27 seed request with
 * conditionsNotCorrect and a 0x29 challenge request with challengeCalculationFailed; a seed is
 * never faked. */
#include <stdint.h>

int diag_sa_init(void) {
	return 0;
}

/* weak, as the STM32 boards': an HSM replaces it */
__attribute__((weak)) int diag_sa_seed(uint8_t *out, int n) {
	(void)out;
	(void)n;
	return 0;
}

/* diag_io_ok: weak and accepting, the shared default */
#include "diag_io_ok.h"
