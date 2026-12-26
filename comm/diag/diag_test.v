module diag

// @verifies REQ-BOOT-003 REQ-DIAG-001 REQ-DIAG-002 REQ-DIAG-006 REQ-DIAG-007 REQ-DIAG-022 REQ-DIAG-028
// @verifies REQ-DIAG-037 REQ-CAN-TP-013 REQ-CAN-TP-019
// @verifies REQ-CAN-TP-040 REQ-CAN-TP-042 REQ-CAN-TP-043
import comm.isotp
import comm.uds
import driver.can

const rx = u32(0x7b0)
const tx = u32(0x7b8)
const fid = u32(0x7df)
const name = 'BLOBLY-DOMAIN-0001'

fn new_conn() Connection {
	return conn_at(isotp.default_message)
}

// conn_at: a connection whose request and response buffers hold `m` bytes each, the owner's
fn conn_at(m int) Connection {
	mut c := Connection{}
	req := []u8{len: m}
	resp := []u8{len: m}
	c.init(rx, tx, fid, 0, 0, &req[0], &resp[0], m)
	c.server.dids[0] = uds.Did{
		id: 0xF190
	}
	for i, b in name.bytes() {
		c.server.dids[0].data[i] = b
	}
	c.server.dids[0].len = u8(name.len)
	c.server.dids[1] = uds.Did{
		id: 0xF1A0
	}
	c.server.ndid = 2
	return c
}

fn new_tester() isotp.Link {
	mut t := isotp.Link{}
	t.init_defaults()
	rxb := []u8{len: isotp.message_limit}
	txb := []u8{len: isotp.message_limit}
	t.bind_rx(&rxb[0], isotp.message_limit)
	t.bind_tx(&txb[0], isotp.message_limit)
	return t
}

// frame_of: a PDU on the wire on `id`, at its length (pdu_of, step.v, is the way back)
fn frame_of(id u32, p isotp.Pdu) &can.Frame {
	n := if p.len == 0 { 8 } else { p.len }
	mut f := &can.Frame{
		id:  id
		len: u8(n)
	}
	for i in 0 .. n {
		f.data[i] = p.data[i]
	}
	return f
}

// single frame on `id`, as a tester puts one on the wire
fn sf(id u32, req []u8) &can.Frame {
	mut f := &can.Frame{
		id:  id
		len: 8
	}
	f.data[0] = u8(req.len)
	for i, b in req {
		f.data[1 + i] = b
	}
	return f
}

// pass runs one owner pass in the documented order: the tester's frames are the drain.
fn pass(mut c Connection, now u64, mut t isotp.Link) {
	c.housekeep(now)
	mut p := isotp.Pdu{}
	for t.poll(now, mut p) {
		if c.on_frame(now, frame_of(rx, p)) == .request {
			break
		}
	}
	c.serve()
	mut f := can.Frame{}
	for c.produce(now, mut f) {
		assert f.id == tx
		t.on_frame(now, pdu_of(&f))
	}
}

// exchange sends `req` from the tester and runs passes until its answer is reassembled.
fn exchange(mut c Connection, mut t isotp.Link, mut now &u64, req []u8) []u8 {
	assert t.send(&req[0], req.len)
	for _ in 0 .. 50 {
		unsafe {
			*now += 1000
		}
		pass(mut c, *now, mut t)
		if t.has_request() {
			mut buf := []u8{len: isotp.message_limit}
			n := t.take(unsafe { &buf[0] })
			return buf[..n]
		}
	}
	assert false, 'no answer to ${req}'
	return []u8{}
}

fn test_a_physical_request_is_answered_on_the_response_id() {
	mut c := new_conn()
	mut t := new_tester()
	mut now := u64(0)
	assert exchange(mut c, mut t, mut &now, [u8(0x3E), 0x00]) == [u8(0x7E), 0x00]
}

fn test_a_multi_frame_answer_follows_the_testers_flow_control() {
	mut c := new_conn()
	mut t := new_tester()
	mut now := u64(0)
	mut want := [u8(0x62), 0xF1, 0x90]
	want << name.bytes()
	assert exchange(mut c, mut t, mut &now, [u8(0x22), 0xF1, 0x90]) == want
}

fn test_a_live_did_is_refreshed_before_every_dispatch() {
	mut c := new_conn()
	mut t := new_tester()
	mut now := u64(0)
	c.refresh = fn (mut s uds.Server) {
		s.dids[1].data[0] = 0x42
		s.dids[1].len = 1
	}
	assert exchange(mut c, mut t, mut &now, [u8(0x22), 0xF1, 0xA0]) == [u8(0x62), 0xF1, 0xA0, 0x42]
	f := sf(fid, [u8(0x22), 0xF1, 0xA0])
	c.server.dids[1].data[0] = 0
	assert c.on_frame(now, f) == .served
	mut out := can.Frame{}
	assert c.produce(now, mut out)
	assert out.data[..5] == [u8(0x04), 0x62, 0xF1, 0xA0, 0x42]
}

// @verifies REQ-CAN-TP-019
// a functional single frame is served at once and dropped while the connection is busy; a frame of
// another PCI type on the functional id — its low nibble reading as a length — is no request
fn test_a_functional_request_is_served_on_arrival_and_dropped_while_busy() {
	mut c := new_conn()
	mut out := can.Frame{}
	for pci in [u8(0x10), 0x20, 0x30] {
		mut other := sf(fid, [u8(0x3E), 0x00]) // 02 3E 00 as 12 3E 00, 22 3E 00, 32 3E 00
		other.data[0] |= pci
		assert c.on_frame(0, other) == .taken, 'PCI ${pci:02X}'
		assert c.link.idle() && !c.produce(0, mut out), 'PCI ${pci:02X}'
	}
	assert c.on_frame(0, sf(fid, [u8(0x3E), 0x00])) == .served
	assert c.produce(0, mut out)
	assert out.id == tx && out.data[..3] == [u8(0x02), 0x7E, 0x00]
	// a suppressed positive response is served and says nothing
	assert c.on_frame(0, sf(fid, [u8(0x3E), 0x80])) == .served
	assert !c.produce(0, mut out)
	// an answer still queued: the link is not quiet, so the functional request is dropped
	assert c.on_frame(0, sf(fid, [u8(0x3E), 0x00])) == .served
	assert c.on_frame(0, sf(fid, [u8(0x3E), 0x00])) == .taken
}

// the answer in flight is sent from the connection's response buffer, which the link shares (no
// copy): a request completing meanwhile is dropped unserved, so its answer — longer than the first
// frame, other bytes — never lands in the consecutive frames still to go
fn test_a_request_completing_while_an_answer_is_in_flight_is_dropped() {
	mut c := new_conn()
	for i in 0 .. 16 {
		c.server.dids[1].data[i] = 0xEE
	}
	c.server.dids[1].len = 16
	mut t := new_tester()
	// the multi-frame answer starts: its first frame is out, the rest waits for flow control
	c.on_frame(0, sf(rx, [u8(0x22), 0xF1, 0x90]))
	c.serve()
	mut ff := can.Frame{}
	assert c.produce(0, mut ff)
	assert ff.data[0] >> 4 == 1
	// a second request completes meanwhile: taken out of the link and discarded
	assert c.on_frame(0, sf(rx, [u8(0x22), 0xF1, 0xA0])) == .request
	c.serve()
	t.on_frame(0, pdu_of(&ff))
	mut now := u64(0)
	for _ in 0 .. 10 {
		now += 1000
		pass(mut c, now, mut t)
	}
	mut buf := []u8{len: isotp.message_limit}
	n := t.take(unsafe { &buf[0] })
	assert buf[..3] == [u8(0x62), 0xF1, 0x90] && n == 3 + name.len
	assert buf[3..n].bytestr() == name, 'the dropped request\'s answer wrote over the one in flight'
	// and it is never answered later
	for _ in 0 .. 10 {
		now += 1000
		pass(mut c, now, mut t)
	}
	assert !t.has_request()
}

