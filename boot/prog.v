module boot

// The programming session — UDS services 0x29/0x31/0x34/0x36/0x37/0x11 layered
// on comm/uds's Server (which keeps 0x10/0x22/0x2E/0x3E). Transport-agnostic by
// construction (REQ-BOOT-006): requests arrive as reassembled byte blocks from
// WHATEVER transport binding feeds it (ISO-TP/CAN today, DoIP later), and block
// pacing is the transport's business — this layer sees only bytes.
//
// Flash access goes through FlashOps hooks so the same session logic runs against
// RAM in unit tests, a file in the vcan simulator, and the boards-layer flash
// driver on target. Program granularity is `prog_word` bytes (32 on STM32H7) —
// transfer data is staged and programmed in whole words; the tail pads with 0xFF.

import comm.uds
import bcrypto

pub const prog_word = u32(32) // program granularity (STM32H7 flash word)

// min_message is the shortest maximum message length a bootloader's connection may have: the
// longest request it must take whole, the 0x29 proof (the service and sub-function bytes and a
// 64-byte signature).
pub const min_message = 2 + 64

// block_data_for is the TransferData data a connection of `max_message` bytes carries per block:
// the message less the 0x36 service and block-counter bytes, in whole program units (so a block
// programs whole flash words and leaves nothing staged between blocks) — 512 at the default 520,
// 4064 at 4095. 0 when not even one unit fits (REQ-BOOT-020).
pub fn block_data_for(max_message int) int {
	w := int(prog_word)
	if max_message - 2 < w {
		return 0
	}
	return (max_message - 2) / w * w
}

// negative-response codes used here
const nrc_incorrect_length = u8(0x13)
const nrc_conditions_not_correct = u8(0x22)
const nrc_request_sequence_error = u8(0x24)
const nrc_request_out_of_range = u8(0x31)
const nrc_security_access_denied = u8(0x33)
const nrc_invalid_key = u8(0x35)
const nrc_general_programming_failure = u8(0x72)
const nrc_wrong_block_sequence = u8(0x73)
const nrc_busy_repeat = u8(0x21)
const nrc_response_pending = u8(0x78)

// the routine work answered responsePending and done a unit at a time (Prog.step)
const work_erase = u8(1)
const work_check = u8(2)
// the routine is done; only its answer (0x71, or 7F 31 72) is still on its way: held, like every
// response it gives, until the transport confirms it, and sent again if lost
const work_answer = u8(3)

// how often a routine's lost 0x78 is sent again before the routine ends refused
pub const work_resend_max = u8(3)

// routine ids (0x31 sub 0x01 = start)
pub const routine_erase = u16(0xFF00)
pub const routine_check = u16(0xFF01)

// FlashOps: the target seam (ctx-carrying hooks, the trace-hook pattern — the
// target passes nil and plain functions; tests/sims pass their backing store).
// All addresses are absolute; program len is a multiple of the program unit and
// the region was erased first.
//
// Driver contract notes (portability — the reasons these are HOOKS):
//   - `read` must be fault-tolerant on ECC flashes: a torn (power-cut) word can
//     raise an ECC double-error on read (STM32H7) — the driver absorbs that and
//     returns the bytes it can (garbage is fine; CRC layers above reject it).
//   - `program` failure may still have touched the word: callers must treat a
//     failed program's address as CONSUMED (never re-program it — illegal on
//     ECC flash). When one call spans several hardware pages, pages program in
//     ascending address order, so a cut leaves a prefix + blank/torn tail.
//   - `blank` answers "is this ENTIRE range erased?" (AND over all pages). nil
//     = the caller may use the all-0xFF pattern test (ST/most NOR). On flashes
//     where blankness is a hardware question, not a readable pattern (Infineon
//     DFLASH blank-check), and on ECC parts where a torn word can READ as
//     erased while being unprogrammable, the driver MUST provide it.
pub struct FlashOps {
pub mut:
	ctx     voidptr = unsafe { nil }
	erase   fn (ctx voidptr, addr u32, size u32) bool = unsafe { nil }
	program fn (ctx voidptr, addr u32, data &u8, len u32) bool = unsafe { nil }
	read    fn (ctx voidptr, addr u32, out &u8, len u32) bool = unsafe { nil }
	blank   fn (ctx voidptr, addr u32, len u32) bool = unsafe { nil }
}

