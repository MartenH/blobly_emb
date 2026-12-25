/* Host-test stand-in for a generated xcore_gen.h (tools/xioc/xcore_down_test.v): a layout id, and
 * the owner-written window, the busy slots and the lifecycle acknowledgements placed in ordinary arrays. The test includes it ahead of
 * xcore_owner.c / xcore_sat.c so xcore.h sees the overridden base. */
#ifndef XCORE_DOWN_TEST_GEN_H
#define XCORE_DOWN_TEST_GEN_H
#include <stdint.h>
#define XCORE_LAYOUT_ID 0x1234ABCDu
#define XCORE_OW_CELLS 1u /* the first channel is a word cell, the rest rings */
static uint32_t xcore_test_ow[1024] __attribute__((aligned(32)));
#define XCORE_OW_BASE ((uintptr_t)xcore_test_ow)
static inline uint32_t *xcore_test_sram(void) { return xcore_test_ow; }
/* the satellite-written window, the layout handshake's cells and epoch, and the load slots */
static uint32_t xcore_test_xw[1024] __attribute__((aligned(32)));
#define XCORE_XW_ADDR ((uintptr_t)xcore_test_xw)
static inline uint32_t *xcore_test_up_sram(void) { return xcore_test_xw; }
static uint32_t xcore_test_hs[3];
#define XCORE_LAYOUT_REQ_ADDR ((uintptr_t)&xcore_test_hs[0])
#define XCORE_LAYOUT_ACK_ADDR ((uintptr_t)&xcore_test_hs[1])
#define XCORE_EPOCH_ADDR ((uintptr_t)&xcore_test_hs[2])
static inline uint32_t *xcore_test_handshake(void) { return xcore_test_hs; }
static uint16_t xcore_test_load[8];
#define XCORE_LOAD_ADDR ((uintptr_t)xcore_test_load)
/* the busy slots (xcore.h XCORE_BUSY_ADDR), likewise */
static uint32_t xcore_test_busy[8];
#define XCORE_BUSY_ADDR ((uintptr_t)xcore_test_busy)
static inline uint32_t *xcore_test_busy_slots(void) { return xcore_test_busy; }
/* the release cells (xcore.h XCORE_CLK_ADDR / XCORE_CLK_ID_ADDR), and the satellite's consuming of
 * the release without xcore_clk_take's cache bring-up, which only the silicon has */
static uint32_t xcore_test_clk[2];
#define XCORE_CLK_ADDR ((uintptr_t)&xcore_test_clk[0])
#define XCORE_CLK_ID_ADDR ((uintptr_t)&xcore_test_clk[1])
static inline void xcore_test_take(void) { *(volatile uint32_t *)XCORE_CLK_ADDR = 0u; }
static inline uint32_t *xcore_test_clk_cells(void) { return xcore_test_clk; }
/* the lifecycle acknowledgement cells (xcore.h XCORE_LIFE_ACK_ADDR): 7 cores x 96 B, and one more
 * where a core 8 would be, so a write past the last core shows */
static uint32_t xcore_test_life_ack[8 * 24] __attribute__((aligned(32)));
#define XCORE_LIFE_ACK_ADDR ((uintptr_t)xcore_test_life_ack)
static inline uint32_t *xcore_test_life_acks(void) { return xcore_test_life_ack; }
/* the recorder the trace handoff calls (boards/common/trace_hooks.c on a target): no test runs the
 * handoff, whose cell is at a fixed address, so these only satisfy the link */
unsigned long trace_now_us(void) { return 0u; }
void trace_arm(void) {}
void trace_freeze(void) {}
unsigned trace_snapshot(unsigned char out[][8], unsigned max) { (void)out; (void)max; return 0u; }
#endif
