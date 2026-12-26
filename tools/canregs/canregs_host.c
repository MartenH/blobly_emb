/* tools/canregs/canregs_host.c — a board's CAN driver on the PC, against a model of its controller's registers
 * (canregs_test.v builds it once for each driver): the port's contract (driver/can/can_port.h), and the states
 * that are hard to bring about on a bench: a bus nobody acknowledges on, a full Rx FIFO, bus-off.
 *
 * The driver is the source the board runs. A model shows what the reference manual says of the registers, so
 * bit timing, clocks and pins are not checked here. */
#include <unistd.h>
#include "model.h"

#if defined(BLOB_CAN_FDCAN)
#include "model_fdcan.h"
#include "can_fdcan.c"
#elif defined(BLOB_CAN_FLEXCAN)
#include "model_flexcan.h"
#include "can_flexcan.c"
#endif

static int bus; /* the one a check is about */

static int check(int ok, const char *what) {
	if (!ok) {
		printf("FAIL: bus %d: %s\n", bus, what);
		fails++;
	}
	return ok;
}

static Frame frame(uint32_t id, int ext, int fd, unsigned len) {
	Frame f = {.id = id, .ext = ext, .fd = fd, .len = len};
	for (unsigned i = 0; i < len; i++) f.data[i] = (uint8_t)(id * 31u + i * 7u + 1u);
	return f;
}

static int same(const Frame *a, const Frame *b) {
	return a->id == b->id && a->ext == b->ext && a->fd == b->fd && a->remote == b->remote && a->len == b->len &&
	       memcmp(a->data, b->data, a->len) == 0;
}

static int send(int h, const Frame *f) {
	return blob_can_send(h, f->id, f->data, (uint8_t)f->len, (f->ext ? BLOB_CAN_FLAG_EXT : 0) | (f->fd ? BLOB_CAN_FLAG_FD : 0)) == 0;
}

static int recv(int h, Frame *f) {
	uint8_t len = 0, data[65];
	int flags = 0;
	memset(data, 0xEE, sizeof(data));
	if (blob_can_recv(h, &f->id, data, &len, &flags) != 0) return 0;
	f->ext = (flags & BLOB_CAN_FLAG_EXT) != 0;
	f->fd = (flags & BLOB_CAN_FLAG_FD) != 0;
	f->remote = 0;
	f->len = len;
	memcpy(f->data, data, 64);
	for (unsigned i = len; i < sizeof(data); i++) {
		if (data[i] != 0xEE) return 0; /* only what arrived is written */
	}
	return 1;
}

/* every length a frame can have, of either id width, both ways; and what has no frame is refused */
static void frames(int h, int fdbus) {
	static const unsigned lens[] = {0, 1, 3, 4, 8, 12, 16, 20, 24, 32, 48, 64};
	int out = 1, in = 1;
	for (int fd = 0; fd <= fdbus; fd++) {
		for (int ext = 0; ext <= 1; ext++) {
			for (unsigned i = 0; i < sizeof(lens) / sizeof(lens[0]) && (fd || lens[i] <= 8u); i++) {
				Frame f = frame(ext ? 0x18DAF110u + i : 0x7F0u + i, ext, fd, lens[i]), got = {0};
				out &= send(h, &f) && bus_takes(h, &got) && same(&f, &got);
				got = (Frame){0};
				in &= bus_gives(h, &f) && recv(h, &got) && same(&f, &got);
			}
		}
	}
	check(out, "each frame goes out as it was given");
	check(in, "each frame is received as it came");

	Frame got, nine = frame(0x100, 0, 0, 9), thirteen = frame(0x100, 0, 1, 13), fd = frame(0x100, 0, 1, 8);
	check(!send(h, &nine), "a classic frame of 9 bytes is refused");
	if (fdbus) check(!send(h, &thirteen), "a CAN-FD frame of 13 bytes is refused");
	else check(!send(h, &fd), "a CAN-FD frame on a classic bus is refused");
	check(!bus_takes(h, &got) && blob_can_tx_idle(h), "nothing of those goes out");
	check(!recv(h, &got), "with nothing come, there is no frame");

	Frame remote = frame(0x123, 0, 0, 0), after = frame(0x124, 0, 0, 2);
	remote.remote = 1;
	bus_gives(h, &remote);
	bus_gives(h, &after);
	int found = recv(h, &got) || recv(h, &got);
	check(found && same(&got, &after), "a remote frame is dropped, and the one behind it received");
}

/* nobody on the bus acknowledges: what is handed in waits, the rest is refused at once */
static void full(int h) {
	Frame f, got;
	unsigned n = 0;
	while (n < 100u && blob_can_tx_ready(h)) {
		f = frame(0x200u + n, 0, 0, 8);
		if (!check(send(h, &f), "ready for a frame, it takes one")) return;
		n++;
	}
	/* a driver that keeps the order by its buffers' numbers starts where the last frame left it */
	check(n >= 1u && n <= TX_ROOM && (n == TX_ROOM || TX_ROOM == 4), "it holds as many frames as it has buffers for");
	unsigned before = accesses;
	f = frame(0x2FF, 0, 0, 8);
	for (int i = 0; i < 10; i++) check(!send(h, &f) && !blob_can_tx_ready(h), "full, it refuses a frame");
	check(accesses - before < 100u, "and does not wait for room");
	check(!blob_can_tx_idle(h), "frames that wait are not sent yet");

	/* the bus takes them again: all, in the order they were handed in, and room as they go */
	unsigned next = 0, given = n;
	while (bus_takes(h, &got)) {
		f = frame(0x200u + next, 0, 0, 8);
		if (!check(same(&got, &f), "the frames that waited go out unchanged and in order")) return;
		next++;
		while (given < 3u * TX_ROOM && blob_can_tx_ready(h)) {
			f = frame(0x200u + given++, 0, 0, 8);
			check(send(h, &f), "ready for a frame, it takes one");
		}
	}
	check(next == 3u * TX_ROOM && blob_can_tx_idle(h), "none is left behind");
}