// Prog is the bootloader's UDS server: the app region it may touch, the flash
// hooks, and the transfer state machine. Everything fixed-size.
pub struct Prog {
pub mut:
	srv   uds.Server // 0x10/0x22/0x2E/0x3E delegate (sessions, identification DIDs)
	flash FlashOps
	// the ONLY writable window (REQ-BOOT-008): everything outside — including
	// the bootloader's own region — is rejected at erase and download time.
	app_base u32
	app_size u32
	// TWO separate trust anchors — different keys, different custody (see
	// examples/keys). The private halves are NEVER on the ECU.
	//   image_key   — verifies the firmware signature (REQ-BOOT-011). Its private
	//                 half is the RELEASE key (mkimage.seed), an offline/HSM key
	//                 in the build pipeline. Leak ⇒ forged firmware (catastrophic).
	//   session_key — verifies the 0x29 proof (REQ-BOOT-016). Its private half is
	//                 the TESTER key (tester.seed), out in the field with the
	//                 technician. Leak ⇒ start sessions only (annoyance, not RCE).
	// All-zero disables the respective check (tests / a transition build).
	image_key   [32]u8
	session_key [32]u8
	// 0x29 challenge source: the board's TRNG on target, a deterministic source
	// in tests. A null rng leaves the session unlockable (fail-closed).
	rng fn (out &u8, n int) bool = unsafe { nil }
	unlocked        bool
	challenge       [32]u8
	challenge_valid bool
	// transfer state
	erased     bool
	downloading bool
	dl_addr    u32 // next absolute write address
	dl_end     u32
	next_block u8
	// tester-silence clocks (REQ-BOOT-013/014): the owner's heard() stamps last_rx_us and sets
	// `heard` — an explicit validity bit, because 0 is a clock reading like any other,
	// tick() expires the session, idle_return_due() answers the stay-window
	last_rx_us u64
	heard      bool
	// the TransferData data one block carries (block_data_for of the connection's maximum message,
	// set by init): advertised by 0x34, a longer 0x36 refused (REQ-BOOT-020)
	block_data int
	// stage buffer: fills to prog_word, then programs
	stage     [32]u8
	stage_len u32
	// set by 0x11 after the positive response is sent — the owner loop resets
	reset_pending bool
	// Two transports, one server (a node that serves DoIP too, docs/bootloader.md "The DoIP
	// binding"): the transport whose request opened the session in force holds it (0 = none, the
	// default session), and a request over the other is refused conditionsNotCorrect until that
	// session ends — so an unlock earned over one transport is never used over the other.
	owner u8
	// a network request whose answer is not sent yet (DoIP acknowledges every request, answered
	// or not): no reset overtakes it — and whether the pending reset was asked over the network
	remote uds.RemoteReset // comm/uds remote.v: the rule the application's server keeps too
	// the network has been heard in the session it holds: only then does a dropped connection end
	// it — a connection that drops before its first request (a stray peer, a refused activation)
	// is not the tester a handed-off session waits for
	remote_spoke bool
	// the time of the last tick: a network request is stamped with it (the mailbox carries none,
	// and the serve loop ticks every pass)
	clock u64
	// a session handed off over the network: S3 does not time it until the boot's own network is
	// up (net_up) — no tester can reach the boot before — and at most net_wait_us
	await_net bool
	// routine work answered responsePending (0x78) and done a step at a time once that answer has
	// LEFT — on the wire, or acknowledged over the network — because a flash erase stalls the whole
	// chip on a single-bank part, the network stack with it: the erase of one unit
	// (`erase_unit`, the flash sector; 0 = the whole region at once) or the image check per step,
	// a 0x78 between steps, the routine's answer after the last. work_via: the transport that
	// asked, which carries every response. A request meanwhile is answered busyRepeatRequest.
	// This is the bootloader's own responsePending, not comm/uds pending.v's (the application's,
	// for routines an FB runs): the work here runs a unit at a time on this thread behind the wire
	// drain, a request meanwhile is answered 0x21 rather than dropped, a lost 0x78 is resent then
	// given up with 0x72 (an erase cannot be repeated blind), this server's uds.Server is never
	// ticked, and dispatch takes 0x31 before it. Only the announced P2/P2* are shared.
	work      u8
	work_via  u8
	work_addr u32
	work_end  u32
	erase_unit u32
	// The ONE gate of a step, whichever transport: the routine's own preceding response has LEFT.
	// work_out: THE in-flight state — a response of the routine (a 0x78 or its answer) is on its
	// way: handed to the transport, not yet CONFIRMED (a bus drain that completed, or the push's
	// own acknowledgement). work_push: it was pushed (over the network: only the push's own
	// acknowledgement counts, never another request's). work_left / work_lost settle it: left,
	// the next unit may run (work_ready) or, after the answer, the routine is over; lost (a
	// refused, aborted or undrained bus transfer), that response is sent again before anything
	// else (work_resend) — at most work_resend_max times. A lost 0x78 then ends the routine
	// refused; a lost answer is given up. While work != 0, S3 and the stay-window are held.
	work_out    bool
	work_push   bool
	work_ready  bool
	work_resend bool
	work_tries  u8
	work_rsp    [8]u8 // the routine's answer, kept until confirmed (sent again if lost)
	work_rsp_n  int
	// the longest that wait may last: the node's link start-up allowance plus its whole
	// announcement sequence (gen/boot_gen.h BOOT_DOIP_NET_WAIT_MS — every announcement goes out
	// before the DoIP listener opens); 0 = net_wait_default_us
	net_wait_us u64
	// an image downloaded, checked and marked valid since the last erase: what the owner's reset
	// tells the application it starts (the info cell's "programmed", boards/common/bootcell.h). Of
	// this run of the boot manager, not of a session: a session that expired leaves the image it
	// marked. A check over an image nobody downloaded here is not one: `downloaded` says a transfer
	// was completed (0x37) since that erase.
	programmed bool
	downloaded bool
}

// the transports a request reaches the programming server over: the bus (ISO-TP on CAN) and the
// network (DoIP) — the request cell names the one a handoff was asked over (boards/common/bootcell.h)
pub const via_bus = u8(1)
pub const via_net = u8(2)

