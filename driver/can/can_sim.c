/* can_sim.c — the CAN driver port of the simulated board (boards/sim_m7, -DBLOB_CAN_SIM): a CAN bus
 * whose wire is a byte stream over one of QEMU's UARTs, a test at the other end of it.
 *
 * It takes the place of can_fdcan.c, and keeps to what a controller does: frames arrive by
 * interrupt, wait in a queue of 32 and are lost and counted when it is full; an FD frame goes only
 * on an FD bus, a length no DLC expresses is padded up to the next one, and a classic frame holds at
 * most 8 bytes. It knows no bit times, arbitration, error counters or bus-off.
 *
 * A frame on the stream, both ways:
 *   0xB5 | flags (can_port.h BLOB_CAN_FLAG_*) | length | id, 4 bytes little-endian | data | sum
 * the sum being every byte after the 0xB5, modulo 256. A reader that finds anything else drops one
 * byte and looks on: the machine's reset may cut a frame in two. */
#include <stdint.h>
#include "can_port.h"
#include "can_ring.h"
#include "mps2_an500.h"

#define SIM_SYNC 0xB5u
#define SIM_HDR 7u /* sync, flags, length, id */
/* can_ring.h's id word also carries the frame's flags, above its 29 bits */
#define RING_FLAGS_SHIFT 29

static struct {
	blob_can_ring ring;           /* producer: the interrupt once armed, before that recv itself */
	uint8_t       in[SIM_HDR + 64u + 1u];
	uint32_t      have;
	volatile uint32_t overruns;
	volatile uint8_t  armed;
	uint8_t       fd;
} g_bus[SIM_UARTS];

static int fd_len(uint32_t n) {
	static const uint8_t dlc[] = {8, 12, 16, 20, 24, 32, 48, 64};
	for (unsigned i = 0; i < sizeof(dlc); i++)
		if (n <= dlc[i]) return n <= 8u ? (int)n : dlc[i];
	return -1;
}

static uint8_t sum_of(const uint8_t *b, uint32_t n) {
	uint8_t s = 0;
	for (uint32_t i = 0; i < n; i++) s = (uint8_t)(s + b[i]);
	return s;
}

/* how many of the bytes read so far can begin a frame */
static int plausible(int bus) {
	const uint8_t *b = g_bus[bus].in;
	uint32_t n = g_bus[bus].have;
	if (b[0] != SIM_SYNC) return 0;
	if (n > 1 && b[1] > (BLOB_CAN_FLAG_FD | BLOB_CAN_FLAG_EXT)) return 0;
	if (n > 2 && (b[2] > 64u || (!(b[1] & BLOB_CAN_FLAG_FD) && b[2] > 8u))) return 0;
	return 1;
}

/* the first n bytes go, and any after them that cannot begin a frame */
static void drop(int bus, uint32_t n) {
	uint8_t *b = g_bus[bus].in;
	do {
		g_bus[bus].have -= n;
		for (uint32_t i = 0; i < g_bus[bus].have; i++) b[i] = b[i + n];
		n = 1u;
	} while (g_bus[bus].have && !plausible(bus));
}

/* a whole frame at the front of `in`: into the queue, or counted as lost. 1 = queued */
static int take(int bus) {
	uint8_t *b = g_bus[bus].in;
	uint32_t n = SIM_HDR + b[2];
	if (sum_of(b + 1, n - 1u) != b[n]) {
		drop(bus, 1u);
		return 0;
	}
	uint32_t id = (uint32_t)b[3] | ((uint32_t)b[4] << 8) | ((uint32_t)b[5] << 16) | ((uint32_t)b[6] << 24);
	id &= (b[1] & BLOB_CAN_FLAG_EXT) ? 0x1FFFFFFFu : 0x7FFu;
	int queued = 0;
	/* a classic controller answers an FD frame with an error frame: never received */
	if (!(b[1] & BLOB_CAN_FLAG_FD) || g_bus[bus].fd) {
		queued = blob_ring_push(&g_bus[bus].ring, id | ((uint32_t)b[1] << RING_FLAGS_SHIFT), b + SIM_HDR, b[2]) == 0;
		if (!queued) g_bus[bus].overruns++;
	}
	/* after a frame cut short, the next ones may already be here */
	drop(bus, n + 1u);
	return queued;
}