fn test_a_reset_waits_for_its_answer_and_a_lost_answer_cancels_it() {
	mut c := new_conn()
	c.server.serves_reset = true
	mut t := new_tester()
	mut now := u64(0)
	exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])
	assert c.server.session == uds.session_extended
	c.on_frame(now, sf(rx, [u8(0x11), 0x01]))
	c.serve()
	c.housekeep(now) // the answer has not left: the extended session stands
	assert c.server.session == uds.session_extended
	mut f := can.Frame{}
	assert c.produce(now, mut f)
	assert f.data[..3] == [u8(0x02), 0x51, 0x01]
	c.housekeep(now)
	assert c.server.session == uds.session_default
	// the channel refuses the answer: the reset is abandoned with it
	exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])
	c.on_frame(now, sf(rx, [u8(0x11), 0x01]))
	c.serve()
	assert c.produce(now, mut f)
	c.abort_tx()
	c.housekeep(now)
	assert c.server.session == uds.session_extended
}

fn test_a_suppressed_functional_reset_applies_before_the_next_frame() {
	mut c := new_conn()
	c.server.serves_reset = true
	mut t := new_tester()
	mut now := u64(0)
	exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])
	assert c.on_frame(now, sf(fid, [u8(0x11), 0x81])) == .served
	assert c.server.session == uds.session_default
}

fn test_s3_does_not_run_while_the_link_is_busy() {
	mut c := new_conn()
	c.server.s3_us = 5000
	mut t := new_tester()
	mut now := u64(0)
	exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])
	// a multi-frame answer whose flow control never comes: the link stays busy past S3
	c.on_frame(now, sf(rx, [u8(0x22), 0xF1, 0x90]))
	c.serve()
	mut f := can.Frame{}
	assert c.produce(now, mut f)
	c.housekeep(now + 20_000)
	assert c.server.session == uds.session_extended
	// once the link goes quiet, S3 runs from the last pass that saw it busy
	c.abort_tx()
	c.housekeep(now + 24_000)
	assert c.server.session == uds.session_extended
	c.housekeep(now + 26_000)
	assert c.server.session == uds.session_default
}

// housekeep expires the link BEFORE it asks whether the link is busy: a transfer that dies in this
// pass does not hold S3 for it
fn test_a_link_expiring_in_the_pass_does_not_hold_s3() {
	mut c := new_conn()
	c.server.s3_us = 5000
	mut t := new_tester()
	mut now := u64(0)
	exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])
	c.link.n_bs_us = 10_000
	c.on_frame(now, sf(rx, [u8(0x22), 0xF1, 0x90]))
	c.serve()
	mut f := can.Frame{}
	assert c.produce(now, mut f) // first frame out; flow control never comes
	c.housekeep(now + 8000) // still waiting: S3 held
	assert c.server.session == uds.session_extended
	c.housekeep(now + 16_000) // N_Bs expires in this pass: S3 runs from the last hold
	assert c.link.idle()
	assert c.server.session == uds.session_default
}

fn test_frames_that_are_not_this_connections_are_left_alone() {
	mut c := new_conn()
	// an 11-bit connection: its numbers as 29-bit ids are other frames, physical and functional
	mut ext := sf(rx, [u8(0x3E), 0x00])
	ext.ext = true
	assert c.on_frame(0, ext) == .other
	mut fext := sf(fid, [u8(0x3E), 0x00])
	fext.ext = true
	assert c.on_frame(0, fext) == .other
	assert c.on_frame(0, sf(0x123, [u8(0x3E), 0x00])) == .other
	// a first frame on the functional id is this connection's, and no request: dropped
	mut ff := sf(fid, [u8(0x3E), 0x00])
	ff.data[0] = 0x10
	assert c.on_frame(0, ff) == .taken
}

// a consecutive frame is full unless it carries the last bytes; a truncated final one must not
// complete the request with bytes that never arrived
fn test_a_truncated_final_consecutive_frame_is_dropped() {
	mut c := new_conn()
	mut ff := sf(rx, [u8(0x2E), 0x01, 0x00, 0xAA, 0xBB, 0xCC])
	ff.data[0] = 0x10 // first frame of a 10-byte request: 6 bytes here, 4 to follow
	ff.data[1] = 10
	assert c.on_frame(0, ff) == .taken
	mut fc := can.Frame{}
	assert c.produce(0, mut fc) // our flow control
	mut cf := sf(rx, [u8(0xDD), 0xEE, 0xFF, 0x11])
	cf.data[0] = 0x21
	cf.len = 3 // 2 of the 4 remaining bytes arrived
	assert c.on_frame(1000, cf) == .taken
	assert !c.link.has_request()
	cf.len = 5
	assert c.on_frame(2000, cf) == .request
}

// the owner keeps its network awake while a connection is active
fn test_active_while_an_exchange_or_a_session_is_open() {
	mut c := new_conn()
	assert !c.active()
	c.on_frame(0, sf(rx, [u8(0x10), 0x03]))
	assert c.active() // a request waiting
	assert !c.engaged() && c.count_engaged() == 0 // an exchange alone is not engaged
	c.serve()
	mut f := can.Frame{}
	assert c.produce(0, mut f)
	assert c.active() // the extended session stays open
	assert c.engaged() && c.count_engaged() == 1
	assert c.count_engaged() == 2
	c.on_frame(0, sf(rx, [u8(0x10), 0x01]))
	c.serve()
	assert c.produce(0, mut f)
	assert !c.active()
	assert !c.engaged() && c.count_engaged() == 2
}

// a short frame's tail is whatever the owner's reused frame held last: never read as request bytes
fn test_a_short_physical_frame_is_never_read_past_its_length() {
	mut c := new_conn()
	mut stale := sf(rx, [u8(0x10), 0x03])
	stale.len = 2 // PCI claims 2 bytes, only 1 arrived: the 0x03 is a leftover
	assert c.on_frame(0, stale) == .taken
	assert !c.link.has_request()
	mut short_ff := sf(rx, [u8(0x2E), 0x01, 0x00])
	short_ff.data[0] = 0x10
	short_ff.data[1] = 20
	short_ff.len = 5
	assert c.on_frame(0, short_ff) == .taken
	assert c.link.idle()
	// a single frame of exactly its length is a request
	mut exact := sf(rx, [u8(0x3E), 0x00])
	exact.len = 3
	assert c.on_frame(0, exact) == .request
}

// an owner that resets itself is told when the answer has left the link, and the diagnostic state
// is left alone until it does — its reset restarts everything
fn test_an_owner_that_resets_is_told_when_the_answer_has_left() {
	mut c := new_conn()
	c.server.serves_reset = true
	c.owner_resets = true
	mut t := new_tester()
	mut now := u64(0)
	exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])
	c.on_frame(now, sf(rx, [u8(0x11), 0x01]))
	c.serve()
	assert c.reset_due() == 0 // the answer is still in the link
	mut f := can.Frame{}
	assert c.produce(now, mut f)
	assert c.reset_due() == 0x01
	c.housekeep(now)
	assert c.server.session == uds.session_extended // not applied here: the owner resets
	// a suppressed functional reset is due at once, and not applied here either
	mut d := new_conn()
	d.server.serves_reset = true
	d.owner_resets = true
	assert d.on_frame(0, sf(fid, [u8(0x11), 0x81])) == .served
	assert d.reset_due() == 0x01
}

// once a reset is due nothing more is served: the owner is about to restart, and an answer given
// now would describe state the restart discards
fn test_nothing_is_served_once_a_reset_is_due() {
	mut c := new_conn()
	c.server.serves_reset = true
	c.owner_resets = true
	assert c.on_frame(0, sf(fid, [u8(0x11), 0x81])) == .served // suppressed: due at once
	assert c.reset_due() == 0x01
	assert c.on_frame(0, sf(rx, [u8(0x2E), 0x01, 0x00, 0x05])) == .request
	c.serve()
	mut f := can.Frame{}
	assert !c.produce(0, mut f), 'a request was answered while a reset was due'
}

// the programming handoff (REQ-BOOT-003) is a reset like 0x11's to the connection: due to the owner
// only once its answer has left — over the bus, or over the other transport — and never performed
// when that answer is lost; the owner tells it from an ECUReset by its kind (uds.reset_into_boot)
fn handoff_conn() Connection {
	mut c := new_conn()
	c.server.serves_reset = true
	c.server.no_programming = true
	c.server.boot_handoff = true
	c.owner_resets = true
	return c
}

