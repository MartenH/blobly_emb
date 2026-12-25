/* Host-test stand-in for a generated xcore_gen.h (tools/xioc/xcore_halves_test.v): the layout id and the
 * window's cells, and no address, so the map is the board's own, at the addresses it has on the board. */
#ifndef XCORE_HALVES_TEST_GEN_H
#define XCORE_HALVES_TEST_GEN_H
#define XCORE_LAYOUT_ID 0x1234ABCDu
#define XCORE_OW_CELLS 1u /* the first channel of each window is a word cell, the rest rings */
#define XCORE_XW_CELLS 1u
/* the recorder the trace handoff calls (boards/common/trace_hooks.c on a target) */
static unsigned long halves_us;
unsigned long trace_now_us(void) { return halves_us += 3u; }
void trace_arm(void) {}
void trace_freeze(void) {}
unsigned trace_snapshot(unsigned char out[][8], unsigned max) {
	for (unsigned i = 0; i < max; i++) {
		for (unsigned k = 0; k < 8u; k++) {
			out[i][k] = (unsigned char)(i + k);
		}
	}
	return max;
}
#endif