// handle serves one request from the bus (ISO-TP) — on a node without DoIP, the only transport.
pub fn (mut p Prog) handle(req &u8, req_len int, resp &u8) int {
	return p.handle_via(via_bus, req, req_len, resp)
}

// serve_remote serves one request that arrived over the network (DoIP, through the doip thread's
// mailbox), stamped as tester activity at the last tick. Every network request is in flight until
// remote_sent — its acknowledgement goes out whether or not there is an answer — and none is
// served once a reset is pending. A functional request is not served: the bus side serves none.
pub fn (mut p Prog) serve_remote(req &u8, req_len int, functional bool, resp &u8) int {
	p.remote.begin()
	if req_len < 1 || functional || p.reset_pending {
		return 0
	}
	p.heard_via(via_net, p.clock)
	return p.handle_via(via_net, req, req_len, resp)
}

// remote_sent: the answer serve_remote gave has been ACKNOWLEDGED by the tester (driver/eth/doip_mb.h)
// — queued is not sent: an answer still in TCP's queue dies with a connection that drops, and the
// drop (remote_dropped) then cancels the reset it announced.
pub fn (mut p Prog) remote_sent() {
	p.remote.sent()
	// a routine's answer to its request is an ordinary answer: its acknowledgement (or one TCP
	// gives after it, in order) is that the 0x78 left; a pushed response waits for its own
	if p.work_via == via_net && !p.work_push {
		p.work_left()
	}
}

// push_sent: the response the routine PUSHED over the network (driver/eth/doip_mb.h) has itself
// been acknowledged — the one thing that lets its next step run
pub fn (mut p Prog) push_sent() {
	if p.work_via == via_net && p.work_push {
		p.work_left()
	}
}

// work_left: the routine's response on its way has left (on the wire, or acknowledged)
pub fn (mut p Prog) work_left() {
	if p.work_out {
		p.work_out = false
		p.work_tries = 0
		if p.work == work_answer {
			p.work = 0 // the answer is confirmed: the routine is over
		} else {
			p.work_ready = true
		}
	}
}

// work_lost: the routine's response on its way was lost (a refused, aborted or undrained bus
// transfer): it goes again before any unit runs
pub fn (mut p Prog) work_lost() {
	if p.work_out {
		p.work_out = false
		p.work_resend = true
	}
}

// remote_dropped: the network connection is gone. A reset it asked for whose answer never left is
// abandoned (never reset unanswered); a session it held ends — relocked, a download abandoned —
// since no tester outlives its connection's session.
pub fn (mut p Prog) remote_dropped() {
	if p.remote.dropped() {
		p.reset_pending = false // its own reset, whose answer was never acknowledged
	}
	if p.owner == via_net && p.remote_spoke {
		p.end_session()
	}
	if p.work_via == via_net {
		p.work = 0 // nobody will acknowledge its responses: the routine goes with its connection
	}
}

// net_up: the boot's network is reachable now (its DoIP listener is open). A session handed off
// over it starts its S3 here, the first moment its tester can speak.
pub fn (mut p Prog) net_up(now u64) {
	if p.await_net {
		p.await_net = false
		p.stamp(now)
	}
}

// handle_via: one request over transport `via`, refused while the other holds the session. A
// request while a reset is pending is dropped unanswered, as the bus side drops it.
fn (mut p Prog) handle_via(via u8, req &u8, req_len int, resp &u8) int {
	if req_len < 1 || p.reset_pending {
		return 0
	}
	if p.srv.session != 0x01 && p.owner != 0 && p.owner != via {
		return negative(resp, unsafe { req[0] }, nrc_conditions_not_correct)
	}
	if p.work != 0 && p.work != work_answer {
		return negative(resp, unsafe { req[0] }, nrc_busy_repeat) // a routine still running
	}
	n := p.dispatch(req, req_len, resp)
	if p.work == work_erase || p.work == work_check {
		// the routine just started: its responses go where its request came from, the first being
		// this answer (0x78)
		p.work_via = via
		p.work_out = true
		p.work_push = false
		p.work_ready = false
		p.work_resend = false
		p.work_tries = 0
	}
	p.owner = if p.srv.session == 0x01 { u8(0) } else { via }
	p.remote_spoke = p.owner == via_net
	if p.reset_pending {
		p.remote.asked(via == via_net)
	}
	return n
}

// dispatch: boot services first, everything else delegated to comm/uds.
fn (mut p Prog) dispatch(req &u8, req_len int, resp &u8) int {
	sid := unsafe { req[0] }
	match sid {
		0x10 {
			// DiagnosticSessionControl: a session change DE-AUTHENTICATES (ISO
			// 14229 — security/auth is per-session). Clearing here stops a
			// 0x10 01 -> 0x10 02 sequence from reaching erase/download on a stale
			// unlock. The session itself is still comm/uds's to set.
			p.unlocked = false
			p.challenge_valid = false
			p.downloading = false
			p.erased = false
			return p.srv.handle(req, req_len, resp)
		}
		0x29 { return p.authentication(req, req_len, resp) }
		0x31 { return p.routine_control(req, req_len, resp) }
		0x34 { return p.request_download(req, req_len, resp) }
		0x36 { return p.transfer_data(req, req_len, resp) }
		0x37 { return p.transfer_exit(req, req_len, resp) }
		0x11 { return p.ecu_reset(req, req_len, resp) }
		else { return p.srv.handle(req, req_len, resp) }
	}
}

