/* xcore_clocks_ready: the other core's process waits in xcore_clk_take (boards/common/xcore_api.h) */
#include <stdint.h>
#include "xcore.h"

void xcore_clocks_ready(void) {
	xcore_layout_request();
	xcore_clk_release(xcore_owner_nonce());
}