fn test_a_handoff_is_due_once_its_answer_has_left_and_a_lost_answer_cancels_it() {
	mut c := handoff_conn()
	mut t := new_tester()
	mut now := u64(0)
	exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])
	c.on_frame(now, sf(rx, [u8(0x10), 0x02]))
	c.serve()
	assert c.reset_due() == 0, 'handed off before the answer left the link'
	mut f := can.Frame{}
	assert c.produce(now, mut f)
	assert f.data[..3] == [u8(0x06), 0x50, 0x02]
	assert c.reset_due() == uds.reset_into_boot
	// the same request whose answer the channel refuses: no handoff, the session stands
	mut d := handoff_conn()
	exchange(mut d, mut t, mut &now, [u8(0x10), 0x03])
	d.on_frame(now, sf(rx, [u8(0x10), 0x02]))
	d.serve()
	assert d.produce(now, mut f)
	d.abort_tx()
	assert d.reset_due() == 0 && d.server.reset_req == 0
	assert d.server.session == uds.session_extended
}

// the bootloader serves CAN only, so a handoff asked for over DoIP is refused — the reset would
// strand a tester whose TCP connection dies with it — while the same request over the bus hands off
fn test_a_handoff_over_a_transport_the_boot_does_not_serve_is_refused() {
	mut c := handoff_conn()
	remote(mut c, [u8(0x10), 0x03], false)
	assert remote(mut c, [u8(0x10), 0x02], false) == [u8(0x7F), 0x10, 0x22]
	assert c.server.reset_req == 0 && c.reset_due() == 0
	assert c.server.session == uds.session_extended, 'a refused handoff changed the session'
	// the refusal is the transport's, not the server's: the bus still hands off
	now := u64(0)
	c.on_frame(now, sf(rx, [u8(0x10), 0x02]))
	c.serve()
	mut f := can.Frame{}
	assert c.produce(now, mut f)
	assert f.data[..3] == [u8(0x06), 0x50, 0x02]
}

fn test_a_handoff_over_the_network_waits_for_its_transport() {
	mut c := handoff_conn()
	c.handoff_remote = true // a bootloader with its own DoIP binding
	remote(mut c, [u8(0x10), 0x03], false)
	assert remote(mut c, [u8(0x10), 0x02], false)[..2] == [u8(0x50), 0x02]
	assert c.reset_due() == 0, 'handed off before the DoIP answer left'
	c.remote_sent()
	assert c.reset_due() == uds.reset_into_boot
	assert c.reset_asked_remotely(), 'the bootloader\'s session is the network tester\'s'
	// asked over the bus, it is the bus's
	mut b := handoff_conn()
	b.handoff_remote = true
	b.on_frame(0, sf(b.rx_id, [u8(0x10), 0x03]))
	b.serve()
	b.link.abort_tx()
	b.on_frame(0, sf(b.rx_id, [u8(0x10), 0x02]))
	b.serve()
	assert b.server.reset_req == uds.reset_into_boot && !b.reset_asked_remotely()
	// a connection that drops before its answer is sent takes the handoff with it
	mut d := handoff_conn()
	d.handoff_remote = true
	remote(mut d, [u8(0x10), 0x03], false)
	remote(mut d, [u8(0x10), 0x02], false)
	d.remote_dropped()
	assert d.reset_due() == 0 && d.server.reset_req == 0
}

fn remote(mut c Connection, req []u8, functional bool) []u8 {
	mut resp := [isotp.message_limit]u8{}
	n := c.serve_remote(&req[0], req.len, functional, &resp[0])
	return resp[..n].clone()
}

fn test_a_remote_request_is_served_by_the_same_server() {
	mut c := new_conn()
	assert remote(mut c, [u8(0x10), 0x03], false)[0] == 0x50
	assert c.server.session == uds.session_extended // one session, whichever transport opened it
	r := remote(mut c, [u8(0x22), 0xF1, 0x90], false)
	assert r[..3] == [u8(0x62), 0xF1, 0x90]
	assert r[3..].bytestr() == name
	// functional: an unsupported service stays silent
	assert remote(mut c, [u8(0xBA)], true).len == 0
	assert remote(mut c, [u8(0xBA)], false) == [u8(0x7F), 0xBA, 0x11]
}

fn test_a_remote_reset_waits_until_its_transport_has_sent_the_answer() {
	mut c := new_conn()
	c.server.serves_reset = true
	c.owner_resets = true
	assert remote(mut c, [u8(0x11), 0x01], false) == [u8(0x51), 0x01]
	assert c.reset_due() == 0, 'reset before the DoIP answer left'
	assert remote(mut c, [u8(0x3E), 0x00], false).len == 0 // nothing served while a reset is pending
	c.remote_sent()
	assert c.reset_due() == 0x01
	// a suppressed reset has no answer, but DoIP still acks it: due once that is sent
	mut d := new_conn()
	d.server.serves_reset = true
	d.owner_resets = true
	assert remote(mut d, [u8(0x11), 0x81], false).len == 0
	assert d.reset_due() == 0
	d.remote_sent()
	assert d.reset_due() == 0x01
}

// a bus answer that fails mid-transfer cannot cancel a reset the other transport asked for
fn test_a_bus_abort_leaves_a_remote_reset_alone() {
	mut c := new_conn()
	c.server.serves_reset = true
	c.owner_resets = true
	now := u64(0)
	// a multi-frame CAN answer in flight
	c.on_frame(now, sf(rx, [u8(0x22), 0xF1, 0x90]))
	c.serve()
	assert !c.link.idle()
	assert remote(mut c, [u8(0x11), 0x01], false) == [u8(0x51), 0x01]
	c.remote_sent()
	mut f := can.Frame{}
	assert c.produce(now, mut f)
	c.abort_tx()
	assert c.server.reset_req == 0x01, 'the CAN abort cancelled the DoIP reset'
}

fn test_a_dropped_connection_ends_what_it_opened_and_never_resets_unanswered() {
	mut c := new_conn()
	c.server.serves_reset = true
	c.owner_resets = true
	remote(mut c, [u8(0x10), 0x03], false)
	remote(mut c, [u8(0x11), 0x01], false)
	c.remote_dropped()
	assert c.reset_due() == 0, 'reset whose answer never left'
	assert c.server.session == uds.session_default
	// an answered reset survives the tester hanging up right after it
	remote(mut c, [u8(0x11), 0x01], false)
	c.remote_sent()
	c.remote_dropped()
	assert c.reset_due() == 0x01
	c.server.reset_req = 0
	// a bus TesterPresent changes nothing, so the remote tester still owns the session it opened
	mut t := new_tester()
	mut now := u64(0)
	remote(mut c, [u8(0x10), 0x03], false)
	exchange(mut c, mut t, mut &now, [u8(0x3E), 0x00])
	c.on_frame(now, sf(fid, [u8(0x3E), 0x80])) // a functional one neither
	c.remote_dropped()
	assert c.server.session == uds.session_default
	// a bus tester that set the session keeps it; a remote read in between decides nothing
	exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])
	remote(mut c, [u8(0x22), 0xF1, 0x90], false)
	c.remote_dropped()
	assert c.server.session == uds.session_extended
}

fn seed_fixed(_ voidptr, out &u8, n int) bool {
	for i in 0 .. n {
		unsafe {
			out[i] = u8(0x10 + i)
		}
	}
	return true
}

// unlock level 1 through `ask` (one transport), returning the final 0x27 answer
fn unlock(ask fn ([]u8) []u8) []u8 {
	seed := ask([u8(0x27), 0x01])[2..]
	mut key := [u8(0x27), 0x02]
	for b in seed {
		key << b ^ 0xFF
	}
	return ask(key)
}

