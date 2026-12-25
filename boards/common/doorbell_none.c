/* doorbell_none.c — the doorbell of a two-core board whose board.mk names none (BOARD_DOORBELL):
 * no interrupt between the cores. What waits for a pool they share finds a moved buffer at its next
 * look: a service every 100 ms, the comm thread each pass (docs/xcore.md). */
#include "xcore_api.h"

void xcore_doorbell_open(void) {}
void xcore_doorbell_arm(void) {}
void xcore_doorbell_ring(void) {}
