/* driver/eth/doip_netx.c — DoIP's transport on a ThreadX + NetX node whose diagnostic server lives
 * on another thread — the CAN comm thread (loom2v `[doip]`, docs/diagnostics.md), or the
 * bootloader's serve loop. Sockets and threads only: DoIP framing is comm/doip, its loop
 * driver/doipnet and the UDS server comm/diag (boot.Prog in the bootloader), all tested V.
 *
 *   doip_net_create  — from tx_application_define: NetX through the shared bring-up (netx_up.c, at
 *                      the node's one address — SOME/IP may be on it too), TCP, and two threads.
 *                      `doip` waits for the TCP sequence-number seed, then for the PHY link, opens
 *                      UDP 13400 (announcements, identification) and the TCP 13400 listener, and
 *                      runs the generated V loop (blobly_doip_run); `doip-svc` polls the link and
 *                      answers the UDP requests (identification, entity status, power mode).
 *   doip_net_timers  — before doip_net_create: the ISO 13400 inactivity limits ([doip]).
 *   doip_net_seed    — from the comm thread, once it has the TRNG: NetX draws TCP initial sequence
 *                      numbers from rand(), and predictable ones make a session spoofable.
 *   doip_stream_*    — the TCP byte pipe the V loop (driver/doipnet) drives (one tester at a time,
 *                      ISO 13400 idle limits), doip_udp_broadcast / doip_eid / doip_sleep_ms beside it.
 *                      The node's bootloader links this file too (boot/boot.mk, boards/common/boot_net.c):
 *                      there the boot's serve loop is the thread that answers the mailbox.
 *   doip_mb_*        — the mailbox that carries one request to the comm thread and its answer back:
 *                      the server has ONE owner thread. The doip thread posts and waits; the comm
 *                      thread serves it at the top of its next pass, woken (comm_wake). A mutex
 *                      covers the buffers: mb_mutex, and a gateway's route channel (doip_rt_*) has
 *                      its own, rt_mutex — both priority-inheriting (TX_INHERIT). Taking a request
 *                      never waits: the comm thread tries the mutex (TX_NO_WAIT) and, while the doip
 *                      thread holds it, leaves the request to its next pass. Its drop checks, pushes
 *                      and routed answers take the mutex normally (TX_WAIT_FOREVER), waiting at most
 *                      for the doip thread's short critical section — a copy or a sequence update,
 *                      never a network call; its acknowledgement checks read the TCP state under
 *                      NetX's own IP mutex (nx_ip_protection). Sequence numbers keep a late answer
 *                      from being read as the next.
 *
 * All memory static (REQ-NET-001/002). */
#include "tx_api.h"
#include "nx_api.h"
#include "netx_up.h"
#include "doip_idle.h"
#include "arp_glean.h"
#include "doip_mb.h"
#include "mpu.h" /* MPU_GUARD_ROOM */

#define DOIP_PORT  13400
#define IDENT_PER_PASS 4 /* identification requests answered per 200 ms service pass */
#define TCP_WINDOW 2048

static UCHAR doip_thread_stack[4096 + MPU_GUARD_ROOM] __attribute__((aligned(8))); /* runs the V loop */
static UCHAR svc_thread_stack[2048 + MPU_GUARD_ROOM] __attribute__((aligned(8)));

static TX_THREAD doip_thread;
static TX_THREAD svc_thread;
static NX_TCP_SOCKET tcp_sock;
static volatile UINT tcp_connected; /* read by the svc and comm threads too */
static NX_UDP_SOCKET udp_sock;
static volatile UINT sockets_up;

/* bench-observable (SWD) */
volatile ULONG doip_rx_bytes;
volatile ULONG doip_tx_bytes;
volatile ULONG doip_mb_timeouts;
volatile ULONG doip_rt_timeouts; /* routed requests the comm thread did not take in time */
volatile ULONG doip_setup_failed; /* the sockets could not be made: DoIP is down */
volatile ULONG doip_arp_gleaned;  /* requesters whose MAC was taken from their request (#368) */

extern void blobly_doip_run(void);                                          /* generated V loop */
extern int blobly_doip_udp(const unsigned char *req, int len, unsigned char *resp); /* generated */
extern void comm_wake(void);                                                /* comm_glue.c */

void doip_net_seed(unsigned int seed) {
	blob_net_seed(seed);
}

/* ---- the mailbox to the comm thread ------------------------------------------------------- */

/* the doip thread waits this long for the comm thread (which answers within a pass); a request
 * not taken by then is WITHDRAWN, so it is never served after its tester was told it failed */
#define MB_TIMEOUT_MS 2000u

