/* diag_board.c — the diagnostic seam of the PC's board (boards/common/diag_board.c is the STM32H7s', and
 * says what each function is for). */
#include <stdint.h>
#include <sys/random.h>
#include <unistd.h>
#include "diag_io_ok.h"

int diag_sa_init(void) {
	return 1;
}

__attribute__((weak)) int diag_sa_seed(uint8_t *out, int n) {
	return getrandom(out, (size_t)n, 0) == n;
}

/* chip.c stops the other cores and starts them all again */
void diag_sys_reset(void) {
	_exit(CHIP_RESET);
}

/* 0x10 02: there is no boot manager here to hand over to */
int boot_handoff_ok(void) {
	return 0;
}