// init sets the state a freshly-booted programming service runs with. Field
// defaults can't (a __global's initializers live in the never-called _vinit on
// freestanding targets — the H755 bench found seed reading 0 = the
// already-unlocked convention), so every consumer calls this first, with its connection's
// maximum message length — which sets the TransferData block it advertises and takes.
pub fn (mut p Prog) init(max_message int) {
	p.srv.session = 0x01 // default diagnostic session (0x29 auth stays LOCKED)
	p.block_data = block_data_for(max_message)
}

// open_handed_off starts the server in the programming session — for a boot the application
// entered by the 0x10 02 handoff, whose positive answer the tester already holds, so it goes on to
// 0x29 without asking twice (docs/diagnostics.md §6). Locked, like any session entry, and timed
// from `now`: a tester that never speaks loses it to S3 like any other, and then the stay-window
// (REQ-BOOT-014) gives the ECU back to the application.
// `via` is the transport the handoff was asked over, which holds the session; over the network the
// session waits for the boot's own network (net_up) before S3 times it.
pub fn (mut p Prog) open_handed_off(now u64, via u8) {
	p.srv.session = 0x02
	p.owner = via
	p.await_net = via == via_net
	p.remote_spoke = false
	p.unlocked = false
	p.challenge_valid = false
	p.stamp(now)
}

// add_did adds an identification DID the boot answers 0x22 with (REQ-BOOT-009): `n` bytes from
// `data`; false when the table or the DID cannot hold it (nothing is added)
pub fn (mut p Prog) add_did(id u16, data &u8, n int) bool {
	if p.srv.ndid >= uds.max_dids || n < 0 || n > uds.max_did_data {
		return false
	}
	mut d := &p.srv.dids[p.srv.ndid]
	d.id = id
	for i in 0 .. n {
		d.data[i] = unsafe { data[i] }
	}
	d.len = u8(n)
	p.srv.ndid++
	return true
}

// heard stamps bus activity at `now` — every bus request the owner hands to handle(), and the
// bus exchange in flight (comm/diag serve_step). The silence clocks run from it.
pub fn (mut p Prog) heard(now u64) {
	p.heard_via(via_bus, now)
}

// heard_via: activity over `via` counts only when that transport may use the session in force —
// a request the other transport's session refuses keeps nothing alive (S3, the stay-window)
fn (mut p Prog) heard_via(via u8, now u64) {
	if p.srv.session == 0x01 || p.owner == 0 || p.owner == via {
		p.stamp(now)
	}
}

fn (mut p Prog) stamp(now u64) {
	p.last_rx_us = now
	p.heard = true
}

// elapsed: time from `since` to `now`, 0 when `since` is not before `now` — a stamp from a later
// pass, or one the clock has not reached, is no silence (never an unsigned wrap to ~2^64)
fn elapsed(now u64, since u64) u64 {
	return if now > since { now - since } else { u64(0) }
}

// reset_due / cancel_reset: the answered 0x11 the owner performs once its answer is on the wire,
// and its cancellation when that answer is lost (comm/diag serve_step: never reset unanswered).
// Not while a network answer is still on its way: no reset overtakes an answer, whoever asked.
pub fn (p &Prog) reset_due() bool {
	return p.reset_pending && !p.remote.inflight
}

// A reset the network asked for is not the bus's to cancel: its answer is not the one the bus lost.
pub fn (mut p Prog) cancel_reset() {
	if !p.remote.reset {
		p.reset_pending = false
	}
}

// S3server (ISO 14229): a non-default session dies after 5 s of tester silence.
pub const s3_server_us = u64(5_000_000)

// The boot-stay window (REQ-BOOT-014): entered-by-request + valid app + default
// session + this much silence -> give the ECU back to the application.
pub const idle_return_us = u64(10_000_000)

// How long an application that cannot start is held back before it is tried again (REQ-BOOT-021).
pub const retry_us = u64(60_000_000)

// The longest a session handed off over the network waits for the boot's own network (PHY
// auto-negotiation, NetX, the vehicle announcements) before S3 times it from the handoff as usual
// — a network that never comes up must not park the ECU in its bootloader (REQ-BOOT-014). The
// node's own bound (Prog.net_wait_us) covers its announcement sequence; this is the default.
pub const net_wait_default_us = u64(10_000_000)

// tick expires the diagnostic session on tester silence (REQ-BOOT-013): back to
// the default session, security re-locked, a half-done download abandoned (the
// torn image is refused by the valid-mark-last rule anyway — conservative wins).
// Call it from the serve loop; handle() stamps the activity clock.
pub fn (mut p Prog) tick(now u64) {
	p.clock = now
	if p.work != 0 {
		p.stamp(now) // a routine running is an exchange in flight
	}
	if p.remote.inflight {
		// a network exchange in flight — its answer not yet acknowledged — holds S3 and the
		// stay-window, as a bus exchange in flight does (comm/diag serve_step)
		p.heard_via(via_net, now)
	}
	wait := if p.net_wait_us != 0 { p.net_wait_us } else { net_wait_default_us }
	if p.await_net && elapsed(now, p.last_rx_us) > wait {
		p.await_net = false // the network never came: time the session from the handoff
	}
	if p.srv.session != 0x01 && !p.await_net && p.heard && elapsed(now, p.last_rx_us) > s3_server_us {
		p.end_session()
	}
}