static TX_MUTEX mb_mutex;
static TX_SEMAPHORE mb_done;   /* put by each answer; a stale put is told apart by sequence */
static unsigned char *mb_req;  /* the generated globals, sized by the node's maximum message */
static unsigned char *mb_resp;
static int mb_req_cap;         /* ... and their sizes: a copy never runs past them */
static int mb_resp_cap;
static int mb_req_len;
static int mb_functional;
static int mb_resp_len;
/* the sequence rules: doip_mb.h, host-tested against a reference model (doip_mb_test.v) */
static doip_mb_t mb;

void doip_mb_init(unsigned char *req_buf, int req_cap, unsigned char *resp_buf, int resp_cap) {
	mb_req = req_buf;
	mb_req_cap = req_cap;
	mb_resp = resp_buf;
	mb_resp_cap = resp_cap;
	tx_mutex_create(&mb_mutex, "doip-mb", TX_INHERIT);
	tx_semaphore_create(&mb_done, "doip-mb-done", 0);
}

/* doip thread: post one request and wait for its answer; the answer's length, or -1 when the comm
 * thread did not answer in time, or the request does not fit the mailbox (comm/doip NACKs it). */
int doip_mb_call(const unsigned char *req, int len, int functional, unsigned char *resp, int cap) {
	if (mb_req == NX_NULL || len < 0 || len > mb_req_cap) {
		return -1;
	}
	tx_mutex_get(&mb_mutex, TX_WAIT_FOREVER);
	for (int i = 0; i < len; i++) {
		mb_req[i] = req[i];
	}
	mb_req_len = len;
	mb_functional = functional;
	uint32_t seq = doip_mb_post(&mb);
	tx_mutex_put(&mb_mutex);
	comm_wake();
	ULONG deadline = tx_time_get() + MS_TICKS(MB_TIMEOUT_MS);
	for (;;) {
		ULONG left = deadline - tx_time_get();
		UINT got = (left == 0u || left > MS_TICKS(MB_TIMEOUT_MS))
			? TX_NO_INSTANCE : tx_semaphore_get(&mb_done, left);
		tx_mutex_get(&mb_mutex, TX_WAIT_FOREVER);
		if (doip_mb_collect(&mb, seq)) {
			int n = mb_resp_len;
			if (n > cap) {
				n = -1;
			}
			for (int i = 0; i < n; i++) {
				resp[i] = mb_resp[i];
			}
			tx_mutex_put(&mb_mutex);
			return n;
		}
		if (got != TX_SUCCESS) {
			/* not taken in time: withdraw it — the comm thread is not serving it (it would hold
			 * the mutex), so it is settled, and never counts as served */
			doip_mb_withdraw(&mb, seq);
			tx_mutex_put(&mb_mutex);
			doip_mb_timeouts++;
			return -1;
		}
		tx_mutex_put(&mb_mutex); /* a stale put from an earlier answer: wait on */
	}
}

/* comm thread: the length of a request waiting to be served, with the mailbox now HELD until
 * doip_mb_answer; -1 = none waiting, or the doip thread is mid-copy (next pass). */
int doip_mb_take(int *functional) {
	if (mb_req == NX_NULL || tx_mutex_get(&mb_mutex, TX_NO_WAIT) != TX_SUCCESS) {
		return -1;
	}
	if (!doip_mb_waiting(&mb)) {
		tx_mutex_put(&mb_mutex);
		return -1;
	}
	*functional = mb_functional;
	return mb_req_len;
}

/* comm thread: the answer to the request doip_mb_take returned (written to the response buffer).
 * Releases the mailbox. An answer longer than the buffer is no answer (-1). */
void doip_mb_answer(int n) {
	mb_resp_len = n > mb_resp_cap ? -1 : n;
	doip_mb_serve(&mb);
	tx_mutex_put(&mb_mutex);
	tx_semaphore_put(&mb_done);
}

/* comm thread: 1 once the answer it served last has been ACKNOWLEDGED by the tester (doip_mb.h: a
 * reset waits for it, and an answer still queued dies with a connection that drops) */
#if NX_TCP_ESTABLISHED != DOIP_MB_TCP_ESTABLISHED || NX_TCP_CLOSE_WAIT != DOIP_MB_TCP_CLOSE_WAIT
#error "doip_mb.h: its TCP state numbers are not NetX's"
#endif
int doip_mb_take_sent(void) {
	NX_IP *ip = blob_net_ip();
	/* the socket's state and its transmit queue, read together under the IP instance's mutex (the
	 * IP thread changes both); a connection the doip thread has not opened reads as closed */
	uint32_t state = NX_TCP_CLOSED, unacked = 0u;
	if (tcp_connected) {
		tx_mutex_get(&ip->nx_ip_protection, TX_WAIT_FOREVER);
		state = (uint32_t)tcp_sock.nx_tcp_socket_state;
		unacked = (uint32_t)tcp_sock.nx_tcp_socket_transmit_sent_count;
		tx_mutex_put(&ip->nx_ip_protection);
	}
	return doip_mb_sent_take(&mb, state, unacked);
}

