/* tools/canregs/model.h — a CAN controller as its driver sees it, and the bus on its other side. Each
 * model_<controller>.h is plain memory for the registers, and `tick`, which the driver's reads and writes of
 * the registers the hardware changes go through: it carries out what was written since the last one and puts
 * there what the controller would show now. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "can_port.h"

#define BUSES 3

typedef struct {
	uint32_t id;
	int ext, fd, remote;
	unsigned len;
	uint8_t data[64];
} Frame;

/* what the test does as the bus */
static int bus_takes(int h, Frame *f);        /* the frame whose turn it is goes out: 0 if none may */
static int bus_gives(int h, const Frame *f);  /* a frame comes: 0 if the controller does not have it after */
static void bus_off(int h);                   /* too many errors: the controller leaves the bus */
static int bus_back(int h);                   /* 129 x 11 recessive bits later: 0 if it was not asked to return */
static int on_bus(int h);                     /* it takes part in the bus, or would once out of bus-off */

static int dead;          /* the controller has no clock: nothing written has an effect */
static unsigned accesses; /* ticks so far */
static int fails;

static void fail(const char *what) {
	printf("FAIL: %s\n", what);
	fails++;
}

static unsigned bytes_of(unsigned dlc) {
	static const unsigned t[16] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 12, 16, 20, 24, 32, 48, 64};
	return t[dlc & 15u];
}
static unsigned dlc_of(unsigned len) {
	unsigned d = 0;
	while (bytes_of(d) < len) d++;
	return d;
}
