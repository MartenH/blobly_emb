module diag

import comm.isotp
import comm.uds
import driver.can

// Connection is a node's diagnostic server on its one ISO-TP connection (docs/diagnostics.md §2):
// the link, the UDS server, their buffers, and the ORDER a pass runs them in — protocol behaviour,
// the same on every owner. The owner (a bus bridge on the host; the ThreadX comm thread from R2)
// brings the clock, the channel and the 0x28 gating of its own application frames.
//
// A pass, in this order: housekeep → the owner samples its receive gate → the rx drain hands every
// frame to on_frame (breaking on .request, re-sampling the gate on .served) → serve → produce until
// the channel is not ready.
//
// No field defaults (the _vinit rule; the buffer pointers' nil is a zero value): start from a
// zeroed Connection — a fresh state struct or a __global — and call init() with the request and
// response buffers, max_message bytes each, which the owner provides (generated storage sized by
// the node's [isotp] max_message). The link reassembles into the request buffer and sends from the
// response buffer: the server writes an answer only while the link is idle and reads a request
// before the pass goes on, so neither is touched under a transfer in flight.
pub struct Connection {
pub mut:
	link          isotp.Link
	server        uds.Server
	rx_id         u32 // physical requests
	tx_id         u32 // responses
	functional_id u32 // functional requests, shared by every server on the bus; 0 = none
	// ext: rx_id, tx_id and functional_id are 29-bit identifiers ([isotp] ext, or normal fixed
	// addressing); false = 11-bit. The format is part of the id: a frame of the same number in the
	// other format is not this connection's, and every frame it sends goes out in this format.
	// Set after init() (no field defaults: the _vinit rule)
	ext bool
	// handoff_remote: the bootloader also serves the other transport (DoIP — a [boot] node with
	// [doip], boot/target), so a programming handoff may be asked for over it. False: the server
	// refuses a remote 0x10 02 with conditionsNotCorrect, since a bootloader answering on CAN only
	// would leave the network tester nothing to reconnect to
	handoff_remote bool
	// refresh writes the live-signal DIDs into the server it is handed. It runs right before every
	// dispatch, physical or functional, so a read answers with the value current then. nil = the
	// node has no live DIDs.
	refresh fn (mut srv uds.Server) = unsafe { nil }
	// owner_resets: the owner performs an answered ECUReset itself (reset_due) — a target restarts
	// the MCU once its controller has sent the answer. Otherwise the diagnostic state returns to
	// power-on here, which is all a host bridge can do.
	owner_resets bool
mut:
	req  &u8 = unsafe { nil }
	resp &u8 = unsafe { nil }
	// a request served over another transport (serve_remote): the session in force was set by it
	// (a request that did not change it does not move this), and an answer of its not yet sent —
	// ANY answer: no reset, whichever transport asked for it, may overtake an executed request's
	// answer
	remote_owns bool
	// the passes count_engaged found the connection engaged
	engaged_passes u32
	// the other transport's requests and the reset they may have asked for: uds.RemoteReset, the
	// rule the bootloader keeps too (a reset is due only once no network answer is in flight; a
	// failed bus transfer cannot cancel a network reset; a drop cancels one only while its answer
	// is unacknowledged)
	remote uds.RemoteReset
	// the security level unlocked (server.unlocked) was earned over the other transport. An unlock
	// belongs to the transport that ran 0x27 (or 0x29): a request over the other one sees the server locked
	// (REQ-NET-012 — a network tester never inherits a bus tester's unlock, nor the reverse)
	unlock_remote bool
	// the SecurityAccess exchange in progress (a seed answered, its key not yet sent — or a 0x29
	// challenge answered, its proof not yet sent) per transport, [0] the bus's and [1] the other's: a
	// seed or challenge asked over one is never answerable over the other.
	// Kept with the session ENTRY it began in (server.session_epoch) — any session entry since,
	// re-entering the same session included, by either transport, S3 or a reset, cancels it, as the
	// server cancels its own
	// the other transport's unlock a reset request hid: back if the reset is cancelled, gone with it
	// if it happens
	held_back        u8
	held_back_remote bool // whose it is: it comes back to its owner, and goes with a dropped one
	held_back_epoch  u32  // the session entry it belongs to: a session entry since voids it
	sa_level [2]u8
	sa_seed  [2][uds.seed_len]u8
	sa_epoch [2]u32
	// the transport an owed answer (uds pending.v) goes back on: the other one (true) or the bus —
	// set only when a request MAKES the server owe one, so a request dropped meanwhile over the other
	// transport cannot move it — and a response of it pushed over the other transport and not yet
	// acknowledged (push_sent; forgotten when its connection drops or the server gives the answer
	// up, no_longer_owes)
	pend_remote bool
	push_out    bool
	auth_challenge [2][uds.auth_challenge_len]u8
}