static int rx_drain(int bus) {
	sim_uart_t *u = sim_uart(bus);
	int frames = 0;
	while (u->STATE & SIM_UART_RXFULL) {
		g_bus[bus].in[g_bus[bus].have++] = (uint8_t)u->DATA;
		if (!plausible(bus)) drop(bus, 1u);
		/* after a drop the bytes left may themselves hold a whole frame */
		while (g_bus[bus].have > SIM_HDR && g_bus[bus].have > SIM_HDR + g_bus[bus].in[2])
			frames += take(bus);
	}
	return frames;
}

/* boards/sim_m7/comm_glue_sim.c: the receive interrupt, and its enabling */
int blob_can_sim_isr(int bus) {
	sim_uart(bus)->INT = SIM_UART_INT_RX;
	return rx_drain(bus);
}

void blob_can_sim_arm(int bus) {
	g_bus[bus].armed = 1; /* from here the interrupt alone reads the UART */
	sim_uart(bus)->CTRL |= SIM_UART_CTRL_RXINT;
}

int blob_can_open(const char *name, int fd_mode) {
	int bus = name[0] - '0';
	if (bus < 0 || bus >= SIM_UARTS || name[1] != 0) return -1;
	g_bus[bus].fd = fd_mode != 0;
	sim_uart(bus)->BAUDDIV = 16u;
	sim_uart(bus)->CTRL = 3u; /* transmit and receive, no interrupts yet */
	return bus;
}

int blob_can_send(int h, uint32_t id, const uint8_t *data, uint8_t len, int flags) {
	if (h < 0 || h >= SIM_UARTS) return -1;
	int fd = (flags & BLOB_CAN_FLAG_FD) != 0;
	if (fd && !g_bus[h].fd) return -1;
	int wire = fd ? fd_len(len) : (len <= 8u ? len : -1);
	if (wire < 0) return -1;
	uint8_t b[SIM_HDR + 64u + 1u];
	b[0] = SIM_SYNC;
	b[1] = (uint8_t)(flags & (BLOB_CAN_FLAG_FD | BLOB_CAN_FLAG_EXT));
	b[2] = (uint8_t)wire;
	for (int i = 0; i < 4; i++) b[3 + i] = (uint8_t)(id >> (8 * i));
	for (int i = 0; i < wire; i++) b[SIM_HDR + (uint32_t)i] = i < len ? data[i] : 0;
	uint32_t n = SIM_HDR + (uint32_t)wire;
	b[n] = sum_of(b + 1, n - 1u);
	sim_uart_t *u = sim_uart(h);
	for (uint32_t i = 0; i <= n; i++) {
		while (u->STATE & SIM_UART_TXFULL) {
		}
		u->DATA = b[i];
	}
	return 0;
}

/* a frame is on the stream when send returns */
int blob_can_tx_ready(int h) { return h >= 0 && h < SIM_UARTS; }
int blob_can_tx_idle(int h) {
	(void)h;
	return 1;
}

int blob_can_recv(int h, uint32_t *id, uint8_t *data, uint8_t *len, int *flags) {
	if (h < 0 || h >= SIM_UARTS) return -1;
	if (!g_bus[h].armed) (void)rx_drain(h);
	if (blob_ring_pop(&g_bus[h].ring, id, data, len) != 0) return -1;
	*flags = (int)(*id >> RING_FLAGS_SHIFT);
	*id &= 0x1FFFFFFFu;
	return 0;
}

uint32_t blob_can_rx_overruns(int h) { return h >= 0 && h < SIM_UARTS ? g_bus[h].overruns : 0; }
uint32_t blob_can_busoff_recoveries(int h) {
	(void)h;
	return 0;
}
void blob_can_close(int h) {
	if (h >= 0 && h < SIM_UARTS) sim_uart(h)->CTRL = 0;
}