/* server thread: 1 once the response it pushed last has itself been acknowledged */
int doip_mb_take_push_sent(void) {
	NX_IP *ip = blob_net_ip();
	uint32_t state = NX_TCP_CLOSED, unacked = 0u;
	if (tcp_connected) {
		tx_mutex_get(&ip->nx_ip_protection, TX_WAIT_FOREVER);
		state = (uint32_t)tcp_sock.nx_tcp_socket_state;
		unacked = (uint32_t)tcp_sock.nx_tcp_socket_transmit_sent_count;
		tx_mutex_put(&ip->nx_ip_protection);
	}
	return doip_mb_push_sent_take(&mb, state, unacked);
}

/* comm thread: 1 while a dropped connection is not yet taken (a gateway's router waits for it) */
int doip_mb_drop_is_pending(void) {
	tx_mutex_get(&mb_mutex, TX_WAIT_FOREVER);
	int r = doip_mb_drop_pending(&mb);
	tx_mutex_put(&mb_mutex);
	return r;
}

/* comm thread: 1 once a connection has dropped that the request it served last came over */
int doip_mb_take_dropped(void) {
	tx_mutex_get(&mb_mutex, TX_WAIT_FOREVER); /* it may discard a push the doip thread is taking */
	int r = doip_mb_dropped_take(&mb);
	tx_mutex_put(&mb_mutex);
	return r;
}

/* the further response the server thread pushes (a routine's responsePending, then its next one) */
#define MB_PUSH_MAX 24
static unsigned char mb_push[MB_PUSH_MAX];
static int mb_push_len;

/* server thread: push a further response to the request it served last; 0 = too long */
int doip_mb_push_resp(const unsigned char *resp, int n) {
	if (n < 1 || n > MB_PUSH_MAX) {
		return 0;
	}
	tx_mutex_get(&mb_mutex, TX_WAIT_FOREVER);
	for (int i = 0; i < n; i++) {
		mb_push[i] = resp[i];
	}
	mb_push_len = n;
	doip_mb_push(&mb);
	tx_mutex_put(&mb_mutex);
	return 1;
}

/* doip thread: the pushed response it took last has been handed to TCP */
void doip_mb_push_queued(void) {
	tx_mutex_get(&mb_mutex, TX_WAIT_FOREVER);
	doip_mb_push_queue(&mb);
	tx_mutex_put(&mb_mutex);
}

/* doip thread: a pushed response waiting to be sent, copied to resp; its length, or -1 */
int doip_mb_push_get(unsigned char *resp, int cap) {
	int n = -1;
	tx_mutex_get(&mb_mutex, TX_WAIT_FOREVER);
	if (mb_push_len <= cap && doip_mb_push_take(&mb)) {
		n = mb_push_len;
		for (int i = 0; i < n; i++) {
			resp[i] = mb_push[i];
		}
	}
	tx_mutex_put(&mb_mutex);
	return n;
}

/* ---- the route channel (a gateway, REQ-NET-019) --------------------------------------------- *
 * A diagnostic message for a node behind the gateway goes to the comm thread's router
 * (comm/diagroute), which forwards it on that node's bus and answers here at once whether it did;
 * the node's answers come back later, one at a time, through the answer slot. Its own mutex and
 * sequence (the mailbox's post / take / serve / withdraw / collect rules, doip_mb.h, on a second
 * state): a routed request never stands in for the answer a pending reset waits on. */

static TX_MUTEX rt_mutex;
static TX_SEMAPHORE rt_done;
static doip_mb_t rt;
static unsigned char *rt_req; /* the generated global, sized by the gateway's maximum message; NULL = no routes */
static int rt_req_cap;
static int rt_req_len;
static int rt_idx;
static uint32_t rt_conn;
static uint32_t rt_ticket;
static int rt_code;
/* the answer slot: one answer of a routed node on its way to the doip thread (len -1 = empty) */
static unsigned char *rt_ans;
static int rt_ans_cap;
static int rt_ans_len = -1;
static uint16_t rt_ans_from;
static uint32_t rt_ans_ticket;
/* connections ended (stream_recycle), and the router's last reading: the comm thread cancels the
 * exchange of a tester that went — its answers must not wait for nobody (the doip thread may sit in
 * the next accept for as long as no tester comes) */