// Rx is what on_frame did with a received frame, for the owner's drain.
pub enum Rx {
	other   // not this connection's
	taken   // consumed; nothing for the owner to do
	request // it completed a request: stop draining, so the request is served before the frames behind it are judged
	served  // a functional request, served on arrival: re-sample what its answer may have changed (0x28's gate)
}

// init configures the link (the flow control this side grants), gives it the owner's request and
// response buffers (`max_message` bytes each, the node's maximum message length) and puts the
// server in the default session with a response capacity of the whole buffer. The owner then sets
// the server's options.
pub fn (mut c Connection) init(rx_id u32, tx_id u32, functional_id u32, bs u8, stmin u8, req &u8, resp &u8, max_message int) {
	c.rx_id = rx_id
	c.tx_id = tx_id
	c.functional_id = functional_id
	c.link.bs = bs
	c.link.stmin = stmin
	// no field defaults on Link: its timers and WFTmax are set here, or a lost FC wedges it
	c.link.init_defaults()
	c.req = req
	c.resp = resp
	c.link.bind_rx(req, max_message)
	c.link.bind_tx(resp, max_message)
	c.server.init(c.link.tx_cap)
}

// housekeep is the top of a pass, before the owner samples its gates: ISO-TP timeouts expire (a
// stale transfer does not make the link look busy), an answer the link gave up on is lost (a reset it
// announced does not happen: REQ-DIAG-028), a reset whose answer has left is applied, and
// S3 is held while the link is busy (ISO 14229-2 starts it once the exchange is over) and only then
// checked — so an expired session is back in default before any frame is judged. (The server holds
// it itself while an answer is owed.)
pub fn (mut c Connection) housekeep(now u64) {
	if !tick_link(mut c.link, now) {
		c.answer_lost() // before the reset is applied: the link is idle, but its answer never left
	}
	c.apply_answered_reset()
	if in_flight(&c.link) || c.remote.inflight || c.push_out {
		c.server.hold_s3(now) // an exchange still in flight on either transport
	}
	was := c.server.pending()
	c.server.tick(now)
	c.no_longer_owes(was)
}

// on_frame takes one received frame. A physical frame feeds the link; a functional request is
// served at once, in bus order, so a functional 0x28 gates the very next frame of the drain. A
// frame is this connection's only when its id AND its format are (REQ-CAN-TP-042): the same
// number as an 11-bit and as a 29-bit id are two different frames.
pub fn (mut c Connection) on_frame(now u64, f &can.Frame) Rx {
	if f.ext != c.ext {
		return .other
	}
	if f.id == c.rx_id {
		return if take_frame(mut c.link, now, f) { Rx.request } else { Rx.taken } // step.v
	}
	if c.functional_id != 0 && f.id == c.functional_id {
		return c.functional(f)
	}
	return .other
}