// work_due: routine work for `via` waits on its next step: its own preceding response has left
// (work_left) or was lost and goes again (work_lost) — the one gate, for both transports
pub fn (p &Prog) work_due(via u8) bool {
	return p.work != 0 && p.work_via == via && (p.work_ready || p.work_resend)
}

// work_pending / work_out_here / work: the bus side's routine work, for comm/diag serve_step
pub fn (p &Prog) work_pending() bool {
	return p.work_due(via_bus)
}

pub fn (p &Prog) work_awaiting() bool {
	return p.work != 0 && p.work_via == via_bus && p.work_out
}

pub fn (mut p Prog) work(now u64, resp &u8) int {
	return p.step(now, resp)
}

// step does the next unit of the routine work in progress and returns the response that follows
// it: responsePending while more is left, the routine's answer once it is done. Call it only once
// the previous response has LEFT (work_due; on the bus, after the wire drain): an erase stalls a
// single-bank chip whole. Each step is tester activity; a network step's response is in flight
// until acknowledged.
pub fn (mut p Prog) step(now u64, resp &u8) int {
	if !p.work_due(p.work_via) {
		return 0
	}
	p.stamp(now)
	if p.work_resend {
		// the preceding response was lost: say it again before anything else — or give up
		p.work_resend = false
		p.work_tries++
		if p.work == work_answer {
			if p.work_tries > work_resend_max {
				p.work = 0 // the answer lost every time: the routine is over unanswered
				return 0
			}
			p.work_out = true
			p.work_push = p.work_via == via_net
			for i in 0 .. p.work_rsp_n {
				unsafe {
					resp[i] = p.work_rsp[i]
				}
			}
			return p.work_rsp_n
		}
		if p.work_tries > work_resend_max {
			return p.answer_out(resp, negative(resp, 0x31, nrc_general_programming_failure))
		}
		return p.pending_out(resp)
	}
	p.work_ready = false
	if p.work == work_check {
		ok := p.check_and_mark()
		p.programmed = p.programmed || (ok && p.downloaded)
		return p.answer_out(resp, routine_rsp(resp, routine_check, if ok { u8(0x00) } else { u8(0x01) }))
	}
	// erase the unit holding work_addr, up to the next unit boundary (units count from app_base)
	mut next := p.work_end
	if p.erase_unit != 0 {
		b := p.app_base + ((p.work_addr - p.app_base) / p.erase_unit + 1) * p.erase_unit
		if b < next {
			next = b
		}
	}
	p.programmed = false // whatever was marked is going
	p.downloaded = false
	if !p.flash.erase(p.flash.ctx, p.work_addr, next - p.work_addr) {
		return p.answer_out(resp, negative(resp, 0x31, nrc_general_programming_failure))
	}
	p.work_addr = next
	if next < p.work_end {
		return p.pending_out(resp)
	}
	p.erased = true
	return p.answer_out(resp, routine_rsp(resp, routine_erase, 0x00))
}

// answer_out: the routine's answer (n bytes in resp), on its way and kept until confirmed — the
// routine holds the session until then, and the answer goes again if it is lost
fn (mut p Prog) answer_out(resp &u8, n int) int {
	p.work = work_answer
	p.work_tries = 0
	p.work_rsp_n = n
	for i in 0 .. n {
		p.work_rsp[i] = unsafe { resp[i] }
	}
	p.work_out = true
	p.work_push = p.work_via == via_net
	return n
}

// pending_out: the routine's 0x78, on its way (pushed over the network, through the link on the bus)
fn (mut p Prog) pending_out(resp &u8) int {
	p.work_out = true
	p.work_push = p.work_via == via_net
	return negative(resp, 0x31, nrc_response_pending)
}

// end_session: back to the default session — relocked, a challenge and a download abandoned, no
// transport holding it.
fn (mut p Prog) end_session() {
	p.srv.session = 0x01
	p.unlocked = false
	p.challenge_valid = false
	p.downloading = false
	p.erased = false
	p.owner = 0
	p.await_net = false
	p.remote_spoke = false
	p.work = 0
}

// idle_return_due: the serve loop's exit question (REQ-BOOT-014). Only in the
// default session — an ACTIVE tester (incl. TesterPresent) never trips it —
// and only the caller knows whether boot was entered by request over a valid
// app (with no valid app there is nothing to return to: keep serving).
pub fn (p &Prog) idle_return_due(now u64, boot_start_us u64) bool {
	if p.srv.session != 0x01 {
		return false
	}
	last := if p.heard { p.last_rx_us } else { boot_start_us }
	return elapsed(now, last) > idle_return_us
}

// retry_due: the same question of a boot that holds the application back because its starts failed
// (REQ-BOOT-021). What a tester asks in the default session puts the next try off no further — there
// may be one that asks for ever —; a session of its own does, as long as it lasts, and so does an answer
// still on its way over the network (the bus's exchange is the owner's to ask for: comm/diag in_flight).
pub fn (p &Prog) retry_due(now u64, boot_start_us u64) bool {
	return p.srv.session == 0x01 && !p.remote.inflight && elapsed(now, boot_start_us) > retry_us
}