// REQ-NET-012: the session is shared, the unlock is the transport's that earned it — a network
// tester never writes under a bus tester's unlock, nor the reverse
fn test_an_unlock_belongs_to_the_transport_that_earned_it() {
	mut c := new_conn()
	c.server.security = uds.SecurityOps{
		seed:   seed_fixed
		key_ok: uds.reference_key_ok
	}
	c.server.security_levels = 0x01
	c.server.dids[2] = uds.Did{
		id:             0x0102
		writable:       true
		len:            1
		write_sessions: uds.in_extended
		write_security: 1
	}
	c.server.ndid = 3
	mut t := new_tester()
	mut now := u64(0)
	mut cc := &c
	over_doip := fn [mut cc] (req []u8) []u8 {
		return remote(mut cc, req, false)
	}
	assert over_doip([u8(0x10), 0x03])[0] == 0x50
	assert unlock(over_doip) == [u8(0x67), 0x02]
	assert over_doip([u8(0x2E), 0x01, 0x02, 0x11]) == [u8(0x6E), 0x01, 0x02]
	// the bus is in the same session but not unlocked
	assert exchange(mut c, mut t, mut &now, [u8(0x2E), 0x01, 0x02, 0x22]) == [u8(0x7F), 0x2E, 0x33]
	// and DoIP's unlock survived the bus request
	assert over_doip([u8(0x2E), 0x01, 0x02, 0x33]) == [u8(0x6E), 0x01, 0x02]
	// the reverse: a bus unlock does not open the network
	seed := exchange(mut c, mut t, mut &now, [u8(0x27), 0x01])[2..]
	mut key := [u8(0x27), 0x02]
	for b in seed {
		key << b ^ 0xFF
	}
	assert exchange(mut c, mut t, mut &now, key) == [u8(0x67), 0x02]
	assert over_doip([u8(0x2E), 0x01, 0x02, 0x44]) == [u8(0x7F), 0x2E, 0x33]
	assert exchange(mut c, mut t, mut &now, [u8(0x2E), 0x01, 0x02, 0x55]) == [u8(0x6E), 0x01, 0x02]
	// a session change over either relocks for both
	assert over_doip([u8(0x10), 0x01])[0] == 0x50
	assert c.server.unlocked == 0
}

fn secured_conn() Connection {
	mut c := new_conn()
	c.server.security = uds.SecurityOps{
		seed:   seed_fixed
		key_ok: uds.reference_key_ok
	}
	c.server.security_levels = 0x01
	c.server.dids[2] = uds.Did{
		id:             0x0102
		writable:       true
		len:            1
		write_sessions: uds.in_extended
		write_security: 1
	}
	c.server.ndid = 3
	return c
}

// gated_conn: secured_conn with the service table a [doip] node must have (loom2v, REQ-NET-012):
// the one state-changing service it performs, 0x11, behind level 1 in the extended session
fn gated_conn() Connection {
	mut c := secured_conn()
	c.server.serves_reset = true
	rows := [uds.Service{
		sid: 0x10
	}, uds.Service{
		sid:      0x11
		sessions: uds.in_extended
		security: 1
	}, uds.Service{
		sid: 0x22
	}, uds.Service{
		sid: 0x27
	}, uds.Service{
		sid: 0x2E
	}, uds.Service{
		sid: 0x3E
	}]
	for i, r in rows {
		c.server.services[i] = r
	}
	c.server.nservices = rows.len
	return c
}

// @verifies REQ-NET-012 — a service that changes ECU state (0x11) acts over the network only for a
// tester that authenticated over the network: reachable, in the right session, or holding the
// BUS tester's unlock is refused securityAccessDenied; the bus is gated as its row configures
fn test_a_state_change_over_the_network_needs_the_networks_own_unlock() {
	mut c := gated_conn()
	mut t := new_tester()
	mut now := u64(0)
	mut cc := &c
	over_doip := fn [mut cc] (req []u8) []u8 {
		return remote(mut cc, req, false)
	}
	// ISO 14229-1's order: the session first, then security
	assert over_doip([u8(0x11), 0x01]) == [u8(0x7F), 0x11, 0x7F]
	assert over_doip([u8(0x10), 0x03])[0] == 0x50
	assert over_doip([u8(0x11), 0x01]) == [u8(0x7F), 0x11, 0x33], 'reachable is not authenticated'
	assert remote(mut c, [u8(0x11), 0x01], true) == [u8(0x7F), 0x11, 0x33], 'nor functionally'
	// the bus: as configured — the same row, its own unlock
	assert exchange(mut c, mut t, mut &now, [u8(0x11), 0x01]) == [u8(0x7F), 0x11, 0x33]
	seed := exchange(mut c, mut t, mut &now, [u8(0x27), 0x01])[2..]
	mut key := [u8(0x27), 0x02]
	for b in seed {
		key << b ^ 0xFF
	}
	assert exchange(mut c, mut t, mut &now, key) == [u8(0x67), 0x02]
	assert over_doip([u8(0x11), 0x01]) == [u8(0x7F), 0x11, 0x33], 'the bus unlock opened the network'
	assert c.server.reset_req == 0
	// the network's own unlock does
	assert unlock(over_doip) == [u8(0x67), 0x02]
	assert over_doip([u8(0x11), 0x01]) == [u8(0x51), 0x01]
	c.remote_sent()
	c.housekeep(now)
	assert c.server.session == uds.session_default && c.server.unlocked == 0
}

// a DoIP unlock of the level the bus already holds is still DoIP's, and ends with its connection
fn test_a_dropped_tester_takes_its_unlock_even_at_the_bus_level() {
	mut c := secured_conn()
	mut t := new_tester()
	mut now := u64(0)
	mut cc := &c
	over_doip := fn [mut cc] (req []u8) []u8 {
		return remote(mut cc, req, false)
	}
	exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])
	seed := exchange(mut c, mut t, mut &now, [u8(0x27), 0x01])[2..]
	mut key := [u8(0x27), 0x02]
	for b in seed {
		key << b ^ 0xFF
	}
	assert exchange(mut c, mut t, mut &now, key) == [u8(0x67), 0x02]
	assert unlock(over_doip) == [u8(0x67), 0x02] // same level, now DoIP's
	c.remote_dropped()
	assert over_doip([u8(0x2E), 0x01, 0x02, 0x11]) == [u8(0x7F), 0x2E, 0x33], 'the next connection inherited the unlock'
}

// a seed asked over one transport does not replace the challenge the other is answering
fn test_seed_key_exchanges_are_per_transport() {
	mut c := secured_conn()
	mut t := new_tester()
	mut now := u64(0)
	mut cc := &c
	over_doip := fn [mut cc] (req []u8) []u8 {
		return remote(mut cc, req, false)
	}
	exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])
	can_seed := exchange(mut c, mut t, mut &now, [u8(0x27), 0x01])[2..]
	assert over_doip([u8(0x27), 0x01])[0] == 0x67 // DoIP asks for its own seed in between
	mut key := [u8(0x27), 0x02]
	for b in can_seed {
		key << b ^ 0xFF
	}
	assert exchange(mut c, mut t, mut &now, key) == [u8(0x67), 0x02], 'the CAN challenge was replaced'
}

// @verifies REQ-DIAG-032 — a seed drawn over one transport before wrong keys over the other started
// the level's lockout buys no key during it: 0x37, the key not judged and nothing counted, the seed
// spent — so no transport adds a guess to a lockout window
fn test_a_seed_drawn_before_a_lockout_buys_no_key_during_it() {
	mut c := secured_conn()
	mut t := new_tester()
	mut now := u64(0)
	exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])
	doip_seed := remote(mut c, [u8(0x27), 0x01], false)[2..].clone()
	for want in [u8(0x35), 0x35, 0x36] {
		exchange(mut c, mut t, mut &now, [u8(0x27), 0x01])
		assert exchange(mut c, mut t, mut &now, [u8(0x27), 0x02, 0, 0, 0, 0]) == [u8(0x7F), 0x27,
			want]
	}
	mut key := [u8(0x27), 0x02]
	for b in doip_seed {
		key << b ^ 0xFF
	}
	assert remote(mut c, key, false) == [u8(0x7F), 0x27, 0x37], 'a key was judged during the lockout'
	assert c.server.unlocked == 0 && c.server.sa_since[0] == 3 && c.server.sa_failed[0] == 0
	assert remote(mut c, key, false) == [u8(0x7F), 0x27, 0x24], 'the seed outlived its refusal'
}

