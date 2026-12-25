/* io_sim.c — the simulated board's IO (boards/sim_m7, -DBLOB_IO_SIM): every point is a word of memory
 * holding its logical value. Outputs keep what was written; inputs stay at their declared default,
 * and a converter answers 0. `blob_sim_io` is there for a debugger to read or set by channel. */
#include "io_port.h"

#ifndef BLOB_IO_MAX
#define BLOB_IO_MAX 32
#endif

volatile uint32_t blob_sim_io[BLOB_IO_MAX];

static int in_range(int ch) { return ch >= 0 && ch < BLOB_IO_MAX; }

int blob_io_cfg(int ch, const char *name, const char *pin, int dir, unsigned int init_val, int active_low, int kind, unsigned int param) {
	(void)name; (void)pin; (void)dir; (void)active_low; (void)kind; (void)param;
	if (!in_range(ch)) return -1;
	blob_sim_io[ch] = init_val;
	return 0;
}
int blob_io_init(void) { return 0; }
int blob_io_gpio_read(int ch) { return in_range(ch) && blob_sim_io[ch] != 0; }
int blob_io_gpio_read_checked(int ch, int32_t *val) {
	if (!in_range(ch)) return -1;
	*val = blob_sim_io[ch] != 0;
	return 0;
}
void blob_io_gpio_write(int ch, int level) {
	if (in_range(ch)) blob_sim_io[ch] = level != 0;
}
unsigned int blob_io_write_faults(void) { return 0; }
unsigned int blob_io_adc_read(int ch) { return in_range(ch) ? blob_sim_io[ch] : 0; }
int blob_io_adc_read_checked(int ch, uint32_t *val) {
	if (!in_range(ch)) return -1;
	*val = blob_sim_io[ch];
	return 0;
}
void blob_io_pwm_write(int ch, unsigned int permille) {
	if (in_range(ch)) blob_sim_io[ch] = permille > 1000u ? 1000u : permille;
}
void blob_io_close(void) {}