static volatile uint32_t rt_ends;
static uint32_t rt_ends_seen;

/* the ticket of the exchange the router still holds, 0 = none, and when the comm thread last said so:
 * written by the comm thread each pass, read by the doip thread (aligned words; a torn pair is one
 * pass's misreading, put right by the next) */
static volatile uint32_t rt_live;
static volatile ULONG rt_live_at;
/* a reading older than this is not believed: a comm thread that stopped passing runs no router
 * timer either, and must not keep the doip thread polling at its fastest for ever */
#define RT_LIVE_FRESH_MS 1000u

/* comm thread: the router's live exchange (diagroute.Router.live_ticket) */
void doip_rt_live(uint32_t ticket) {
	rt_live_at = tx_time_get();
	rt_live = ticket;
}

/* doip thread: 1 while the router still holds the exchange of request `ticket`, as the comm thread
 * said within RT_LIVE_FRESH_MS */
int doip_rt_is_live(uint32_t ticket) {
	return ticket != 0u && rt_live == ticket
		&& tx_time_get() - rt_live_at <= MS_TICKS(RT_LIVE_FRESH_MS);
}

void doip_rt_init(unsigned char *req_buf, int req_cap, unsigned char *ans_buf, int ans_cap) {
	rt_req = req_buf;
	rt_req_cap = req_cap;
	rt_ans = ans_buf;
	rt_ans_cap = ans_cap;
	tx_mutex_create(&rt_mutex, "doip-rt", TX_INHERIT);
	tx_semaphore_create(&rt_done, "doip-rt-done", 0);
}

/* doip thread: hand a routed request to the router and wait for its verdict (0 = forwarded, else
 * the NACK code); -1 when the comm thread did not take it in time (withdrawn, never forwarded), or
 * the request does not fit the channel. */
int doip_rt_call(int idx, const unsigned char *req, int len, uint32_t conn, uint32_t ticket) {
	if (rt_req == NX_NULL || len < 0 || len > rt_req_cap) {
		return -1;
	}
	tx_mutex_get(&rt_mutex, TX_WAIT_FOREVER);
	for (int i = 0; i < len; i++) {
		rt_req[i] = req[i];
	}
	rt_req_len = len;
	rt_idx = idx;
	rt_conn = conn;
	rt_ticket = ticket;
	uint32_t seq = doip_mb_post(&rt);
	tx_mutex_put(&rt_mutex);
	comm_wake();
	ULONG deadline = tx_time_get() + MS_TICKS(MB_TIMEOUT_MS);
	for (;;) {
		ULONG left = deadline - tx_time_get();
		UINT got = (left == 0u || left > MS_TICKS(MB_TIMEOUT_MS))
			? TX_NO_INSTANCE : tx_semaphore_get(&rt_done, left);
		tx_mutex_get(&rt_mutex, TX_WAIT_FOREVER);
		if (doip_mb_collect(&rt, seq)) {
			int code = rt_code;
			tx_mutex_put(&rt_mutex);
			return code;
		}
		if (got != TX_SUCCESS) {
			doip_mb_withdraw(&rt, seq); /* the router never saw it: settled, not forwarded */
			tx_mutex_put(&rt_mutex);
			doip_rt_timeouts++;
			return -1;
		}
		tx_mutex_put(&rt_mutex); /* a stale put from an earlier verdict: wait on */
	}
}

/* comm thread: a routed request waiting (copied to the request buffer), with the channel HELD until
 * doip_rt_answer; its length, or -1 = none waiting (or the doip thread is mid-copy: next pass). */
int doip_rt_take(int *idx, uint32_t *conn, uint32_t *ticket) {
	if (rt_req == NX_NULL || tx_mutex_get(&rt_mutex, TX_NO_WAIT) != TX_SUCCESS) {
		return -1;
	}
	if (!doip_mb_waiting(&rt)) {
		tx_mutex_put(&rt_mutex);
		return -1;
	}
	*idx = rt_idx;
	*conn = rt_conn;
	*ticket = rt_ticket;
	return rt_req_len;
}

/* comm thread: the router's verdict on the request doip_rt_take returned. Releases the channel. */
void doip_rt_answer(int code) {
	rt_code = code;
	doip_mb_serve(&rt);
	tx_mutex_put(&rt_mutex);
	tx_semaphore_put(&rt_done);
}

