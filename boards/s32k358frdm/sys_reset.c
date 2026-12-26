/* boards/s32k358frdm/sys_reset.c — the restart of the whole chip on the S32K358
 * (boards/common/sys_reset.c is the other boards'): a crash ends in it, and so does a tester's 0x11,
 * once its answer has left the controller. */
#include <stdint.h>
#include "board_mcu.h"
#include "crash.h"
#include "mu2.h"

#ifdef BOARD_SATELLITE
/* diag_sys_reset, in CM7_2's image: asked of CM7_0, since the registers that restart the chip also start
 * and stop cores and clocks, and CM7_2 does not reach them (mpu_map.h). CM7_0 restarts the chip in the
 * interrupt this raises (xcore_release.c), so what this core wrote before, a crash's record, is in
 * memory by then. A CM7_0 that takes no interrupts any more does not answer, and this core waits here.
 * Never returns. */
void diag_sys_reset(void) {
	__asm__ volatile("cpsid i" ::: "memory");
	mu2_raise(MU2_RESTART);
	for (;;) {
	}
}
#else
/* A reset asked of MC_ME, as RTD's Power driver asks it: the mode, the update bit, then the key and its
 * inverse ([HALC] Clock_Ip_Specific.c's key pair, which board.c's partition updates use too). Not the
 * core's SYSRESETREQ, which this part does not act on: an image that wrote AIRCR on the bench ran on in the
 * loop below (docs/s32k358.md). */
static void restart(uint32_t mode) {
	__asm__ volatile("cpsid i" ::: "memory");
	IP_MC_ME->MODE_CONF = mode;
	IP_MC_ME->MODE_UPD = MC_ME_MODE_UPD_MODE_UPD_MASK;
	IP_MC_ME->CTL_KEY = MC_ME_CTL_KEY_KEY(0x5AF0u);
	IP_MC_ME->CTL_KEY = MC_ME_CTL_KEY_KEY(0xA50Fu);
	for (;;) {
	}
}

/* diag_sys_reset: a functional reset, which leaves the RAM alone, the crash records in it too. Never
 * returns. */
void diag_sys_reset(void) { restart(MC_ME_MODE_CONF_FUNC_RST_MASK); }

/* board_unlock (s32k358frdm.h): a destructive one. Not tried on the chip yet. */
void board_unlock(void) {
	if (g_boot_des == 0u) restart(MC_ME_MODE_CONF_DEST_RST_MASK);
}
#endif