// re-entering the session the bus is in, over the other transport, voids the bus's challenge
fn test_a_session_reentry_voids_an_outstanding_seed() {
	mut c := secured_conn()
	mut t := new_tester()
	mut now := u64(0)
	exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])
	can_seed := exchange(mut c, mut t, mut &now, [u8(0x27), 0x01])[2..]
	assert remote(mut c, [u8(0x10), 0x03], false)[0] == 0x50 // same session, a new entry
	mut key := [u8(0x27), 0x02]
	for b in can_seed {
		key << b ^ 0xFF
	}
	assert exchange(mut c, mut t, mut &now, key) == [u8(0x7F), 0x27, 0x24], 'a key for a void seed'
	assert c.server.unlocked == 0	// and a bus unlock is not handed back after the other transport re-entered the session
	seed2 := exchange(mut c, mut t, mut &now, [u8(0x27), 0x01])[2..]
	mut key2 := [u8(0x27), 0x02]
	for b in seed2 {
		key2 << b ^ 0xFF
	}
	assert exchange(mut c, mut t, mut &now, key2) == [u8(0x67), 0x02]
	remote(mut c, [u8(0x10), 0x03], false)
	assert exchange(mut c, mut t, mut &now, [u8(0x2E), 0x01, 0x02, 0x11]) == [u8(0x7F), 0x2E, 0x33]
}

// The cross-transport security rule as a model, checked over random interleavings: the session is
// shared; an unlock belongs to the transport that ran the exchange; a seed is void after ANY session
// entry; a dropped remote tester ends its unlock and its exchange, and the session too if it entered
// it last; a reset asked over either transport either happens (power-on) or, its answer lost, is
// cancelled and changes nothing (a DoIP drop in between still ends what DoIP held). Each step's
// answer, the session and who holds the unlock must be the model's. 100,000 steps: the rarest path
// (a bus reset cancelled while DoIP holds the unlock) comes up a handful of times.
// ask_over: one request over the bus (0) or the other transport (1), whose answer it then sends
fn ask_over(tr int, mut c Connection, mut t isotp.Link, mut now &u64, req []u8) []u8 {
	if tr == 1 {
		r := remote(mut c, req, false)
		c.remote_sent()
		return r
	}
	return exchange(mut c, mut t, mut now, req)
}

struct SecModel {
mut:
	session     u8 = 0x01
	epoch       int
	unlocked    [2]bool
	pending     [2]int = [-1, -1]!
	remote_owns bool
}

fn (mut m SecModel) enter(sess u8, remote bool) {
	m.session = sess
	m.epoch++
	m.unlocked = [false, false]!
	m.remote_owns = remote
}

fn test_the_cross_transport_security_model_holds_over_random_interleavings() {
	security_model(false)
}

// the same model on the table a [doip] node must have (gated_conn, REQ-NET-012): a reset over
// either transport happens only in the extended session under THAT transport's own unlock, and is
// refused otherwise without changing anything — across the drops and aborts that follow it too
fn test_the_security_model_holds_with_the_reset_gated() {
	security_model(true)
}

fn security_model(gated bool) {
	mut c := if gated { gated_conn() } else { secured_conn() }
	c.server.s3_us = u64(1) << 60 // no S3 in this model
	c.server.serves_reset = true // the host shape: an answered reset returns the server to power-on
	mut t := new_tester()
	mut now := u64(0)
	mut m := SecModel{}
	mut rng := u32(0x2545F491)
	for step in 0 .. 100000 {
		rng ^= rng << 13
		rng ^= rng >> 17
		rng ^= rng << 5
		tr := int(rng & 1) // 0 = bus, 1 = remote
		op := (rng >> 1) % 12
		ctx := 'step ${step} op ${op} over ${if tr == 1 { 'remote' } else { 'bus' }}'
		// a reset is asked over DoIP (6, 7) or the bus (8..10) — the op draws the transport. On the
		// gated table it is served only in extended under THAT transport's own unlock; refused, it
		// changes nothing, whatever drop or abort follows it
		rt := if op in [u32(8), 9, 10] { 0 } else { 1 }
		reset_ok := !gated || (m.session == 0x03 && m.unlocked[rt])
		refusal := [u8(0x7F), 0x11, if m.session != 0x03 { u8(0x7F) } else { u8(0x33) }]
		match op {
			0, 1 {
				sess := if op == 0 { u8(0x03) } else { u8(0x01) }
				assert ask_over(tr, mut c, mut t, mut &now, [u8(0x10), sess])[0] == 0x50, ctx
				m.enter(sess, tr == 1)
			}
			2 {
				if m.session != 0x03 || m.unlocked[tr] {
					continue
				}
				sr := ask_over(tr, mut c, mut t, mut &now, [u8(0x27), 0x01])
				assert sr[0] == 0x67, '${ctx}: ${sr} model ${m}'
				m.pending[tr] = m.epoch
			}
			3 {
				if m.session != 0x03 {
					continue
				}
				mut key := [u8(0x27), 0x02]
				for i in 0 .. uds.seed_len {
					key << u8(0x10 + i) ^ 0xFF
				}
				r := ask_over(tr, mut c, mut t, mut &now, key)
				if m.pending[tr] == m.epoch {
					assert r == [u8(0x67), 0x02], ctx
					m.unlocked[tr] = true
					m.unlocked[1 - tr] = false
				} else {
					assert r == [u8(0x7F), 0x27, 0x24], '${ctx}: a key for a void seed: ${r}'
				}
				m.pending[tr] = -1
			}
			4 {
				r := ask_over(tr, mut c, mut t, mut &now, [u8(0x2E), 0x01, 0x02, u8(step)])
				ok := m.session == 0x03 && m.unlocked[tr]
				assert (r[0] == 0x6E) == ok, '${ctx}: write ${r} where the model says ${ok}'
			}
			5 {
				c.remote_dropped()
				if m.remote_owns {
					m.enter(0x01, false)
				}
				m.unlocked[1] = false
				m.pending[1] = -1
			}
			8, 9, 10 {
				// a reset asked over the bus: its answer sent (8: it happens), or lost (9: cancelled),
				// or lost after a DoIP drop in between (10)
				assert c.on_frame(now, sf(rx, [u8(0x11), 0x01])) == .request, ctx
				c.serve()
				if op == 10 {
					c.remote_dropped()
					if m.remote_owns {
						m.enter(0x01, false)
					}
					m.unlocked[1] = false
					m.pending[1] = -1
				}
				mut f := can.Frame{}
				assert c.produce(now, mut f), ctx
				want := if reset_ok { [u8(0x51), 0x01] } else { refusal }
				assert f.data[0] == u8(want.len) && f.data[1..1 + want.len] == want, '${ctx}: ${f.data} model ${m}'
				if op == 8 {
					c.housekeep(now)
					if reset_ok {
						m.enter(0x01, false)
						m.pending = [-1, -1]!
					}
				} else {
					c.abort_tx()
				}
			}
			11 {
				// a reset asked over DoIP, its answer ACKNOWLEDGED, then a request pipelined behind it
				// (acknowledged by DoIP, unanswered) whose connection drops: the reset still happens —
				// uds.RemoteReset, the rule the bootloader keeps too
				r := remote(mut c, [u8(0x11), 0x01], false)
				assert r == if reset_ok { [u8(0x51), 0x01] } else { refusal }, '${ctx}: ${r} model ${m}'
				c.remote_sent()
				assert remote(mut c, [u8(0x3E), 0x00], false).len == 0 || !reset_ok, ctx
				c.remote_dropped()
				if reset_ok {
					assert c.reset_due() == 0x01, '${ctx}: an acknowledged reset was cancelled'
					c.housekeep(now)
					m.enter(0x01, false)
					m.pending = [-1, -1]!
				} else {
					if m.remote_owns {
						m.enter(0x01, false)
					}
					m.unlocked[1] = false
					m.pending[1] = -1
				}
			}
			else {
				// a reset asked over DoIP: its answer sent (the reset happens), or the connection lost
				// first (cancelled — what its request hid comes back, the dropped tester's own does not)
				r := remote(mut c, [u8(0x11), 0x01], false)
				assert r == if reset_ok { [u8(0x51), 0x01] } else { refusal }, '${ctx}: ${r} model ${m}'
				if op == 6 {
					c.remote_sent()
					c.housekeep(now)
					if reset_ok {
						m.enter(0x01, false)
						m.pending = [-1, -1]!
					}
				} else {
					c.remote_dropped()
					if m.remote_owns {
						m.enter(0x01, false)
					}
					m.unlocked[1] = false
					m.pending[1] = -1
				}
			}
		}
		model_holds(c, m, ctx)
	}
}