/* comm thread: an answer of routed node `from` to request `ticket` into the slot; 0 = the slot is
 * still full (try again next pass). An answer longer than the slot is dropped (1: taken, never
 * framed) — the router's answers are bounded by the same maximum, so none should be. */
int doip_rt_put(uint16_t from, uint32_t ticket, const unsigned char *data, int n) {
	if (rt_ans == NX_NULL || n < 0) {
		return 0;
	}
	if (n > rt_ans_cap) {
		return 1;
	}
	tx_mutex_get(&rt_mutex, TX_WAIT_FOREVER);
	if (rt_ans_len >= 0) {
		tx_mutex_put(&rt_mutex);
		return 0;
	}
	for (int i = 0; i < n; i++) {
		rt_ans[i] = data[i];
	}
	rt_ans_from = from;
	rt_ans_ticket = ticket;
	rt_ans_len = n;
	tx_mutex_put(&rt_mutex);
	return 1;
}

/* doip thread: the answer in the slot, emptying it — its length (the bytes stay in the answer
 * buffer until the next put, which the empty slot now allows only after this thread sent them:
 * the doip thread frames them before it takes again), or -1 = none */
int doip_rt_get(uint16_t *from, uint32_t *ticket) {
	int n = -1;
	tx_mutex_get(&rt_mutex, TX_WAIT_FOREVER);
	if (rt_ans_len >= 0) {
		n = rt_ans_len;
		*from = rt_ans_from;
		*ticket = rt_ans_ticket;
	}
	tx_mutex_put(&rt_mutex);
	return n;
}

/* comm thread: 1 once a connection has ended since it last asked (reported once) */
int doip_rt_take_ended(void) {
	uint32_t e = rt_ends;
	if (e == rt_ends_seen) {
		return 0;
	}
	rt_ends_seen = e;
	return 1;
}

/* doip thread: the answer it got has been framed and sent (or dropped): the slot is free */
void doip_rt_done(void) {
	tx_mutex_get(&rt_mutex, TX_WAIT_FOREVER);
	rt_ans_len = -1;
	tx_mutex_put(&rt_mutex);
}

/* ---- the TCP byte pipe -------------------------------------------------------------------- */

static NX_PACKET *rx_pending; /* partially consumed receive (packet > caller's buf) */
static ULONG rx_pending_off;
static volatile UINT listening; /* the TCP listener is opened by the first receive (doip_stream_recv) */

/* ISO 13400 inactivity: T_TCP_Initial_Inactivity (default 2 s: a connection that never activates
 * routing must not hold the one server socket — measured from ACCEPT, so trickled bytes don't
 * extend it), T_TCP_General_Inactivity (default 5 min idle after activation). Set from [doip] by
 * doip_net_timers before the threads exist (comm/doip policy.v bounds them). */
static doip_idle_t idle = {2u * NX_IP_PERIODIC_RATE, 300u * NX_IP_PERIODIC_RATE, 0u, 0u, 0};

/* ms to ticks in 64 bits, saturated: MS_TICKS is 32-bit and policy.v's bounds assume a 1 kHz tick */
static ULONG ms_ticks_sat(unsigned int ms) {
	unsigned long long t = (unsigned long long)ms * TX_TIMER_TICKS_PER_SECOND / 1000u;
	return t > 0xFFFFFFFFull ? (ULONG)0xFFFFFFFFul : (ULONG)t;
}

void doip_net_timers(unsigned int initial_ms, unsigned int general_ms) {
	idle.initial = (uint32_t)ms_ticks_sat(initial_ms);
	idle.general = (uint32_t)ms_ticks_sat(general_ms);
}

/* drop the connection and return the socket to listening; the comm thread hears of it */
static int stream_recycle(void) {
	if (rx_pending) {
		nx_packet_release(rx_pending);
		rx_pending = NX_NULL;
	}
	nx_tcp_socket_disconnect(&tcp_sock, NX_IP_PERIODIC_RATE);
	nx_tcp_server_socket_unaccept(&tcp_sock);
	nx_tcp_server_socket_relisten(blob_net_ip(), DOIP_PORT, &tcp_sock);
	tcp_connected = 0;
	tx_mutex_get(&mb_mutex, TX_WAIT_FOREVER); /* the push slot is the server thread's too */
	doip_mb_drop(&mb);
	tx_mutex_put(&mb_mutex);
	rt_ends = rt_ends + 1u; /* a gateway's router cancels the exchange of the tester that went */
	comm_wake();
	return -1;
}