// functional serves one functional request — a single frame (ISO 15765-2), decoded as the physical
// id decodes one (isotp.single_frame): PCI 0x0N, N = 1..7, in a frame of up to 8 bytes, or behind
// the escape in a longer CAN-FD frame. Nothing queues: while the link is not quiet both ways, or a
// reset is pending, it is dropped, as a busy server does; a functional TesterPresent is periodic and
// simply comes again.
fn (mut c Connection) functional(f &can.Frame) Rx {
	at, n := isotp.single_frame(&f.data[0], int(f.len))
	if n == 0 || n > c.link.rx_cap || !c.link.idle() || c.server.reset_req != 0 {
		return .taken // not a single frame — nothing a functional request may be — or not now
	}
	c.refresh_dids()
	before, held := c.enter(false)
	was := c.server.pending()
	rlen := c.server.handle_functional(&f.data[at], n, c.resp)
	c.owes(was, false)
	c.leave(before, held, false)
	c.remote.asked(false) // a reset asked here is the bus's (none was pending, or this was not served)
	if rlen > 0 && !c.link.send(c.resp, rlen) {
		c.cancel_reset() // never reset unanswered
	}
	// a SUPPRESSED reset (0x11 with bit 7) leaves the link idle: apply it before the next frame of
	// the drain is served under the pre-reset state
	c.apply_answered_reset()
	return .served
}

// serve dispatches the request the link reassembled. One request at a time: it is taken only once
// the previous answer has left, so a pending ECUReset always belongs to the response in flight.
// ISO-TP is half-duplex per connection, so a request that completes while an answer is still being
// sent is a tester protocol violation and is DROPPED — the tester times out and retries; nothing
// waits, so nothing can be reordered behind it.
pub fn (mut c Connection) serve() {
	// nor once a reset is pending: the owner is about to restart, and an answer given now would
	// describe state the restart discards (take_request, step.v — the boot's rule too)
	n := take_request(mut c.link, c.req, c.server.reset_req != 0)
	if n > 0 {
		c.refresh_dids()
		before, held := c.enter(false)
		was := c.server.pending()
		rlen := c.server.handle(c.req, n, c.resp)
		c.owes(was, false)
		c.leave(before, held, false)
		c.remote.asked(false)
		if rlen > 0 && !c.link.send(c.resp, rlen) {
			c.cancel_reset() // the answer could not be queued: never reset unanswered
			c.lost_on_bus()
		}
	}
}

// owes: a request just served made the server owe an answer (it was not owing one before): the
// answer goes back over the transport that request came over. A request served — dropped — while
// one is already owed decides nothing.
fn (mut c Connection) owes(was bool, remote bool) {
	if !was && c.server.pending() {
		c.pend_remote = remote
	}
}

// no_longer_owes: the server stopped owing an answer without giving it (its timeout's 0x22, or the
// answer ready at the timeout, given up because the transport never took it: uds pending_tick) —
// so a response of it pushed over the other transport is no longer waited for: its acknowledgement
// may never come (a tester gone without closing), and waiting would hold S3 and every later push
// for ever. The other edge of owes(); an answer given ends by push_step / pending_bus instead.
fn (mut c Connection) no_longer_owes(was bool) {
	if was && !c.server.pending() {
		if c.pend_remote {
			c.push_out = false
		}
		c.pend_remote = false
	}
}

// serve_remote answers a request that arrived over another transport (DoIP) on this same server,
// so both transports share one session (the unlock is per transport: enter/leave); resp holds
// max_message bytes. The
// answer leaves over that transport, so a reset it asks for is due only once the owner reports it
// sent (remote_sent), and is abandoned with a connection that drops first (remote_dropped). Once a
// reset is due nothing is served, as on the bus.
pub fn (mut c Connection) serve_remote(req &u8, n int, functional bool, resp &u8) int {
	// whatever the answer — none included — the transport sends its own acknowledgement (DoIP acks
	// every diagnostic message), and no reset may overtake it
	c.remote.begin()
	if n < 1 || c.server.reset_req != 0 {
		return 0
	}
	c.refresh_dids()
	before, held := c.enter(true)
	c.server.handoff_elsewhere = !c.handoff_remote
	was := c.server.pending()
	rlen := if functional {
		c.server.handle_functional(req, n, resp)
	} else {
		c.server.handle(req, n, resp)
	}
	c.server.handoff_elsewhere = false
	c.owes(was, true)
	c.leave(before, held, true)
	if c.server.reset_req != 0 {
		c.remote.asked(true)
	}
	return rlen
}