fn (mut p Prog) in_programming_session() bool {
	return p.srv.session == 0x02
}

// write_locked: flash-write services (erase/download/check) require a passed
// 0x29 unlock — UNLESS no session key is baked, in which case a keyless
// transition/dev build flashes openly (REQ-BOOT-016). Independent of image_key:
// a build can require signed images without a session gate, or vice versa.
fn (p &Prog) write_locked() bool {
	return !p.unlocked && !key_is_zero(p.session_key)
}

// region_ok: [addr, addr+size) inside the app window, non-empty, no overflow.
fn (p Prog) region_ok(addr u32, size u32) bool {
	if size == 0 {
		return false
	}
	end := u64(addr) + u64(size)
	return addr >= p.app_base && end <= u64(p.app_base) + u64(p.app_size)
}

// 0x29 Authentication (REQ-BOOT-016): a simplified challenge/response profile —
// sub 0x01 requestChallenge, sub 0x02 verifyProofOfOwnership. The boot draws a
// random challenge, the tester returns an Ed25519 signature over it, the boot
// verifies with its public key. A live challenge means a captured session
// cannot be replayed; only a private-key holder can pass. Unlocks the flash
// services (erase/download/transfer) — the same `unlocked` gate 0x27 used.
const auth_request_challenge = u8(0x01)
const auth_send_proof = u8(0x02)

fn (mut p Prog) authentication(req &u8, req_len int, resp &u8) int {
	if req_len < 2 {
		return negative(resp, 0x29, nrc_incorrect_length)
	}
	if !p.in_programming_session() {
		return negative(resp, 0x29, nrc_conditions_not_correct)
	}
	sub := unsafe { req[1] }
	match sub {
		auth_request_challenge {
			// no rng / no key baked -> cannot authenticate (fail-closed)
			if p.rng == unsafe { nil } || key_is_zero(p.session_key) {
				return negative(resp, 0x29, nrc_conditions_not_correct)
			}
			if !p.rng(&p.challenge[0], 32) {
				return negative(resp, 0x29, nrc_conditions_not_correct)
			}
			p.challenge_valid = true
			unsafe {
				resp[0] = 0x69
				resp[1] = auth_request_challenge
			}
			for i in 0 .. 32 {
				unsafe {
					resp[2 + i] = p.challenge[i]
				}
			}
			return 34
		}
		auth_send_proof {
			if !p.challenge_valid {
				return negative(resp, 0x29, nrc_request_sequence_error)
			}
			if req_len < 2 + 64 {
				return negative(resp, 0x29, nrc_incorrect_length)
			}
			mut sig := [64]u8{}
			for i in 0 .. 64 {
				sig[i] = unsafe { req[2 + i] }
			}
			p.challenge_valid = false // one-shot: a fresh challenge per attempt
			// verify the signature over the challenge (no-alloc streaming verify)
			mut v := bcrypto.verify_start(p.session_key, sig)
			v.update(&p.challenge[0], 32)
			if !v.finish() {
				return negative(resp, 0x29, nrc_invalid_key)
			}
			p.unlocked = true
			unsafe {
				resp[0] = 0x69
				resp[1] = auth_send_proof
			}
			return 2
		}
		else {
			return negative(resp, 0x29, nrc_request_out_of_range)
		}
	}
}

// 0x31 RoutineControl (start only): erase (params addr+size) and check-image.
fn (mut p Prog) routine_control(req &u8, req_len int, resp &u8) int {
	if req_len < 4 {
		return negative(resp, 0x31, nrc_incorrect_length)
	}
	sub := unsafe { req[1] }
	rid := unsafe { (u16(req[2]) << 8) | u16(req[3]) }
	if sub != 0x01 {
		return negative(resp, 0x31, nrc_request_out_of_range)
	}
	if !p.in_programming_session() || p.write_locked() {
		return negative(resp, 0x31, nrc_security_access_denied)
	}
	match rid {
		routine_erase {
			if req_len < 12 {
				return negative(resp, 0x31, nrc_incorrect_length)
			}
			addr := unsafe { (u32(req[4]) << 24) | (u32(req[5]) << 16) | (u32(req[6]) << 8) | u32(req[7]) }
			size := unsafe { (u32(req[8]) << 24) | (u32(req[9]) << 16) | (u32(req[10]) << 8) | u32(req[11]) }
			// REQ-BOOT-008: the app window is the ONLY erasable region — the
			// bootloader's own storage is simply outside it.
			if !p.region_ok(addr, size) {
				return negative(resp, 0x31, nrc_request_out_of_range)
			}
			// answered pending: the erase runs a unit at a time (step)
			p.erased = false
			p.downloading = false
			p.work = work_erase
			p.work_addr = addr
			p.work_end = addr + size
			return negative(resp, 0x31, nrc_response_pending)
		}
		routine_check {
			// full-image verification, then — only on success — the valid mark
			// (REQ-BOOT-005/007: mark is the LAST write, its own flash word).
			if p.downloading {
				return negative(resp, 0x31, nrc_request_sequence_error)
			}
			// answered pending: the image is hashed and verified in one step (well inside P2*)
			p.work = work_check
			return negative(resp, 0x31, nrc_response_pending)
		}
		else {
			return negative(resp, 0x31, nrc_request_out_of_range)
		}
	}
}