/* one call = accept-if-needed + one bounded receive. >0 = bytes copied; 0 = idle; -1 = the
 * connection dropped (socket back to listening; the V side resets its DoIP state).
 *
 * accept MUST wait forever: a timed-out NetX accept returns the socket to LISTEN without clearing
 * bound_next, and the next accept sends a SYN-ACK to a null address and trips an NX_ASSERT that
 * wedges the IP thread (bench-paid on examples/h735_doip). One that fails for another reason leaves it
 * so too, below. timeout_ticks bounds the receive. */
int doip_stream_recv(unsigned char *buf, int max, unsigned int timeout_ticks) {
	/* the listener opens when the loop is first ready to serve (after the boot announcements), so a
	 * tester cannot queue a connection whose initial timer would only start later */
	if (!listening) {
		if (nx_tcp_server_socket_listen(blob_net_ip(), DOIP_PORT, &tcp_sock, 1, NX_NULL) != NX_SUCCESS) {
			doip_setup_failed = 1; /* DoIP stays down: park rather than spin */
			for (;;) {
				tx_thread_sleep(TX_TIMER_TICKS_PER_SECOND);
			}
		}
		listening = 1;
	}
	if (!tcp_connected) {
		if (nx_tcp_server_socket_accept(&tcp_sock, NX_WAIT_FOREVER) != NX_SUCCESS) {
			/* the tester went before the connection stood: it reset it, or never answered the
			 * SYN-ACK. The socket is as after a timed-out accept, so it listens anew first. */
			nx_tcp_server_socket_unaccept(&tcp_sock);
			nx_tcp_server_socket_relisten(blob_net_ip(), DOIP_PORT, &tcp_sock);
			return 0;
		}
		tcp_connected = 1;
		doip_idle_accept(&idle, (uint32_t)tx_time_get());
	}
	/* no receive waits past the inactivity deadline that is running (doip_idle.h): bytes arriving
	 * after it are never served on a connection that should already be closed */
	uint32_t left = doip_idle_left(&idle, (uint32_t)tx_time_get());
	if (left == 0u) {
		return stream_recycle();
	}
	if (timeout_ticks > left) {
		timeout_ticks = (unsigned int)left;
	}
	if (!rx_pending) {
		UINT s = nx_tcp_socket_receive(&tcp_sock, &rx_pending, timeout_ticks);
		if (s != NX_SUCCESS) {
			rx_pending = NX_NULL;
			if (s == NX_NO_PACKET) {
				return doip_idle_left(&idle, (uint32_t)tx_time_get()) == 0u ? stream_recycle() : 0;
			}
			return stream_recycle(); /* peer closed, or an error */
		}
		rx_pending_off = 0;
	}
	/* a packet larger than the caller's buffer is kept and continued next call */
	ULONG got = 0;
	nx_packet_data_extract_offset(rx_pending, rx_pending_off, buf, (ULONG)max, &got);
	rx_pending_off += got;
	if (rx_pending_off >= rx_pending->nx_packet_length) {
		nx_packet_release(rx_pending);
		rx_pending = NX_NULL;
	}
	doip_idle_rx(&idle, (uint32_t)tx_time_get());
	doip_rx_bytes += got;
	return (int)got;
}

/* doip_net_ready: 1 once the TCP listener is open — from then a tester can connect (read by the
 * bootloader's serve loop: a session handed off over DoIP is timed from here, boot.Prog.net_up) */
int doip_net_ready(void) {
	return listening ? 1 : 0;
}

/* the TCP_DATA sockets open now (0 or 1), for entity status asked over UDP — read from the svc
 * thread, a word the doip thread writes */
int doip_stream_open(void) {
	return tcp_connected ? 1 : 0;
}

/* doip_tx_pending: answer bytes handed to TCP that the tester has not acknowledged yet — the comm
 * thread waits for none before it resets the MCU (bounded there), as it waits for the CAN
 * controller's Tx FIFO: bytes in the transmit queue would die with the MCU */
int doip_tx_pending(void) {
	return tcp_connected && tcp_sock.nx_tcp_socket_transmit_sent_count != 0u;
}

/* a failed send recycles the connection (feed already consumed the request, so the answer is
 * unrecoverable — a half-served tester must reconnect, not wait); the V side resets on -1. A send
 * that carried an answer reports it to the comm thread (a reset may be waiting on it). */
int doip_stream_send(const unsigned char *buf, int len) {
	NX_PACKET *p = NX_NULL;
	if (nx_packet_allocate(blob_net_pool(), &p, NX_TCP_PACKET, NX_IP_PERIODIC_RATE) != NX_SUCCESS) {
		return stream_recycle();
	}
	if (nx_packet_data_append(p, (void *)buf, (ULONG)len, blob_net_pool(), NX_IP_PERIODIC_RATE) != NX_SUCCESS ||
	    nx_tcp_socket_send(&tcp_sock, p, NX_IP_PERIODIC_RATE) != NX_SUCCESS) {
		nx_packet_release(p); /* send takes ownership only on success */
		return stream_recycle();
	}
	doip_tx_bytes += (ULONG)len;
	doip_idle_tx(&idle, (uint32_t)tx_time_get()); /* an answer in time restarts T_TCP_General */
	doip_mb_queue(&mb);
	comm_wake();
	return len;
}