// push_step: the next response of an answer owed over the other transport (uds pending.v — a
// responsePending, or the final answer) into out (cap bytes), for the owner to push to that
// transport's tester (driver/doipnet push_resp), or 0. Only once the response before it has been
// acknowledged: the request's own answer (remote_sent), then each push (push_sent). The owner then
// reports whether the push was taken (pushed).
pub fn (mut c Connection) push_step(out &u8, cap int) int {
	if !c.pend_remote || !c.server.pending() || c.push_out || c.remote.inflight {
		return 0
	}
	n := c.owed_step(out, cap)
	if n > 0 {
		c.push_out = true
	}
	return n
}

// owed_step: the server's next response of the owed answer, computed as the transport that owes
// it sees the server — its own unlock in force, the other's hidden, as for a request (enter /
// leave): an owed 0x29 unlocks a level in a step, and that unlock is the owing transport's
// (REQ-NET-012), never the other one's
fn (mut c Connection) owed_step(out &u8, cap int) int {
	owing := c.pend_remote
	before, held := c.enter(owing)
	n := c.server.pending_step(out, cap)
	c.leave(before, held, owing)
	return n
}

// pushed: whether the response push_step gave was taken by the transport; one it refused goes
// again (a responsePending at once; a final answer is lost, as any answer may be)
pub fn (mut c Connection) pushed(ok bool) {
	if !ok {
		c.push_out = false
		c.server.pending_lost()
	}
}

// push_sent: the response pushed last has been acknowledged by the tester
pub fn (mut c Connection) push_sent() {
	c.push_out = false
}

// remote_sent: the other transport has sent the answer serve_remote gave.
pub fn (mut c Connection) remote_sent() {
	c.remote.sent()
}

// remote_dropped: the other transport's connection is gone. A reset whose answer it never had
// acknowledged is abandoned; one whose answer was acknowledged still happens (a tester disconnects
// right after it, or a request pipelined behind it is what dropped) — uds.RemoteReset.
// If the session in force was entered over it, the server returns to the default session (a reset
// the bus asked for still stands), and an unlock it earned ends either way — neither outlives the
// tester that opened it. A bus tester that entered the session since keeps it; requests that
// changed nothing decide nothing.
pub fn (mut c Connection) remote_dropped() {
	// an answer owed to it is no one's now (the work it waited for is asked to stop); one owed to
	// the bus stands, and is answered 0x22 if the session below ends (uds stop_routines)
	if c.pend_remote && c.server.pending() {
		c.server.pending_abandon()
	}
	c.pend_remote = false
	c.push_out = false
	if c.remote.dropped() {
		c.cancel_reset() // its own reset, whose answer was never acknowledged
	}
	if c.remote_owns {
		c.server.end_session() // a reset the other transport asked for still happens
	}
	c.remote_owns = false
	// whoever owns the session, an unlock the dropped tester earned ends with it, and so does its
	// half-done exchange (a seed or a 0x29 challenge) — the next connection authenticates for itself
	if c.unlock_remote {
		c.server.relock(c.server.unlocked) // the unlock, and the controls and routines it gated
	}
	c.unlock_remote = false
	if c.held_back_remote {
		c.server.relock(c.held_back) // and those behind its hidden unlock
		c.held_back = 0 // a hidden unlock of the dropped tester's is not handed back to anyone
	}
	c.sa_level[1] = 0
}

// remote_unlocked: the security level the network tester holds on this server now, 0 = none — an
// unlock it earned over its own transport (REQ-NET-012); a bus tester's never counts. A gateway's
// router routes for the network tester only while it holds the configured level (REQ-NET-020).
pub fn (c &Connection) remote_unlocked() u8 {
	return if c.unlock_remote { c.server.unlocked } else { u8(0) }
}