// model_holds: the session and who holds the unlock are the model's — the unlock directly, not
// only when a later write happens to ask
fn model_holds(c &Connection, m SecModel, ctx string) {
	assert c.server.session == m.session, '${ctx}: session ${c.server.session} model ${m}'
	for x in 0 .. 2 {
		holds := c.server.unlocked != 0 && c.unlock_remote == (x == 1)
		assert holds == m.unlocked[x], '${ctx}: transport ${x} unlocked ${holds}, model ${m}'
	}
}

// a reset asked over one transport, then cancelled (its answer lost), gives the other its unlock back
fn test_a_cancelled_reset_restores_the_hidden_unlock() {
	mut c := secured_conn()
	c.server.serves_reset = true
	c.owner_resets = true
	mut t := new_tester()
	mut now := u64(0)
	exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])
	seed := exchange(mut c, mut t, mut &now, [u8(0x27), 0x01])[2..]
	mut key := [u8(0x27), 0x02]
	for b in seed {
		key << b ^ 0xFF
	}
	assert exchange(mut c, mut t, mut &now, key) == [u8(0x67), 0x02]
	assert remote(mut c, [u8(0x11), 0x01], false) == [u8(0x51), 0x01]
	c.remote_dropped() // the DoIP answer never left: the reset is cancelled
	assert c.reset_due() == 0
	assert exchange(mut c, mut t, mut &now, [u8(0x2E), 0x01, 0x02, 0x11]) == [u8(0x6E), 0x01, 0x02], 'the bus lost its unlock to a cancelled reset'
}

// a DoIP unlock hidden by a bus reset request does not come back as the bus's after DoIP drops
fn test_a_dropped_testers_hidden_unlock_is_not_handed_to_the_bus() {
	mut c := secured_conn()
	c.server.serves_reset = true
	c.owner_resets = true
	mut t := new_tester()
	mut now := u64(0)
	mut cc := &c
	over_doip := fn [mut cc] (req []u8) []u8 {
		return remote(mut cc, req, false)
	}
	over_doip([u8(0x10), 0x03])
	assert unlock(over_doip) == [u8(0x67), 0x02]
	c.on_frame(now, sf(rx, [u8(0x11), 0x01]))
	c.serve() // the bus asks for a reset: DoIP's unlock held back
	c.remote_dropped()
	mut f := can.Frame{}
	assert c.produce(now, mut f)
	c.abort_tx() // the bus answer is lost: the reset is cancelled
	assert c.server.unlocked == 0, 'the unlock of the dropped tester came back'
	assert exchange(mut c, mut t, mut &now, [u8(0x2E), 0x01, 0x02, 0x11])[..2] == [u8(0x7F), 0x2E]
}

// an answered DoIP request still on its way holds a reset the bus asked for in the same pass
fn test_a_bus_reset_waits_for_a_doip_answer_in_flight() {
	mut c := new_conn()
	c.server.serves_reset = true
	c.owner_resets = true
	assert remote(mut c, [u8(0x22), 0xF1, 0x90], false)[0] == 0x62 // answered, not yet sent
	assert c.on_frame(0, sf(rx, [u8(0x11), 0x01])) == .request
	c.serve()
	mut f := can.Frame{}
	assert c.produce(0, mut f)
	assert c.reset_due() == 0, 'the reset overtook the DoIP answer'
	c.remote_sent()
	assert c.reset_due() == 0x01
}

// S3 does not run while a DoIP answer is still on its way, as it does not while ISO-TP is busy
fn test_s3_holds_while_a_remote_answer_is_in_flight() {
	mut c := new_conn()
	c.server.s3_us = 1000
	c.housekeep(0)
	assert remote(mut c, [u8(0x10), 0x03], false)[0] == 0x50
	c.housekeep(5000) // the answer not yet sent: no timeout
	assert c.server.session == uds.session_extended
	c.remote_sent()
	c.housekeep(5500)
	assert c.server.session == uds.session_extended
	c.housekeep(7000)
	assert c.server.session == uds.session_default
}

// a request refused because a bus reset is pending is still acknowledged by DoIP: the reset waits
fn test_a_request_refused_under_a_pending_reset_still_holds_it() {
	mut c := new_conn()
	c.server.serves_reset = true
	c.owner_resets = true
	assert c.on_frame(0, sf(rx, [u8(0x11), 0x01])) == .request
	c.serve()
	assert remote(mut c, [u8(0x3E), 0x00], false).len == 0 // refused: a reset is pending
	mut f := can.Frame{}
	assert c.produce(0, mut f)
	assert c.reset_due() == 0, 'the reset overtook the DoIP acknowledgement'
	c.remote_sent()
	assert c.reset_due() == 0x01
}

// REQ-NET-020: a gateway routes only for a network tester holding the gateway's own unlock — the
// level it earned over the network, never a bus tester's
// @verifies REQ-NET-020
fn test_the_network_testers_unlock_is_what_a_router_reads() {
	mut c := secured_conn()
	mut t := new_tester()
	mut now := u64(0)
	mut cc := &c
	over_doip := fn [mut cc] (req []u8) []u8 {
		return remote(mut cc, req, false)
	}
	assert c.remote_unlocked() == 0
	// a bus tester's unlock is not the network's
	assert exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])[0] == 0x50
	seed := exchange(mut c, mut t, mut &now, [u8(0x27), 0x01])[2..]
	mut key := [u8(0x27), 0x02]
	for b in seed {
		key << b ^ 0xFF
	}
	assert exchange(mut c, mut t, mut &now, key) == [u8(0x67), 0x02]
	assert c.remote_unlocked() == 0
	// the network's own
	assert unlock(over_doip) == [u8(0x67), 0x02]
	assert c.remote_unlocked() == 1
	// gone with its connection
	c.remote_dropped()
	assert c.remote_unlocked() == 0
}

// @verifies REQ-CAN-TP-023
// the server's response capacity is the connection's maximum message: sixteen full DIDs in one
// read (545 bytes) go out whole at 4095, and draw responseTooLong at the default 520
fn test_the_response_capacity_follows_the_maximum_message() {
	mut req := [u8(0x22)]
	for k in 0 .. uds.max_dids {
		req << [u8(0x01), u8(k)]
	}
	for m in [isotp.default_message, isotp.message_limit] {
		mut c := conn_at(m)
		for k in 0 .. uds.max_dids {
			c.server.dids[k] = uds.Did{
				id:  u16(0x0100 + k)
				len: u8(uds.max_did_data)
			}
		}
		c.server.ndid = uds.max_dids
		mut t := new_tester()
		mut now := u64(0)
		got := exchange(mut c, mut t, mut &now, req)
		if m == isotp.default_message {
			assert got == [u8(0x7F), 0x22, uds.nrc_response_too_long]
		} else {
			assert got.len == 1 + uds.max_dids * (2 + uds.max_did_data)
			assert got[0] == 0x62 && got[got.len - 2 - uds.max_did_data] == 0x01
		}
	}
}