/* V-side fatal framing error: NACK already sent, drop the connection */
void doip_stream_drop(void) {
	if (tcp_connected) {
		(void)stream_recycle();
	}
}

void doip_stream_notify_activated(int on) {
	doip_idle_activated(&idle, on);
}

/* the subnet's broadcast address: the node's address with every host bit set (BLOB_NET_NETMASK, the
 * configured subnet, as netx_up.c brings it up; absent, the /24's .255) */
#ifdef BLOB_NET_NETMASK
#define NET_BROADCAST(a) (((a) & BLOB_NET_NETMASK) | ~BLOB_NET_NETMASK)
#else
#define NET_BROADCAST(a) ((a) | 0xFFu)
#endif

void doip_udp_broadcast(const unsigned char *buf, int len) {
	NX_PACKET *p = NX_NULL;
	if (nx_packet_allocate(blob_net_pool(), &p, NX_UDP_PACKET, NX_NO_WAIT) != NX_SUCCESS) {
		return;
	}
	if (nx_packet_data_append(p, (void *)buf, (ULONG)len, blob_net_pool(), NX_NO_WAIT) != NX_SUCCESS ||
	    nx_udp_socket_send(&udp_sock, p, NET_BROADCAST(blob_net_addr()), DOIP_PORT) != NX_SUCCESS) {
		nx_packet_release(p);
	}
}

/* paces the V side's boot announcements (ISO 13400 announce interval) */
void doip_sleep_ms(int ms) {
	tx_thread_sleep(MS_TICKS(ms));
}

/* the entity id: the interface MAC */
void doip_eid(unsigned char eid[6]) {
	NX_IP *ip = blob_net_ip();
	ULONG msw = ip->nx_ip_interface[0].nx_interface_physical_address_msw;
	ULONG lsw = ip->nx_ip_interface[0].nx_interface_physical_address_lsw;
	eid[0] = (unsigned char)(msw >> 8);
	eid[1] = (unsigned char)msw;
	eid[2] = (unsigned char)(lsw >> 24);
	eid[3] = (unsigned char)(lsw >> 16);
	eid[4] = (unsigned char)(lsw >> 8);
	eid[5] = (unsigned char)lsw;
}

/* ---- threads ------------------------------------------------------------------------------ */

/* the requester's MAC, from the frame that carried its request, as its ARP entry when the board has
 * none resolved: the answer then goes straight back instead of waiting on the board's own ARP
 * exchange, whose only retry is NX_ARP_UPDATE_RATE (10 s) later — one lost ARP packet cost the
 * first identification after a flash, while the tester waited 1.2 s (#368). Only for a request
 * that is answered, so a sender of junk takes no slot in the ARP cache. A resolved entry is never
 * overwritten (the IP mutex, which a ThreadX owner may take again, holds the find and the set
 * together, so an ARP reply the IP thread processes cannot land between them), and NetX refuses a
 * peer it would reach through the gateway, whose frames carry the router's MAC. The IP source is
 * not authenticated by the frame — but neither is an ARP packet, and NetX's auto entries accept
 * any of those, resolved entries included. */
static void learn_peer(NX_PACKET *p, ULONG peer_ip) {
	NX_IP *ip = blob_net_ip();
	NX_INTERFACE *ifc = &ip->nx_ip_interface[0];
	ULONG msw = 0, lsw = 0;
	uint32_t gm = 0, gl = 0;
	if (!arp_glean_source(p->nx_packet_data_start, p->nx_packet_ip_header,
	                      (uint32_t)ifc->nx_interface_physical_address_msw,
	                      (uint32_t)ifc->nx_interface_physical_address_lsw, &gm, &gl)) {
		return;
	}
	tx_mutex_get(&ip->nx_ip_protection, TX_WAIT_FOREVER);
	if (nx_arp_hardware_address_find(ip, peer_ip, &msw, &lsw) != NX_SUCCESS &&
	    nx_arp_dynamic_entry_set(ip, peer_ip, (ULONG)gm, (ULONG)gl) == NX_SUCCESS) {
		doip_arp_gleaned++;
	}
	tx_mutex_put(&ip->nx_ip_protection);
}