// 0x34 RequestDownload: fmt 0x00, addrAndLengthFormat 0x44 (4-byte addr, 4-byte size).
fn (mut p Prog) request_download(req &u8, req_len int, resp &u8) int {
	if req_len < 11 {
		return negative(resp, 0x34, nrc_incorrect_length)
	}
	if !p.in_programming_session() || p.write_locked() {
		return negative(resp, 0x34, nrc_security_access_denied)
	}
	if !p.erased {
		return negative(resp, 0x34, nrc_request_sequence_error)
	}
	// a STALE valid mark must not survive into a new download: if the erase left
	// 'VALD' in word1 (an erase that didn't cover the mark word, or a permissive
	// backend), a later failed check_and_mark would leave the old mark and reset
	// would boot the new UNSIGNED image (check_image trusts the mark, not the
	// signature). Require the mark word blanked first — the app-sector erase that
	// programming the header needs already does this on real flash (REQ-BOOT-011).
	mut mk := [4]u8{}
	if !p.flash.read(p.flash.ctx, p.app_base + 32, &mk[0], 4) {
		return negative(resp, 0x34, nrc_general_programming_failure)
	}
	if mk[0] == u8(valid_mark) && mk[1] == u8(valid_mark >> 8) && mk[2] == u8(valid_mark >> 16)
		&& mk[3] == u8(valid_mark >> 24) {
		return negative(resp, 0x34, nrc_conditions_not_correct) // erase the mark word first
	}
	if unsafe { req[1] } != 0x00 || unsafe { req[2] } != 0x44 {
		return negative(resp, 0x34, nrc_request_out_of_range)
	}
	addr := unsafe { (u32(req[3]) << 24) | (u32(req[4]) << 16) | (u32(req[5]) << 8) | u32(req[6]) }
	size := unsafe { (u32(req[7]) << 24) | (u32(req[8]) << 16) | (u32(req[9]) << 8) | u32(req[10]) }
	if !p.region_ok(addr, size) || addr % prog_word != 0 {
		return negative(resp, 0x34, nrc_request_out_of_range)
	}
	if p.block_data <= 0 {
		// the connection carries no block of a whole program unit: nothing could be transferred
		return negative(resp, 0x34, nrc_conditions_not_correct)
	}
	p.downloading = true
	p.dl_addr = addr
	p.dl_end = addr + size
	p.next_block = 1
	p.stage_len = 0
	// 0x74: lengthFormat 0x20 (2-byte), maxNumberOfBlockLength = data + the
	// 2 service bytes of a 0x36 request (REQ-BOOT-020).
	mb := u16(p.block_data + 2)
	unsafe {
		resp[0] = 0x74
		resp[1] = 0x20
		resp[2] = u8(mb >> 8)
		resp[3] = u8(mb)
	}
	return 4
}

// program_stage writes the staged prog_word, EXCEPT the valid-mark word (the
// second flash word, at app_base + 32): that word is the BOOT's to write, and
// only after the signature verifies (check_and_mark). A wire-supplied VALD is
// dropped — otherwise an authenticated tester could transfer a pre-marked
// (--valid / CRC-correct) UNSIGNED image and decide() would boot it at reset
// without any signature check (REQ-BOOT-011). The word stays erased for
// check_and_mark; it is neither CRC-covered (word0_crc is over 0..27) nor
// signed (the signature covers header[0..32]), so skipping it changes nothing
// for a legitimate signed image.
fn (mut p Prog) program_stage() bool {
	if p.dl_addr == p.app_base + 32 {
		p.dl_addr += prog_word // skip the valid-mark word; leave it erased
		p.stage_len = 0
		return true
	}
	if !p.flash.program(p.flash.ctx, p.dl_addr, &p.stage[0], prog_word) {
		return false
	}
	p.dl_addr += prog_word
	p.stage_len = 0
	return true
}

// 0x36 TransferData: [sid, blockCounter, data...] — stage and program in
// prog_word units.
fn (mut p Prog) transfer_data(req &u8, req_len int, resp &u8) int {
	if !p.downloading {
		return negative(resp, 0x36, nrc_request_sequence_error)
	}
	if req_len < 2 {
		return negative(resp, 0x36, nrc_incorrect_length)
	}
	blk := unsafe { req[1] }
	if blk != p.next_block {
		return negative(resp, 0x36, nrc_wrong_block_sequence)
	}
	n := u32(req_len - 2)
	if n == 0 || n > u32(p.block_data) {
		return negative(resp, 0x36, nrc_incorrect_length)
	}
	if u64(p.dl_addr) + u64(p.stage_len) + u64(n) > u64(p.dl_end) {
		return negative(resp, 0x36, nrc_request_out_of_range)
	}
	for i in u32(0) .. n {
		p.stage[p.stage_len] = unsafe { req[2 + i] }
		p.stage_len++
		if p.stage_len == prog_word {
			if !p.program_stage() {
				return negative(resp, 0x36, nrc_general_programming_failure)
			}
		}
	}
	p.next_block++
	unsafe {
		resp[0] = 0x76
		resp[1] = blk
	}
	return 2
}

