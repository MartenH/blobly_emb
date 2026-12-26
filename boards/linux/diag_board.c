/* diag_board.c — the diagnostic seam of the PC's board (boards/common/diag_board.c is the STM32H7s', and
 * says what each function is for). */
#include <stdint.h>
#include <sys/random.h>
#include "diag_io_ok.h"

int diag_sa_init(void) {
	return 1;
}

__attribute__((weak)) int diag_sa_seed(uint8_t *out, int n) {
	return getrandom(out, (size_t)n, 0) == n;
}

unsigned int board_random(void) {
	unsigned int r = 0;
	(void)!getrandom(&r, sizeof(r), 0);
	return r;
}