/* the link poll (which also resyncs MACCR after renegotiation) and the UDP 13400 requests —
 * vehicle identification, entity status, power mode — the V loop parks in accept between
 * testers, so neither can live there */
static void svc_entry(ULONG arg) {
	(void)arg;
	while (!sockets_up) {
		tx_thread_sleep(NX_IP_PERIODIC_RATE / 10);
	}
	for (;;) {
		tx_thread_sleep(NX_IP_PERIODIC_RATE / 5); /* 200 ms */
		blob_net_poll_link();
		NX_PACKET *p;
		/* a bounded number per pass: a flood of requests must not keep this thread from its sleep,
		 * where the doip thread at the same priority runs (the rest wait, or the queue drops them) */
		for (int k = 0; k < IDENT_PER_PASS && nx_udp_socket_receive(&udp_sock, &p, NX_NO_WAIT) == NX_SUCCESS; k++) {
			unsigned char req[64], resp[64];
			ULONG got = 0, peer_ip = 0;
			UINT peer_port = 0;
			nx_udp_packet_info_extract(p, &peer_ip, NX_NULL, &peer_port, NX_NULL);
			nx_packet_data_extract_offset(p, 0, req, sizeof(req), &got);
			int n = blobly_doip_udp(req, (int)got, resp);
			if (n > 0) {
				learn_peer(p, peer_ip);
			}
			nx_packet_release(p);
			if (n <= 0) {
				continue;
			}
			NX_PACKET *r = NX_NULL;
			if (nx_packet_allocate(blob_net_pool(), &r, NX_UDP_PACKET, NX_NO_WAIT) != NX_SUCCESS) {
				continue;
			}
			if (nx_packet_data_append(r, resp, (ULONG)n, blob_net_pool(), NX_NO_WAIT) != NX_SUCCESS ||
			    nx_udp_socket_send(&udp_sock, r, peer_ip, peer_port) != NX_SUCCESS) {
				nx_packet_release(r);
			}
		}
	}
}

static void doip_entry(ULONG arg) {
	(void)arg;
	while (!blob_net_seeded()) {
		tx_thread_sleep(NX_IP_PERIODIC_RATE / 100);
	}
	blob_net_wait_link();
	if (nx_udp_socket_create(blob_net_ip(), &udp_sock, "doip-udp", NX_IP_NORMAL, NX_DONT_FRAGMENT, 0x80, 5) != NX_SUCCESS ||
	    nx_udp_socket_bind(&udp_sock, DOIP_PORT, NX_WAIT_FOREVER) != NX_SUCCESS ||
	    nx_tcp_socket_create(blob_net_ip(), &tcp_sock, "doip-tcp", NX_IP_NORMAL, NX_DONT_FRAGMENT, 0x80,
	                         TCP_WINDOW, NX_NULL, NX_NULL) != NX_SUCCESS) {
		/* DoIP stays down: park rather than run the loop on a half-made socket (which would spin) */
		doip_setup_failed = 1;
		for (;;) {
			tx_thread_sleep(TX_TIMER_TICKS_PER_SECOND);
		}
	}
	sockets_up = 1;
	blobly_doip_run(); /* never returns */
}

/* doip_net_create: NetX and the two DoIP threads, from tx_application_define. ip_prio runs the
 * NetX IP thread, prio the doip and svc threads (below the comm thread that serves them).
 * 0 = done, -1 = a malformed address or a NetX failure (DoIP stays down; the node runs on). */
int doip_net_create(const char *addr, unsigned int ip_prio, unsigned int prio) {
	if (blob_net_up(addr, ip_prio) != 0) {
		return -1;
	}
	nx_tcp_enable(blob_net_ip()); /* only a DoIP image links the TCP engine */
	tx_thread_create(&doip_thread, "doip", doip_entry, 0, doip_thread_stack,
	                 sizeof(doip_thread_stack), prio, prio, TX_NO_TIME_SLICE, TX_AUTO_START);
	tx_thread_create(&svc_thread, "doip-svc", svc_entry, 0, svc_thread_stack,
	                 sizeof(svc_thread_stack), prio, prio, TX_NO_TIME_SLICE, TX_AUTO_START);
	return 0;
}

/* the threads this file runs, for the trace's deterministic ids (trace_bind_thread):
 * 0 = the NetX IP thread, 1 = doip, 2 = doip-svc */
void *doip_net_tcb(int i) {
	switch (i) {
	case 0: return &blob_net_ip()->nx_ip_thread;
	case 1: return &doip_thread;
	case 2: return &svc_thread;
	default: return NX_NULL;
	}
}
