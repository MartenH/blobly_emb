// UDP datagram port — host backend (POSIX sockets on loopback/LAN), the eth
// counterpart of driver/can/can_socket.c. The SOME/IP comm thread sends its
// event datagrams through this seam; the NetX target backend replaces it at
// the H735 rung (docs/someip.md). No heap: the caller owns every buffer.
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <fcntl.h>

// A socket bound to a node's own address receives no multicast on Linux, so each group a node joins
// has a socket of its own, which blob_eth_recv reads in turn with the node's: to the caller it is
// one endpoint, as it is on a board (eth_netx.c). GROUPS is NetX's table, which the board has.
#define GROUPS 7
#define NODES 8 // nodes in one process that joined a group: an image is one, a test a few

static struct node {
	int fd;             // the node's own socket
	int n;              // groups joined; 0 = this entry is free
	int next;           // whose turn it is: 0 the node's own socket, i group[i - 1]
	int group[GROUPS];
} nodes[NODES];

static struct node *node_of(int fd) {
	for (int i = 0; i < NODES; i++) {
		if (nodes[i].n > 0 && nodes[i].fd == fd) {
			return &nodes[i];
		}
	}
	return NULL;
}

// set_nonblocking: the comm thread must never park on the socket — one that cannot be made
// nonblocking is a failed open, not a silent hazard
static int set_nonblocking(int fd) {
	int fl = fcntl(fd, F_GETFL, 0);
	return fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) < 0 ? -1 : 0;
}

// blob_eth_open binds a UDP socket to bind_ip:port (the node's own static
// endpoint — a stable source address the peer's rx filter can pin against).
// Returns the fd, or -1.
int blob_eth_open(const char *bind_ip, unsigned short port) {
	int fd = socket(AF_INET, SOCK_DGRAM, 0);
	if (fd < 0) {
		return -1;
	}
	int one = 1;
	setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	struct sockaddr_in a;
	memset(&a, 0, sizeof a);
	a.sin_family = AF_INET;
	a.sin_port = htons(port);
	if (inet_pton(AF_INET, bind_ip, &a.sin_addr) != 1) {
		close(fd);
		return -1;
	}
	if (bind(fd, (struct sockaddr *)&a, sizeof a) != 0) {
		close(fd);
		return -1;
	}
	// an event sent to a group leaves on the node's own interface, not on the default route's
	if (setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &a.sin_addr, sizeof a.sin_addr) != 0) {
		close(fd);
		return -1;
	}
	if (set_nonblocking(fd) != 0) {
		close(fd);
		return -1;
	}
	return fd;
}

// blob_eth_join receives what is sent to group[4]:port too, on the interface blob_eth_open bound.
// 0 = joined, -1 = not.
int blob_eth_join(int fd, const unsigned char *group, unsigned short port) {
	struct node *nd = node_of(fd);
	for (int i = 0; nd == NULL && i < NODES; i++) {
		if (nodes[i].n == 0) {
			nd = &nodes[i];
			nd->fd = fd;
			nd->next = 0;
		}
	}
	if (nd == NULL || nd->n == GROUPS) {
		return -1;
	}
	struct sockaddr_in own;
	socklen_t olen = sizeof own;
	if (getsockname(fd, (struct sockaddr *)&own, &olen) != 0) {
		return -1;
	}
	int g = socket(AF_INET, SOCK_DGRAM, 0);
	if (g < 0) {
		return -1;
	}
	int one = 1, none = 0;
	setsockopt(g, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one); // several nodes on one PC join one group
	// this socket's own group on this interface alone, whatever else the PC has joined
	setsockopt(g, IPPROTO_IP, IP_MULTICAST_ALL, &none, sizeof none);
	struct sockaddr_in a;
	memset(&a, 0, sizeof a);
	a.sin_family = AF_INET;
	a.sin_port = htons(port);
	memcpy(&a.sin_addr.s_addr, group, 4);
	struct ip_mreq m;
	m.imr_multiaddr = a.sin_addr;
	m.imr_interface = own.sin_addr;
	if (bind(g, (struct sockaddr *)&a, sizeof a) != 0
	    || setsockopt(g, IPPROTO_IP, IP_ADD_MEMBERSHIP, &m, sizeof m) != 0 || set_nonblocking(g) != 0) {
		close(g);
		return -1;
	}
	nd->group[nd->n++] = g;
	return 0;
}

// blob_eth_send sends one datagram to ip[4]:port. 0 = handed to the stack.
int blob_eth_send(int fd, const unsigned char *ip, unsigned short port,
                  const unsigned char *buf, int len) {
	struct sockaddr_in a;
	memset(&a, 0, sizeof a);
	a.sin_family = AF_INET;
	a.sin_port = htons(port);
	memcpy(&a.sin_addr.s_addr, ip, 4);
	return sendto(fd, buf, (size_t)len, 0, (struct sockaddr *)&a, sizeof a) == (ssize_t)len ? 0 : -1;
}

void blob_eth_close(int fd) {
	struct node *nd = node_of(fd);
	while (nd != NULL && nd->n > 0) {
		close(nd->group[--nd->n]);
	}
	if (fd >= 0) {
		close(fd);
	}
}

static int recv_one(int fd, unsigned char *ip, unsigned short *port, unsigned char *buf, int max) {
	struct sockaddr_in a;
	socklen_t alen = sizeof a;
	long n = recvfrom(fd, buf, (size_t)max, MSG_TRUNC, (struct sockaddr *)&a, &alen);
	if (n < 0) {
		return -1; /* EAGAIN/EWOULDBLOCK and friends: nothing pending */
	}
	memcpy(ip, &a.sin_addr.s_addr, 4);
	*port = ntohs(a.sin_port);
	return (int)n;
}

/* blob_eth_recv: one datagram, nonblocking. Returns the REAL datagram length
 * (MSG_TRUNC), which may exceed max — only max bytes were copied, and the
 * caller must DROP such a datagram rather than decode its truncated prefix
 * (an oversize datagram whose header lies consistently would otherwise pass
 * every gate). src ip/port filled for the caller's peer filter. -1 = nothing
 * pending; 0 is a REAL (empty) datagram — it consumed queue space and must be
 * counted as a short drop, not mistaken for an idle socket. */
int blob_eth_recv(int fd, unsigned char *ip, unsigned short *port,
                  unsigned char *buf, int max) {
	struct node *nd = node_of(fd);
	if (nd == NULL) {
		return recv_one(fd, ip, port, buf, max);
	}
	for (int i = 0; i <= nd->n; i++) {
		int at = nd->next;
		nd->next = (at + 1) % (nd->n + 1);
		int n = recv_one(at == 0 ? fd : nd->group[at - 1], ip, port, buf, max);
		if (n >= 0) {
			return n;
		}
	}
	return -1;
}
