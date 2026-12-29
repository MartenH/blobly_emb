/* xcore_api.h — the functions over a two-core board's shared window, one implementation for every
 * board: boards/common/xcore_owner.c (the owner image, board.mk BOARD_XCORE_OWNER) and
 * xcore_sat.c (a satellite image, BOARD_XCORE_SAT). The map itself is xcore_map.h, which
 * includes this; docs/xcore.md says what each handshake is for. Each core writes its own half of the
 * window and reads the other's. */
#ifndef BLOBLY_XCORE_API_H
#define BLOBLY_XCORE_API_H

#include <stdint.h>

/* --- owner, the window it writes: begin, init each channel, commit — all before
 * xcore_clk_release; then publish --- */
void xcore_owner_begin(void);
void xcore_ow_init(uint32_t off, uint32_t words);
void xcore_owner_commit(void);
void xcore_opub_n(uint32_t off, uint32_t words, const uint32_t *src); /* words = the channel's, as this build has it */
uint32_t xcore_owner_nonce(void);                /* this boot's identity (the lifecycle's boot) */
void xcore_life_pub(const uint32_t *lanes);       /* publish the command (XCORE_LIFE_CMD_WORDS lanes) */
int xcore_life_ack_read(int core, uint32_t *st); /* st = {rd_seq, lanes[3]}: 1 = a newer ack */
const volatile uint32_t *xcore_alive_word(void);  /* the second core's sign of life, for watch.h watch_core */
void xcore_busy_watch(void);                      /* once per load window: which cores report */
int xcore_busy_get(int core);                     /* a core's busy share in basis points, -1 = not reported */

/* --- owner, its ends of the event queues (xevq.h): init with the channels above; `ring` and `end`
 * are offsets in the window of the core that writes each --- */
void xcore_oq_init(uint32_t ring);
int xcore_oq_push(uint32_t ring, uint32_t end, uint32_t cap, uint32_t size, const void *item);
int xcore_oq_room(uint32_t ring, uint32_t end, uint32_t cap); /* 1 = the satellite takes at once, and a push now is queued */
void xcore_oq_drop(uint32_t ring, uint32_t n);
int xcore_uq_pending(uint32_t ring, uint32_t end, uint32_t cap);
int xcore_uq_pop(uint32_t ring, uint32_t end, uint32_t cap, uint32_t size, void *item, uint32_t *lost);

/* --- owner, what the satellites write --- */
void xcore_layout_request(void); /* before the satellite is released: a new request nonce */
int xcore_layout_ok(void);       /* 1 = a satellite of this build acknowledged this boot's request */
int xcore_poll(int i, uint32_t *a, uint32_t *b); /* pair slot i: 1 = newer than the last poll */
int xcore_poll_n(uint32_t off, uint32_t words, uint32_t *rd_seq, uint32_t *dst); /* a window channel */
uint16_t xcore_load_get(int core); /* a satellite core's per-mille scheduler load, 0 until it has started in this boot */
void xcore_trace_req(uint32_t op); /* the two-core trace handoff: XCORE_TRC_OP_* */
int xcore_trace_ready(void);
int xcore_trace_offset(int32_t *off_us, uint32_t *bound_us);
uint32_t xcore_trace_count(void);
unsigned char *xcore_trace_buf(void);

/* --- both: where a shared buffer pool's part lies, `off` into the half the owner writes and into the
 * half the satellite writes (bulk.h bulk_parts) --- */
void *xcore_bulk_own(uint32_t off);
void *xcore_bulk_sat(uint32_t off);

/* --- the board's or the image's: the owner's clocks stand, release the satellite
 * (xcore_layout_request, whatever the satellite needs first, then xcore_clk_release) --- */
void xcore_clocks_ready(void);

/* --- the doorbell (board.mk BOARD_DOORBELL, or doorbell_none.c): the satellite interrupts the
 * owner when it has moved a buffer of a pool they share, so that what waits for it there looks at
 * once. It carries nothing, and is never needed for correctness: whoever is woken looks in the
 * pool, and looks on its own clock too --- */
void xcore_doorbell_open(void); /* owner, before it releases the satellite: a ring can be sent */
void xcore_doorbell_arm(void);  /* owner, once what the handler wakes exists: a ring interrupts */
void xcore_doorbell_rung(void); /* owner, generated: called by the handler, wakes what holds an end */
void xcore_doorbell_ring(void); /* satellite, after bulk_publish or bulk_release */

/* --- satellite, the owner-written window: st = {owner nonce, rd_seq, lanes[words]}; 1 = the
 * lanes hold a value published in this owner boot, 0 = default (lanes zero) --- */
int xcore_down_read(uint32_t off, uint32_t words, uint32_t *st);
uint32_t xcore_sat_boot(void);         /* the owner nonce this satellite was released under, 0 = none */
int xcore_life_cmd_read(uint32_t *st); /* st = {owner nonce, rd_seq, lanes[4]}: as xcore_down_read */
void xcore_life_ack_init(int core);    /* this core's cell, once per boot, after xcore_sat_boot */
void xcore_life_ack_pub(int core, const uint32_t *lanes); /* this core's acknowledgement (3 lanes) */
void xcore_busy_pub(int core, int bp); /* this core's busy share into its slot */

/* --- satellite, what it writes: boot is wait, retract, init, publish --- */
void xcore_wait_clocks(void);    /* park until released, and note the release as taken */
void xcore_layout_retract(void); /* first act at boot, before any channel init */
void xcore_ioc_init(void);       /* the pair pool */
void xcore_xw_init(uint32_t off, uint32_t words); /* a window channel this image writes */
void xcore_uq_init(uint32_t ring); /* an event queue this image sends into, and its ends of them */
int xcore_uq_push(uint32_t ring, uint32_t end, uint32_t cap, uint32_t size, const void *item);
void xcore_uq_drop(uint32_t ring, uint32_t n);
int xcore_oq_pending(uint32_t ring, uint32_t end, uint32_t cap);
int xcore_oq_pop(uint32_t ring, uint32_t end, uint32_t cap, uint32_t size, void *item, uint32_t *lost);
void xcore_oq_taking(uint32_t ring, uint32_t end, int on); /* whether what is queued from here on is passed on at once */
void xcore_layout_publish(void); /* after every init, and again each tick */
void xcore_pub(int i, uint32_t a, uint32_t b);
void xcore_pub_n(uint32_t off, uint32_t words, const uint32_t *src);
void xcore_load_pub(int core, uint16_t pm); /* this core's per-mille scheduler load */
void xcore_trace_service(void);  /* once per tick: the owner's trace request, if any */

#endif