// @verifies REQ-CAN-TP-014
// a request longer than the connection's maximum starts no reception: the tester's first frame is
// refused with FC.OVFLW, its transmission ends, and nothing is served
fn test_a_request_over_the_maximum_is_refused_with_overflow() {
	mut c := conn_at(64)
	mut t := new_tester()
	req := []u8{len: 65, init: 0x2E}
	assert t.send(&req[0], req.len)
	for now in [u64(1000), 2000, 3000] {
		pass(mut c, now, mut t)
	}
	assert t.tx_aborts == 1 && !t.busy()
	assert !c.link.has_request() && c.link.idle()
	ok := []u8{len: 64, init: 0x3E}
	assert t.send(&ok[0], ok.len) // the maximum itself is taken
	for now in [u64(4000), 5000, 6000] {
		pass(mut c, now, mut t)
	}
	assert t.has_request() // answered (refused by the server, but carried whole)
}

// fd_sf: a single frame behind the CAN-FD escape on `id`, padded to `len` bytes
fn fd_sf(id u32, req []u8, len int) &can.Frame {
	mut f := &can.Frame{
		id:  id
		len: u8(len)
	}
	f.data[1] = u8(req.len)
	for i, b in req {
		f.data[2 + i] = b
	}
	return f
}

// @verifies REQ-CAN-TP-027 REQ-CAN-TP-028
// a connection at TX_DL 64 answers in CAN-FD frames — a 20-byte answer behind the escape in 24
// bytes, its flow control 8 — and takes a tester's 64-byte frames whole: a 200-byte request
// reassembles and is answered
fn test_a_connection_at_tx_dl_64_exchanges_fd_frames() {
	mut c := new_conn()
	c.link.tx_dl = 64
	c.server.dids[1].len = 17 // 62 F1 A0 + 17 bytes: a 20-byte answer
	assert c.on_frame(0, sf(rx, [u8(0x22), 0xF1, 0xA0])) == .request
	c.serve()
	mut f := can.Frame{}
	assert c.produce(0, mut f)
	assert f.len == 24 && f.data[..5] == [u8(0x00), 20, 0x62, 0xF1, 0xA0]
	assert !c.produce(0, mut f)
	mut t := new_tester()
	t.tx_dl = 64
	mut now := u64(0)
	mut req := []u8{len: 200, init: u8(index)}
	req[0] = 0x3E // a TesterPresent 200 bytes long: answered incorrectMessageLength once whole
	req[1] = 0x00
	assert exchange(mut c, mut t, mut &now, req) == [u8(0x7F), 0x3E, 0x13]
	// the flow control it answers a 64-byte first frame with is 8 bytes
	mut ff := &can.Frame{
		id:  rx
		len: 64
	}
	ff.data[0] = 0x10
	ff.data[1] = 100
	assert c.on_frame(now, ff) == .taken
	assert c.produce(now, mut f) && f.len == 8 && f.data[..3] == [u8(0x30), 0, 0]
}

// @verifies REQ-CAN-TP-019 REQ-CAN-TP-028
// a functional request behind the CAN-FD escape is served as on the physical id; a classic single
// frame in a 12-byte frame — one whose second byte is a valid escape length too (8), so only the
// escape byte refuses it, as on the physical id —, frames of 10 and 13 bytes (no CAN-FD length),
// and one longer than the connection's maximum are not requests and leave the link untouched
fn test_a_functional_request_in_a_can_fd_frame() {
	mut c := new_conn()
	mut out := can.Frame{}
	assert c.on_frame(0, fd_sf(fid, [u8(0x3E), 0x00, 0, 0, 0, 0, 0, 0, 0, 0], 12)) == .served // 0x3E of 10 bytes
	assert c.produce(0, mut out) && out.data[..4] == [u8(0x03), 0x7F, 0x3E, 0x13]
	mut classic := sf(fid, [u8(0x3E), 0x00])
	classic.len = 12
	mut classic_esc := sf(fid, [u8(0x08), 0x3E]) // 02 08 3E 00 ..: read through the escape, 8 bytes
	classic_esc.len = 12
	for bad in [classic, classic_esc, fd_sf(fid, [u8(0x3E), 0x00], 10),
		fd_sf(fid, [u8(0x3E), 0x00], 13)] {
		assert c.on_frame(0, bad) == .taken, '${bad.len} bytes'
		assert c.link.idle() && !c.produce(0, mut out), '${bad.len} bytes'
	}
	assert c.on_frame(0, fd_sf(fid, [u8(0x3E), 0x00], 12)) == .served
	assert c.produce(0, mut out) && out.data[..3] == [u8(0x02), 0x7E, 0x00]
	// on a connection whose maximum is 16, an escape single frame of 17 bytes is no request on either
	// id — a single frame has no flow control to refuse it with — and one of 16 is
	mut s := conn_at(16)
	long := []u8{len: 17, init: if index == 0 { u8(0x3E) } else { u8(0) }}
	assert s.on_frame(0, fd_sf(fid, long, 20)) == .taken
	assert s.on_frame(0, fd_sf(rx, long, 20)) == .taken
	assert s.link.idle() && !s.produce(0, mut out)
	assert s.on_frame(0, fd_sf(fid, long[..16], 20)) == .served
	assert s.produce(0, mut out) && out.data[..4] == [u8(0x03), 0x7F, 0x3E, 0x13]
}

// @verifies REQ-CAN-TP-029
// a flow control the controller never takes (produce is never called: the transmit FIFO stays
// full) holds the connection — S3 held, functional requests dropped — only until N_Ar abandons the
// reception, 1 s after its first frame: then S3 runs from the last pass that held it, and a
// functional TesterPresent is served
fn test_n_ar_releases_a_connection_whose_flow_control_cannot_leave() {
	mut c := new_conn()
	c.server.s3_us = 5000
	mut t := new_tester()
	mut now := u64(0)
	exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])
	mut ff := sf(rx, [u8(0x2E), 0xF1, 0xA0, 1, 2, 3])
	ff.data[0] = 0x10 // a first frame of a 20-byte request: its CTS is owed
	ff.data[1] = 20
	start := now
	assert c.on_frame(start, ff) == .taken
	c.housekeep(start + 999_999)
	assert c.server.session == uds.session_extended && !c.link.idle()
	assert c.on_frame(start + 999_999, sf(fid, [u8(0x3E), 0x00])) == .taken // dropped: not quiet
	c.housekeep(start + 1_000_000)
	assert c.link.idle() && c.link.rx_aborts == 1
	c.housekeep(start + 999_999 + 5001)
	assert c.server.session == uds.session_default
	assert c.on_frame(start + 1_005_000, sf(fid, [u8(0x3E), 0x00])) == .served
}

// @verifies REQ-CAN-TP-030
// an answer the controller never takes (produce is never called: a tester that is gone, on a bus
// where nobody else acknowledges) holds the connection only until N_As gives it up — whether it is a
// single frame or the start of a longer one: then the owner may let its network sleep, and the next
// request is served. In a non-default session S3 runs from there, and ends the session
fn test_an_answer_that_cannot_leave_does_not_hold_the_connection() {
	for req in [[u8(0x3E), 0x00], [u8(0x22), 0xF1, 0x90]] {
		mut c := new_conn()
		c.server.s3_us = 5000
		mut t := new_tester()
		mut now := u64(0)
		assert c.on_frame(now, sf(rx, req)) == .request
		c.serve()
		c.housekeep(now)
		assert c.active()
		c.housekeep(999_999)
		assert c.active(), 'given up early'
		c.housekeep(1_000_000)
		assert !c.active() && c.link.tx_aborts == 1, 'an answer nobody can get keeps the network up'
		// in the extended session: S3 is held until then, and runs after it
		now = 2_000_000
		exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])
		start := now
		assert c.on_frame(start, sf(rx, req)) == .request
		c.serve()
		c.housekeep(start)
		c.housekeep(start + 999_999)
		c.housekeep(start + 1_000_000)
		assert c.link.idle() && c.server.session == uds.session_extended && c.active()
		c.housekeep(start + 999_999 + 5001)
		assert c.server.session == uds.session_default && !c.active()
	}
}

