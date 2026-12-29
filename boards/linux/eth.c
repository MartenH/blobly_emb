/* boards/linux/eth.c — Ethernet of the PC's board: a TAP interface, whose other end is a network interface of the
 * PC. Frames cross it as they are on a cable, so the image runs its own TCP/IP (NetX) and any program on the PC is
 * a peer on its network. Several nodes share a segment when their interfaces are ports of one bridge.
 *
 * BLOB_ETH0 names the interface, tap0 when it is unset. It must exist (scripts/setup_tap.sh): made beforehand for a
 * user, it needs no privileges here. It is a device like the CAN socket (driver/can/can_linux.c): non-blocking, with
 * a receive interrupt.
 *
 * The link is up while the PC's end is up, so `ip link set tap0 down` pulls the cable. */
#include <errno.h>
#include <fcntl.h>
#include <linux/if.h>
#include <linux/if_tun.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>
#include "tx_api.h"
#include "eth.h"
#include "tx_linux.h"

#undef getenv /* the V image's stub (board.mk): this is the C library's */
extern char *getenv(const char *name);

static int g_tap = -1;
static int g_ctl = -1; /* any socket: what the interface's flags are asked through */
static void (*volatile g_rx)(void);

static const char *name(void) {
	const char *is = getenv("BLOB_ETH0");
	return is ? is : "tap0";
}

static void request(struct ifreq *r) {
	memset(r, 0, sizeof(*r));
	strncpy(r->ifr_name, name(), IFNAMSIZ - 1);
}

static void rx_isr(int irq) {
	(void)irq;
	void (*rx)(void) = g_rx;
	if (rx) rx();
}

/* Attach to the interface if it is there and nothing is attached. It is not made here: one made by its first user
 * is gone at the next reset, and the address the PC had on it with it. Interrupts are off: attaching raises one, and
 * the thread it wakes asks for the link itself. */
static void attach(void) {
	static int said; /* the errno last told: once, not at every poll */
	struct ifreq r;
	if (g_ctl < 0) g_ctl = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
	int fd = -1;
	request(&r);
	if (ioctl(g_ctl, SIOCGIFFLAGS, &r) == 0 && (fd = open("/dev/net/tun", O_RDWR | O_NONBLOCK | O_CLOEXEC)) >= 0) {
		request(&r);
		r.ifr_flags = IFF_TAP | IFF_NO_PI;
		if (ioctl(fd, TUNSETIFF, &r) == 0 && tx_linux_irq_fd(IRQ_ETH, fd) == 0) {
			g_tap = fd;
			said = 0;
			return;
		}
	}
	if (errno != said) {
		said = errno;
		dprintf(2, "eth0: no cable: %s: %s (scripts/setup_tap.sh)\n", name(), strerror(said));
	}
	if (fd >= 0) close(fd);
}

int eth_init(const uint8_t mac[6]) {
	(void)mac;
	tx_linux_irq_attach(IRQ_ETH, rx_isr);
	(void)eth_link_up();
	return 0;
}

int eth_send(const uint8_t *frame, uint32_t len) {
	return g_tap >= 0 && write(g_tap, frame, len) == (ssize_t)len ? 0 : -1;
}

uint32_t eth_recv(uint8_t *buf, uint32_t buf_size) {
	ssize_t n = g_tap >= 0 ? read(g_tap, buf, buf_size) : -1;
	return n > 0 ? (uint32_t)n : 0u;
}

int eth_link_up(void) {
	struct ifreq r;
	TX_INTERRUPT_SAVE_AREA
	TX_DISABLE
	if (g_tap >= 0 && ioctl(g_tap, TUNGETIFF, &r) != 0) { /* the interface is gone */
		close(g_tap);
		g_tap = -1;
	}
	if (g_tap < 0) attach();
	TX_RESTORE
	if (g_tap < 0) return 0;
	request(&r);
	return ioctl(g_ctl, SIOCGIFFLAGS, &r) == 0 && (r.ifr_flags & IFF_UP) != 0;
}

/* 02: locally administered. The rest is a hash (FNV-1a) of the PC's name and the interface's. */
void eth_unique_mac(uint8_t mac[6]) {
	char id[64 + IFNAMSIZ] = "";
	uint64_t h = 0xCBF29CE484222325u;
	(void)!gethostname(id, 64);
	strncat(id, name(), IFNAMSIZ - 1);
	for (const char *p = id; *p; p++) h = (h ^ (uint8_t)*p) * 0x100000001B3u;
	mac[0] = 0x02u;
	for (int i = 1; i < 6; i++) mac[i] = (uint8_t)(h >> (8 * i));
}

void eth_set_mac(const uint8_t mac[6]) {
	(void)mac;
}

void eth_multicast_all(void) {}

void eth_set_rx_callback(void (*cb)(void)) {
	g_rx = cb;
}
