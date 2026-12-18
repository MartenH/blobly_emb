/* boards/s32k358frdm/diag_board.c — the S32K358's board seam of a node's diagnostic server
 * (boards/common/diag_board.c is the STM32 boards', and says what each function is for).
 *
 * SecurityAccess and Authentication have NO SEED on this board: the part's entropy source is its
 * HSE subsystem, whose firmware is not installed (docs/s32k358.md). diag_sa_init reports no
 * generator and diag_sa_seed draws nothing, so the server answers a 0x27 seed request with
 * conditionsNotCorrect and a 0x29 challenge request with challengeCalculationFailed; a seed is
 * never faked. */
#include <stdint.h>
#include "board_mcu.h"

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

/* diag_sys_reset: a functional reset asked of MC_ME, as RTD's Power driver asks it: the mode
 * (MODE_CONF.FUNC_RST), the update bit, then the key and its inverse ([HALC] Clock_Ip_Specific.c's
 * key pair, which board.c's partition updates use too). Not the core's SYSRESETREQ, which this
 * part does not act on: an image that wrote AIRCR on the bench ran on in the loop below
 * (docs/s32k358.md). Called once the 0x11 answer has left the controller. Never returns. */
void diag_sys_reset(void) {
	__asm__ volatile("cpsid i" ::: "memory");
	IP_MC_ME->MODE_CONF = MC_ME_MODE_CONF_FUNC_RST_MASK;
	IP_MC_ME->MODE_UPD = MC_ME_MODE_UPD_MODE_UPD_MASK;
	IP_MC_ME->CTL_KEY = MC_ME_CTL_KEY_KEY(0x5AF0u);
	IP_MC_ME->CTL_KEY = MC_ME_CTL_KEY_KEY(0xA50Fu);
	for (;;) {
	}
}