// enter: before a request over one transport — the session entry it starts in, and the unlock the OTHER
// transport holds, hidden for the request (0 = none hidden); its own exchange in progress loaded
fn (mut c Connection) enter(remote bool) (u32, u8) {
	before := c.server.session_epoch
	mut held := u8(0)
	if c.server.unlocked != 0 && c.unlock_remote != remote {
		held = c.server.unlocked
		c.server.unlocked = 0
	}
	// this transport's own exchange in progress, if its session still stands
	i := if remote { 1 } else { 0 }
	c.server.sa_level = if c.sa_epoch[i] == c.server.session_epoch { c.sa_level[i] } else { u8(0) }
	// element by element: V3 can type `[uds.seed_len]u8` and uds's own `[seed_len]u8` as two types
	// when diag is reached through another module (comm.diagroute), and refuses the whole-array copy
	for k in 0 .. uds.seed_len {
		c.server.sa_seed[k] = c.sa_seed[i][k]
	}
	for k in 0 .. uds.auth_challenge_len {
		c.server.auth_challenge[k] = c.auth_challenge[i][k]
	}
	return before, held
}

// leave: after it. An unlock the request earned is this transport's; a hidden one comes back
// unless the request ended it for everyone (a session change relocks, as does a reset). A request
// that changed the session makes its transport the session's owner (remote_dropped).
fn (mut c Connection) leave(before u32, held u8, remote bool) {
	i := if remote { 1 } else { 0 }
	c.sa_level[i] = c.server.sa_level
	for k in 0 .. uds.seed_len {
		c.sa_seed[i][k] = c.server.sa_seed[k]
	}
	for k in 0 .. uds.auth_challenge_len {
		c.auth_challenge[i][k] = c.server.auth_challenge[k]
	}
	c.sa_epoch[i] = c.server.session_epoch
	if c.server.unlocked != 0 {
		c.unlock_remote = remote
	} else if held != 0 && c.server.session_epoch == before {
		if c.server.reset_req == 0 {
			c.server.unlocked = held
		} else {
			c.held_back = held
			c.held_back_remote = !remote
			c.held_back_epoch = c.server.session_epoch
		}
	}
	if c.server.session_epoch != before {
		c.remote_owns = remote
	}
}

// produce yields the next frame of the answer in flight, paced by the peer's flow control, for the
// owner to send. Ask only while the channel is ready: poll counts the frame as sent.
pub fn (mut c Connection) produce(now u64, mut f can.Frame) bool {
	return next_frame(mut c.link, c.tx_id, c.ext, now, mut f)
}

// pump sends the answer in flight on `ch` while it is ready (step.v pump; a can.Channel on every
// owner): a frame the channel refuses aborts the transfer, and the answer is lost — a reset it
// announced does not happen. First, a response of an answer the bus owes (uds pending.v: a
// responsePending, or the final answer once the work is done) is queued while the link is free to
// send it: the one place an owed answer leaves on the bus, so an owner that does not pump sends none.
pub fn (mut c Connection) pump[H](now u64, mut ch H) {
	c.pending_bus()
	if !pump(mut c.link, c.tx_id, c.ext, now, mut ch) {
		c.answer_lost()
	}
}

// pending_bus: the next response of an answer owed on the bus, onto the link once it is free (a
// responsePending is a single frame; the final answer may be segmented)
fn (mut c Connection) pending_bus() {
	if c.pend_remote || !c.server.pending() || c.link.busy() || c.server.reset_req != 0 {
		return
	}
	n := c.owed_step(c.resp, c.link.tx_cap)
	if n > 0 && !c.link.send(c.resp, n) {
		c.server.pending_lost()
	}
}

