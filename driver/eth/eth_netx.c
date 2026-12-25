/* driver/eth NetX backend — the target twin of eth_udp.c, same blob_eth_* ABI
 * (docs/someip.md target rung). The generated eth thread drives the identical
 * contract either side of the silicon line: open the node's static endpoint,
 * send one datagram, drain one datagram nonblocking with the source endpoint
 * and the REAL length reported (a datagram longer than max was truncated into
 * the buffer and must be dropped by the caller, exactly the host MSG_TRUNC
 * semantics; -1 = nothing pending, 0 = a real empty datagram).
 *
 * NetX itself is driver/eth/netx_up.c's, shared with DoIP; blob_eth_open
 * brings it up at the node's endpoint (or finds it up), waits for the PHY
 * link, binds the socket and starts the 1 Hz link-poll service thread
 * (eth_link_up() resynchronizes MACCR on renegotiation — a cable replug
 * recovers instead of leaving the MAC stale). No heap anywhere (REQ-NET-001/
 * 002).
 *
 * Not compiled by driver/eth/eth.v (whose #flag pulls the POSIX backend for
 * host builds) — a target image lists this file in its Makefile sources, the
 * same way the CAN backends are selected. */
#include "tx_api.h"
#include "nx_api.h"
#include "netx_up.h"
#include "mpu.h" /* MPU_GUARD_ROOM */

static UCHAR svc_thread_stack[1024 + MPU_GUARD_ROOM] __attribute__((aligned(8)));
static TX_THREAD svc_thread;
static NX_UDP_SOCKET udp_sock;
static int eth_open_done;
static unsigned short eth_port; /* the port udp_sock is bound to */

/* bench-observable (SWD, openocd not st-util) */
volatile ULONG someip_tx_ok;
volatile ULONG someip_tx_fail;

static void svc_entry(ULONG arg) {
	(void)arg;
	for (;;) {
		blob_net_poll_link();
		tx_thread_sleep(TX_TIMER_TICKS_PER_SECOND);
	}
}

/* blob_eth_open: the node's endpoint — NetX through the shared bring-up (a no-op when DoIP
 * already brought it up at this address; a different address is refused: one per node), then
 * the PHY link, the SOME/IP socket and the 1 Hz link poll. Blocks until the link is up (events
 * into a down link are just lost — the bench's whole point is the first events). Returns 0, or
 * -1 on failure. */
int blob_eth_open(const char *bind_ip, unsigned short port) {
	if (eth_open_done) {
		return -1; /* one endpoint per image (the [someip] singleton) */
	}
	if (blob_net_up(bind_ip, 1) != 0) {
		return -1;
	}
	blob_net_wait_link();
	if (nx_udp_socket_create(blob_net_ip(), &udp_sock, "eth-udp", NX_IP_NORMAL,
	                         NX_DONT_FRAGMENT, 0x80, 8) != NX_SUCCESS) {
		return -1;
	}
	if (nx_udp_socket_bind(&udp_sock, port, TX_WAIT_FOREVER) != NX_SUCCESS) {
		return -1;
	}
	tx_thread_create(&svc_thread, "eth-svc", svc_entry, 0,
	                 svc_thread_stack, sizeof(svc_thread_stack),
	                 5, 5, TX_NO_TIME_SLICE, TX_AUTO_START);
	eth_open_done = 1;
	eth_port = port;
	return 0;
}

/* blob_eth_join: what is sent to group[4]:port arrives on the node's socket too (REQ-NET-022). The
 * socket takes every datagram sent to its port, so a group on another port is refused — loom2v has
 * refused it already. NetX answers IGMP queries for the group from here on; the MAC passes every
 * multicast frame from the first join (nx_driver_stm32h7.c), and NetX drops the other groups'.
 * Returns 0, or -1 (NetX's table is full: NX_MAX_MULTICAST_GROUPS, 7). */
int blob_eth_join(int fd, const unsigned char *group, unsigned short port) {
	(void)fd;
	if (!eth_open_done || port != eth_port) {
		return -1;
	}
	UINT st = nx_igmp_enable(blob_net_ip());
	if (st != NX_SUCCESS && st != NX_ALREADY_ENABLED) {
		return -1;
	}
	ULONG addr = IP_ADDRESS(group[0], group[1], group[2], group[3]);
	return nx_igmp_multicast_join(blob_net_ip(), addr) == NX_SUCCESS ? 0 : -1;
}

/* blob_eth_send: one datagram to ip[4]:port. 0 = handed to the stack. The
 * caller's loop drains rx itself, so no hidden drain here (the tx-only glue's
 * pool-starvation guard moved to the generated drain). */
int blob_eth_send(int fd, const unsigned char *ip4, unsigned short port,
                  const unsigned char *buf, int len) {
	(void)fd;
	NX_PACKET *pkt;
	if (nx_packet_allocate(blob_net_pool(), &pkt, NX_UDP_PACKET, TX_NO_WAIT) != NX_SUCCESS) {
		someip_tx_fail++;
		return -1;
	}
	if (nx_packet_data_append(pkt, (VOID *)buf, (ULONG)len, blob_net_pool(), TX_NO_WAIT) != NX_SUCCESS) {
		nx_packet_release(pkt);
		someip_tx_fail++;
		return -1;
	}
	ULONG dst = IP_ADDRESS(ip4[0], ip4[1], ip4[2], ip4[3]);
	if (nx_udp_socket_send(&udp_sock, pkt, dst, port) != NX_SUCCESS) {
		nx_packet_release(pkt);
		someip_tx_fail++;
		return -1;
	}
	someip_tx_ok++;
	return 0;
}

/* blob_eth_recv: one datagram, nonblocking — the host contract exactly:
 * returns the REAL datagram length (may exceed max; only max bytes copied,
 * caller drops the truncated datagram), src ip/port filled; -1 = nothing
 * pending; 0 = a real empty datagram (counted by the caller, not idle). */
int blob_eth_recv(int fd, unsigned char *ip4, unsigned short *port,
                  unsigned char *buf, int max) {
	(void)fd;
	NX_PACKET *pkt;
	if (nx_udp_socket_receive(&udp_sock, &pkt, TX_NO_WAIT) != NX_SUCCESS) {
		return -1;
	}
	ULONG src_ip = 0;
	UINT src_port = 0;
	nx_udp_source_extract(pkt, &src_ip, &src_port);
	ip4[0] = (unsigned char)(src_ip >> 24);
	ip4[1] = (unsigned char)(src_ip >> 16);
	ip4[2] = (unsigned char)(src_ip >> 8);
	ip4[3] = (unsigned char)(src_ip);
	*port = (unsigned short)src_port;
	ULONG total = 0;
	nx_packet_length_get(pkt, &total);
	ULONG copied = 0;
	nx_packet_data_extract_offset(pkt, 0, buf, (ULONG)max, &copied);
	nx_packet_release(pkt);
	return (int)total;
}

void blob_eth_close(int fd) {
	(void)fd;
	if (eth_open_done) {
		nx_udp_socket_unbind(&udp_sock);
		nx_udp_socket_delete(&udp_sock);
		eth_open_done = 0;
	}
}