// 0x37 RequestTransferExit: flush the staged tail (0xFF padding — erased-state
// bytes, so a re-check of untouched space stays true).
fn (mut p Prog) transfer_exit(_ &u8, _ int, resp &u8) int {
	if !p.downloading {
		return negative(resp, 0x37, nrc_request_sequence_error)
	}
	if p.stage_len > 0 {
		for i in p.stage_len .. prog_word {
			p.stage[i] = 0xFF
		}
		if !p.program_stage() {
			return negative(resp, 0x37, nrc_general_programming_failure)
		}
	}
	p.downloading = false
	p.downloaded = true
	unsafe {
		resp[0] = 0x77
	}
	return 1
}

// 0x11 EcuReset: positive response, then the owner loop performs the reset
// (reset_pending) — never reset with the response still unsent.
fn (mut p Prog) ecu_reset(req &u8, req_len int, resp &u8) int {
	if req_len < 2 {
		return negative(resp, 0x11, nrc_incorrect_length)
	}
	sub := unsafe { req[1] }
	p.reset_pending = true
	if sub & 0x80 != 0 {
		return 0
	}
	unsafe {
		resp[0] = 0x51
		resp[1] = sub & 0x7F
	}
	return 2
}

// key_is_zero reports whether a trust anchor is unset (all-zero) — the gate it
// guards is then disabled. A real boot bakes non-zero keys and always verifies.
fn key_is_zero(k [32]u8) bool {
	for b in k {
		if b != 0 {
			return false
		}
	}
	return true
}

// check_and_mark: read back the header + image through the flash hooks, verify,
// and program the valid-mark word (word 1 of the header) on success.
fn (mut p Prog) check_and_mark() bool {
	mut hdr := [64]u8{}
	if !p.flash.read(p.flash.ctx, p.app_base, &hdr[0], 64) {
		return false
	}
	h := parse_header(&hdr[0])
	// header word 0 must be self-consistent BEFORE we trust image_len
	if h.magic != magic || h.hdr_ver != hdr_ver || h.hdr_size != hdr_size {
		return false
	}
	// a signed image also has a 64-byte signature after the image; require the
	// whole extent (header ‖ image ‖ sig) to sit inside the app window.
	signed := !key_is_zero(p.image_key)
	sig_span := if signed { u32(64) } else { u32(0) }
	if h.image_len == 0 || h.image_len > max_image_len
		|| !p.region_ok(p.app_base, hdr_size + h.image_len + sig_span) {
		return false
	}
	if crc32(&hdr[0], 28) != h.word0_crc {
		return false
	}
	// One image pass feeds BOTH the CRC (fast bit-rot pre-check) and the
	// Ed25519 verify (authenticity). The signed region is header[0..32] ‖ image.
	mut ver := bcrypto.Verifier{}
	if signed {
		mut sig := [64]u8{}
		if !p.flash.read(p.flash.ctx, p.app_base + hdr_size + h.image_len, &sig[0], 64) {
			return false
		}
		ver = bcrypto.verify_start(p.image_key, sig)
		ver.update(&hdr[0], 32)
	}
	mut crc := u32(0xFFFF_FFFF)
	mut off := u32(0)
	mut buf := [64]u8{}
	for off < h.image_len {
		mut n := h.image_len - off
		if n > 64 {
			n = 64
		}
		if !p.flash.read(p.flash.ctx, p.app_base + hdr_size + off, &buf[0], n) {
			return false
		}
		crc = crc32_update(crc, &buf[0], n)
		if signed {
			ver.update(&buf[0], int(n))
		}
		off += n
	}
	if (crc ^ 0xFFFF_FFFF) != h.image_crc {
		return false
	}
	// authenticity is the last gate before the mark: an unsigned or
	// wrongly-signed image is refused (no mark, decide() -> stay_boot).
	if signed && !ver.finish() {
		return false
	}
	// the LAST write: the valid mark, alone in its 32-byte flash word
	mut mark := [32]u8{}
	for i in 0 .. 32 {
		mark[i] = 0xFF
	}
	mark[0] = u8(valid_mark)
	mark[1] = u8(valid_mark >> 8)
	mark[2] = u8(valid_mark >> 16)
	mark[3] = u8(valid_mark >> 24)
	return p.flash.program(p.flash.ctx, p.app_base + 32, &mark[0], prog_word)
}

// crc32_update: the streaming form of crc32 (caller owns init/final XOR).
pub fn crc32_update(crc_in u32, data &u8, len u32) u32 {
	mut crc := crc_in
	for i in u32(0) .. len {
		crc ^= u32(unsafe { data[i] })
		for _ in 0 .. 8 {
			mask := -(crc & 1)
			crc = (crc >> 1) ^ (u32(0xEDB8_8320) & mask)
		}
	}
	return crc
}

fn routine_rsp(resp &u8, rid u16, result u8) int {
	unsafe {
		resp[0] = 0x71
		resp[1] = 0x01
		resp[2] = u8(rid >> 8)
		resp[3] = u8(rid)
		resp[4] = result
	}
	return 5
}

fn negative(resp &u8, sid u8, nrc u8) int {
	unsafe {
		resp[0] = 0x7F
		resp[1] = sid
		resp[2] = nrc
	}
	return 3
}
