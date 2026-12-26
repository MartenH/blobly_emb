/* xcore_clocks_ready: the other core's process waits in xcore_clk_take (boards/common/xcore_api.h). Weak: a
 * node may have more to do before the release (its target_ext.c). */
#include <stdint.h>
#include "xcore.h"

__attribute__((weak)) void xcore_clocks_ready(void) {
	xcore_layout_request();
	xcore_clk_release(xcore_owner_nonce());
}
