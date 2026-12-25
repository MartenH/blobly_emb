/* can_linux.c — CAN of the PC's board (boards/linux): bus n is what the environment's BLOB_CAN<n>
 * names,
 *
 *   vcan0 (the default: vcan<n>)   a CAN interface, through can_socket.c
 *   unix:<path>                    a datagram socket whose other end is bound at <path>, each datagram a
 *                                  struct can_frame or canfd_frame as SocketCAN's: a bus with no CAN
 *                                  driver in the kernel, one test at its other end
 *
 * Either is non-blocking and raises the bus's interrupt (boards/linux/comm_glue_linux.c). */
#define blob_can_open can_socket_open
#include "can_socket.c"
#undef blob_can_open
#include <stddef.h>
#include <stdio.h>
#include <sys/un.h>

#undef getenv /* the V image's stub (boards/linux/board.mk): this is the C library's */
extern char *getenv(const char *name);

#define LINUX_BUSES 3
static int g_fd[LINUX_BUSES] = {-1, -1, -1};

static int unix_open(const char *path) {
	struct sockaddr_un me = {.sun_family = AF_UNIX}, peer = {.sun_family = AF_UNIX};
	if (strlen(path) >= sizeof(peer.sun_path)) return -1;
	strcpy(peer.sun_path, path);
	int s = socket(AF_UNIX, SOCK_DGRAM | SOCK_NONBLOCK, 0);
	if (s < 0) return -1;
	/* the kernel gives an address of its own: the test answers whoever writes to it */
	if (bind(s, (struct sockaddr *)&me, offsetof(struct sockaddr_un, sun_path)) != 0 ||
	    connect(s, (struct sockaddr *)&peer, sizeof(peer)) != 0) {
		close(s);
		return -1;
	}
	ovfl_reset(s);
	/* where the node is, before it has anything to say: an empty datagram */
	(void)!write(s, "", 0);
	return s;
}

int blob_can_open(const char *name, int fd_mode) {
	int bus = name[0] - '0';
	if (bus < 0 || bus >= LINUX_BUSES || name[1] != 0) return -1;
	char var[] = "BLOB_CAN0", dflt[] = "vcan0";
	var[8] = dflt[4] = name[0];
	const char *is = getenv(var);
	if (!is) is = dflt;
	g_fd[bus] = strncmp(is, "unix:", 5) == 0 ? unix_open(is + 5) : can_socket_open(is, fd_mode);
	if (g_fd[bus] < 0) dprintf(2, "can%d: cannot open %s\n", bus, is);
	return g_fd[bus];
}

int blob_can_linux_fd(int bus) {
	return bus >= 0 && bus < LINUX_BUSES ? g_fd[bus] : -1;
}