/* more frames than there is room for, and nobody reads them */
static void overrun(int h) {
	Frame f, got;
	unsigned had = blob_can_rx_overruns(h), kept = 0;
	for (unsigned i = 0; i < RX_ROOM + 3u; i++) {
		f = frame(0x300u + i, 0, 0, 8);
		kept += (unsigned)bus_gives(h, &f);
	}
	check(kept == RX_ROOM, "it keeps as many frames as it has room for");
	int ok = 1;
	for (unsigned i = 0; i < RX_ROOM; i++) {
		f = frame(0x300u + i, 0, 0, 8);
		ok &= recv(h, &got) && same(&got, &f);
	}
	check(ok && !recv(h, &got), "those are received, in order");
	check(blob_can_rx_overruns(h) == had + 1u, "that some were lost is counted, once");
	for (int i = 0; i < 5; i++) (void)recv(h, &got);
	check(blob_can_rx_overruns(h) == had + 1u, "and not again");
}

static void poll(int h, int how) {
	Frame f;
	if (how == 0) (void)blob_can_tx_ready(h);
	if (how == 1) (void)recv(h, &f);
	if (how == 2) (void)blob_can_tx_idle(h);
	if (how == 3) (void)blob_can_busoff_recoveries(h);
}

/* off the bus and back, whichever of the driver's calls the node makes meanwhile */
static void recovers(int h) {
	Frame f = frame(0x400, 0, 0, 8), got;
	unsigned had = blob_can_busoff_recoveries(h);
	for (int how = 0; how < 4; how++) {
		bus_off(h);
		poll(h, how);
		bus_off(h); /* the bus is still bad: thrown off again on the way back */
		poll(h, how);
		if (how == 3) check(blob_can_busoff_recoveries(h) == had, "off the bus, no recovery is counted yet");
		if (!check(bus_back(h), "the driver has it return to the bus")) return;
		for (int i = 0; i < 3; i++) poll(h, how);
		check(blob_can_busoff_recoveries(h) == ++had, "one recovery is counted once");
		check(send(h, &f) && bus_takes(h, &got) && same(&got, &f), "back on the bus, it sends");
	}
}

static void closed(int h, int off) {
	unsigned had = blob_can_busoff_recoveries(h);
	if (off) bus_off(h);
	blob_can_close(h);
	for (int i = 0; i < 12; i++) poll(h, i % 4);
	check(!on_bus(h), off ? "closed while off the bus, it stays off" : "closed, it is off the bus, and stays off");
	check(blob_can_busoff_recoveries(h) == had, "a close is no recovery");
}

static void opens(void) {
	power_up();
	NO_CLOCK();
	check(blob_can_open("0", 1) < 0, "a controller that does not answer is not opened");
	CLOCK();
	check(blob_can_open("7", 1) < 0, "nor one the driver does not know");
#if defined(BLOB_CAN_FLEXCAN)
	uint32_t *gates = (uint32_t *)&mc_me.PRTN1_COFB2_STAT, were = *gates;
	*gates = 0;
	unsigned before = accesses;
	check(blob_can_open("0", 1) < 0 && accesses == before, "nor one the board has not clocked, whose registers it leaves alone");
	*gates = were;
#endif
}

int main(void) {
	alarm(20); /* a driver that waits for the bus ends here */
	opens();
	power_up();
	for (int round = 0; round < 2; round++) {
		int fdbus[BUSES];
		for (int h = 0; h < BUSES; h++) {
			fdbus[h] = (h + round) % 2 == 0;
			char name[2] = {(char)('0' + h), 0};
			bus = h;
			check(blob_can_open(name, fdbus[h]) == h && on_bus(h), "it opens");
			check(blob_can_rx_overruns(h) == 0u && blob_can_busoff_recoveries(h) == 0u, "opened, the counts start at 0");
			check(bus_back(h), "closed while off the bus, it comes back once opened");
		}
		for (int h = 0; h < BUSES; h++) {
			/* the other buses' frames wait meanwhile, and are still theirs after */
			for (int o = 0; o < BUSES; o++) {
				Frame f = frame(0x500u + (unsigned)o, 0, 0, 8);
				bus = o;
				if (o != h) check(send(o, &f) && bus_gives(o, &f), "another bus sends and receives");
			}
			bus = h;
			frames(h, fdbus[h]);
			full(h);
			overrun(h);
			recovers(h);
			for (int o = 0; o < BUSES; o++) {
				Frame f = frame(0x500u + (unsigned)o, 0, 0, 8), out = {0}, in = {0};
				bus = o;
				if (o != h) check(bus_takes(o, &out) && recv(o, &in) && same(&out, &f) && same(&in, &f), "one bus leaves the others' frames alone");
			}
		}
		for (int h = 0; h < BUSES; h++) closed(bus = h, h % 2);
	}
	printf(fails ? "canregs_host: %d failed\n" : "canregs_host: ok\n", fails);
	return fails != 0;
}