// lost_on_bus: a response of an answer the bus owes did not leave: the next responsePending goes
// in the next pass
fn (mut c Connection) lost_on_bus() {
	if !c.pend_remote {
		c.server.pending_lost()
	}
}

// abort_tx: the channel refused a frame produce already counted as sent, so the rest of the answer
// cannot be reassembled — the transfer is abandoned (the tester retries, as on any bus error) and a
// reset whose answer was lost is never performed.
pub fn (mut c Connection) abort_tx() {
	c.link.abort_tx()
	c.answer_lost()
}

// answer_lost: the bus answer in flight was abandoned — a frame refused, or the link gave it up (its
// first frame could not leave, no flow control came) — a reset it announced is cancelled, unless
// the other transport asked for it (that answer was not this one)
fn (mut c Connection) answer_lost() {
	if !c.remote.reset {
		c.cancel_reset()
	}
	c.lost_on_bus()
}

// active: an exchange is in flight, an answer is owed (uds pending.v) or a non-default session is
// open — while it is, the owner keeps its network awake (a session must not sleep under the tester,
// nor an answer be stranded).
pub fn (c &Connection) active() bool {
	return !c.link.idle() || c.engaged()
}

// engaged: a non-default session is open or an answer is owed — what outlasts an exchange; an
// exchange in flight alone is not.
pub fn (c &Connection) engaged() bool {
	return c.server.pending() || c.server.session != uds.session_default
}

// count_engaged counts this pass if the connection is engaged and returns the passes counted from
// start (wrapping), so a reader that samples less often than the owner's pass sees an engagement
// that began and ended in between.
pub fn (mut c Connection) count_engaged() u32 {
	if c.engaged() {
		c.engaged_passes++
	}
	return c.engaged_passes
}

// reset_due is the ECUReset kind — or uds.reset_into_boot, the programming handoff, which the owner
// performs as a reset with the boot request cell written first — whose answer has left the link,
// or the other transport that carried it (remote_sent), (0 = none) — for an owner that performs the reset itself
// (`owner_resets`). The link being done is not the wire being done: the
// owner still waits for its controller to transmit the answer (REQ-BOOT-012). Nor does a reset
// overtake a response pushed over the other transport and not yet acknowledged (push_out — an owed
// answer's final one included, which the server no longer tracks once it gave it): it waits until
// the push is acknowledged or dropped with its connection, the bound remote.inflight has too.
pub fn (c &Connection) reset_due() u8 {
	if c.server.reset_req != 0 && !c.link.busy() && !c.remote.inflight && !c.push_out {
		return c.server.reset_req
	}
	return 0
}

// reset_asked_remotely: the pending reset was asked over the other transport — for a handoff, the
// transport the bootloader's session belongs to (boards/common/bootcell.h BOOTCELL_REQ_HANDOFF_NET).
pub fn (c &Connection) reset_asked_remotely() bool {
	return c.remote.reset
}

// apply_answered_reset: ECUReset is two-phase — once its answer has left, the diagnostic state
// returns to power-on. An owner that resets itself does it instead (reset_due).
fn (mut c Connection) apply_answered_reset() {
	if !c.owner_resets && c.reset_due() != 0 {
		c.server.reset_state()
		c.held_back = 0
	}
}

// cancel_reset: a reset whose answer was lost does not happen — and what its request hid, the
// other transport's unlock, comes back
fn (mut c Connection) cancel_reset() {
	c.server.reset_req = 0
	if c.held_back != 0 && c.server.unlocked == 0 && c.held_back_epoch == c.server.session_epoch {
		c.server.unlocked = c.held_back
		c.unlock_remote = c.held_back_remote
	}
	c.held_back = 0
}

// refresh_now brings the live DIDs up to date outside a dispatch — the fault memory reads its
// snapshots from them (comm/fault capture).
pub fn (mut c Connection) refresh_now() {
	c.refresh_dids()
}

fn (mut c Connection) refresh_dids() {
	if c.refresh != unsafe { nil } {
		c.refresh(mut c.server)
	}
}
