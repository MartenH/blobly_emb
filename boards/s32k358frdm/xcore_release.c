/* xcore_clocks_ready: CM7_0, the owner, starts CM7_2 (boards/common/xcore_api.h). The generated
 * owner boot calls it once, after board_clock_init() and board_timebase_init() and after it has
 * initialised its window. CM7_2 does not run until MC_ME starts it, so the release is written
 * first: its entry takes it (xcore_clk_take) and reads this boot's identity from it. */
#include <stdint.h>
#include "xcore.h"

void xcore_clocks_ready(void) {
	xcore_layout_request();
	xcore_clk_release(xcore_owner_nonce());
	board_core2_start(BOARD_SAT_VTOR);
}