// @verifies REQ-CAN-TP-030 REQ-DIAG-028
// an ECUReset or a programming handoff whose answer the controller never takes is not performed
// once ISO-TP gives the answer up: the link is idle then as after an answer that left, and the
// session stands. A reset the other transport asked for was not the lost answer's, and no longer
// waits for it
fn test_a_reset_whose_answer_cannot_leave_is_not_performed() {
	for req in [[u8(0x11), 0x01], [u8(0x10), 0x02]] {
		for owner in [true, false] {
			if !owner && req[0] == 0x10 {
				continue // a handoff has an owner that resets
			}
			mut c := handoff_conn()
			c.owner_resets = owner
			mut t := new_tester()
			mut now := u64(0)
			exchange(mut c, mut t, mut &now, [u8(0x10), 0x03])
			start := now
			assert c.on_frame(start, sf(rx, req)) == .request
			c.serve()
			for us in [u64(0), 500_000, 999_999, 1_000_000, 1_010_000] {
				c.housekeep(start + us)
				assert c.reset_due() == 0, '${req} performed ${us} us after its unsent answer'
			}
			assert c.link.idle() && c.server.reset_req == 0
			assert c.server.session == uds.session_extended, '${req} applied without its answer'
			// asked again with the bus back, it happens
			now = start + 1_010_000
			assert c.on_frame(now, sf(rx, req)) == .request
			c.serve()
			mut f := can.Frame{}
			assert c.produce(now, mut f)
			if owner {
				assert c.reset_due() != 0
			} else {
				c.housekeep(now)
				assert c.server.session == uds.session_default
			}
		}
	}
	// a DoIP reset, answered and acknowledged while a bus answer waits for a FIFO nobody drains
	mut c := new_conn()
	c.server.serves_reset = true
	c.owner_resets = true
	assert c.on_frame(0, sf(rx, [u8(0x3E), 0x00])) == .request
	c.serve()
	assert remote(mut c, [u8(0x11), 0x01], false) == [u8(0x51), 0x01]
	c.remote_sent()
	c.housekeep(0)
	assert c.reset_due() == 0
	c.housekeep(1_000_000)
	assert c.reset_due() == 0x01
}

// ---- 29-bit identifiers (REQ-CAN-TP-040..043): the format is part of the id ----

// a node on normal fixed addressing: its own address 0x10, the tester 0xF1, functional 0x33
const rx29 = u32(0x18DA10F1)
const tx29 = u32(0x18DAF110)
const fid29 = u32(0x18DB33F1)

fn conn29() Connection {
	mut c := new_conn()
	c.rx_id = rx29
	c.tx_id = tx29
	c.functional_id = fid29
	c.ext = true
	return c
}

// sf_on: a single frame on `id` in a format
fn sf_on(id u32, ext bool, req []u8) &can.Frame {
	mut f := sf(id, req)
	f.ext = ext
	return f
}

// pass_on: pass() on the connection's own ids and format — the tester sends on rx_id as the
// connection's format says, and every frame the connection sends is on tx_id in that format
fn pass_on(mut c Connection, now u64, mut t isotp.Link) {
	c.housekeep(now)
	mut p := isotp.Pdu{}
	for t.poll(now, mut p) {
		mut f := frame_of(c.rx_id, p)
		f.ext = c.ext
		if c.on_frame(now, f) == .request {
			break
		}
	}
	c.serve()
	mut f := can.Frame{}
	for c.produce(now, mut f) {
		assert f.id == c.tx_id && f.ext == c.ext
		t.on_frame(now, pdu_of(&f))
	}
}

fn exchange_on(mut c Connection, mut t isotp.Link, mut now &u64, req []u8) []u8 {
	assert t.send(&req[0], req.len)
	for _ in 0 .. 50 {
		unsafe {
			*now += 1000
		}
		pass_on(mut c, *now, mut t)
		if t.has_request() {
			mut buf := []u8{len: isotp.message_limit}
			n := t.take(unsafe { &buf[0] })
			return buf[..n]
		}
	}
	assert false, 'no answer to ${req}'
	return []u8{}
}

fn test_a_29_bit_connection_takes_29_bit_requests_and_answers_in_29_bit() {
	mut c := conn29()
	// the same number as an 11-bit frame is another frame
	assert c.on_frame(0, sf_on(rx29, false, [u8(0x3E), 0x00])) == .other
	assert c.on_frame(0, sf_on(rx29, true, [u8(0x3E), 0x00])) == .request
	c.serve()
	mut f := can.Frame{}
	assert c.produce(0, mut f)
	assert f.ext && f.id == tx29
	assert f.data[0] == 0x02 && f.data[1] == 0x7E && f.data[2] == 0x00
}

fn test_a_29_bit_connection_takes_29_bit_functional_requests_only() {
	mut c := conn29()
	assert c.on_frame(0, sf_on(fid29, false, [u8(0x3E), 0x00])) == .other
	assert c.on_frame(0, sf_on(fid29, true, [u8(0x3E), 0x00])) == .served
	mut f := can.Frame{}
	assert c.produce(0, mut f) // its answer, on the physical response id
	assert f.ext && f.id == tx29
}

// normal fixed addressing at priority 6: an id is compared whole, so the same request at priority 7
// (0x1CDA10F1) is not this connection's
fn test_a_normal_fixed_request_at_another_priority_is_not_served() {
	mut c := conn29()
	assert c.on_frame(0, sf_on(0x1CDA10F1, true, [u8(0x3E), 0x00])) == .other
	assert c.on_frame(0, sf_on(0x1CDB33F1, true, [u8(0x3E), 0x00])) == .other
	assert c.link.idle()
}

// a multi-frame request and answer, the tester's flow control and ours all 29-bit
fn test_a_29_bit_connection_runs_a_multi_frame_exchange() {
	mut c := conn29()
	mut t := new_tester()
	mut now := u64(0)
	mut want := [u8(0x62), 0xF1, 0x90]
	want << name.bytes()
	assert exchange_on(mut c, mut t, mut &now, [u8(0x22), 0xF1, 0x90]) == want
	// a 10-byte write request arrives as a first frame and consecutive frames: refused (no
	// writable DID) only once it is whole, so the flow control it needed went out as 29-bit
	got := exchange_on(mut c, mut t, mut &now, [u8(0x2E), 0xF1, 0x90, 1, 2, 3, 4, 5, 6, 7])
	assert got.len == 3 && got[0] == 0x7F && got[1] == 0x2E
}

// 29-bit on small ids: `ext` with an id at or below 0x7FF is a 29-bit id still, never the 11-bit one
fn test_a_29_bit_connection_on_small_ids_ignores_their_11_bit_frames() {
	mut c := new_conn()
	c.ext = true
	assert c.on_frame(0, sf(rx, [u8(0x3E), 0x00])) == .other
	assert c.on_frame(0, sf(fid, [u8(0x3E), 0x00])) == .other
	assert c.on_frame(0, sf_on(rx, true, [u8(0x3E), 0x00])) == .request
	c.serve()
	mut f := can.Frame{}
	assert c.produce(0, mut f)
	assert f.ext && f.id == tx
}

// @verifies REQ-CAN-TP-027 REQ-CAN-TP-040
// a 29-bit connection at TX_DL 64: the format and the frame length apply together — its 20-byte
// answer is one 29-bit frame of 24 bytes behind the escape, and a tester's 29-bit 64-byte frames
// reassemble into a 200-byte request that is answered on its 29-bit response id
fn test_a_29_bit_connection_at_tx_dl_64_exchanges_fd_frames() {
	mut c := conn29()
	c.link.tx_dl = 64
	c.server.dids[1].len = 17 // 62 F1 A0 + 17 bytes: a 20-byte answer
	assert c.on_frame(0, sf_on(rx29, true, [u8(0x22), 0xF1, 0xA0])) == .request
	c.serve()
	mut f := can.Frame{}
	assert c.produce(0, mut f)
	assert f.ext && f.id == tx29 && f.len == 24
	assert f.data[..5] == [u8(0x00), 20, 0x62, 0xF1, 0xA0]
	mut t := new_tester()
	t.tx_dl = 64
	mut now := u64(0)
	mut req := []u8{len: 200, init: u8(index)}
	req[0] = 0x3E // a TesterPresent 200 bytes long: answered incorrectMessageLength once whole
	req[1] = 0x00
	assert exchange_on(mut c, mut t, mut &now, req) == [u8(0x7F), 0x3E, 0x13]
}
