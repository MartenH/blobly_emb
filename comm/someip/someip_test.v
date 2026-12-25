module someip

// Host-run SOME/IP envelope tests (sim-first): the same bytes the H735 will
// send/see over UDP, without hardware. Golden vectors are hand-computed
// big-endian: an event's header and a request's, its response and its error, so
// both halves of REQ-NET-014. Groundwork for REQ-NET-015, left untagged here: its
// counted-drop routing path is examples/host_someip's.
// @verifies REQ-NET-014

// the doc's sketch: service 0x0100, event 0x8001, iface version 1, 4-byte payload
fn golden() Header {
	return notification(0x0100, 0x8001, 1, 4)
}

const golden_bytes = [u8(0x01), 0x00, 0x80, 0x01, 0x00, 0x00, 0x00, 0x0C, 0x00, 0x00, 0x00, 0x00,
	0x01, 0x01, 0x02, 0x00]

fn test_encode_matches_golden_vector() {
	mut buf := [header_len]u8{}
	n := encode(golden(), &buf[0])
	assert n == header_len
	for i in 0 .. header_len {
		assert buf[i] == golden_bytes[i], 'byte ${i}'
	}
}

fn test_decode_roundtrips_golden_vector() {
	h, ok := decode(&golden_bytes[0], golden_bytes.len)
	assert ok
	assert h == golden()
}

fn test_decode_rejects_short_datagram() {
	_, ok := decode(&golden_bytes[0], header_len - 1)
	assert !ok
}

fn test_event_accepts_the_golden_envelope() {
	assert check_event(golden(), header_len + 4, 0x0100, 1) == Drop.none
}

fn test_event_drops_by_reason() {
	dlen := header_len + 4
	mut h := golden()
	h.proto = 0x02
	assert check_event(h, dlen, 0x0100, 1) == Drop.proto

	h = golden()
	assert check_event(h, dlen, 0x0200, 1) == Drop.service // foreign service
	assert check_event(h, dlen, 0x0100, 2) == Drop.iface // stale build

	h.mtype = mt_request
	assert check_event(h, dlen, 0x0100, 1) == Drop.mtype

	h = golden()
	h.method = 0x0001 // a method id where an event must be
	assert check_event(h, dlen, 0x0100, 1) == Drop.method
}

fn test_event_drops_nonzero_fixed_fields() {
	dlen := header_len + 4
	mut h := golden()
	h.client = 0x0E00
	assert check_event(h, dlen, 0x0100, 1) == Drop.fixed
	h = golden()
	h.rcode = rc_not_ok
	assert check_event(h, dlen, 0x0100, 1) == Drop.fixed
}

// A sender that counts its events in the Session ID (vsomeip by default) is accepted at every
// value, the wrap's included; one that sends 0 — the golden envelope — as before.
fn test_event_accepts_any_session() {
	for session in [u16(1), 2, 0x7FFF, 0xFFFF] {
		mut h := golden()
		h.session = session
		assert check_event(h, header_len + 4, 0x0100, 1) == Drop.none, 'session ${session}'
	}
}

fn test_event_drops_inconsistent_length() {
	// header claims 4 payload bytes, datagram carries 8: a self-inconsistent
	// envelope must never reach a fixed-layout decoder
	assert check_event(golden(), header_len + 8, 0x0100, 1) == Drop.length
}

fn test_event_drops_oversize_payload() {
	h := notification(0x0100, 0x8001, 1, max_payload + 1)
	dlen := header_len + max_payload + 1
	assert check_event(h, dlen, 0x0100, 1) == Drop.oversize
}

// --- several messages in one datagram -------------------------------------

struct Piece {
	at  int
	len int
}

// walked takes every message of a datagram, and the refusal that ends a broken one (len 0).
fn walked(d []u8) []Piece {
	mut out := []Piece{}
	mut w := Walk{}
	w.begin(d.len)
	first := [u8(0)] // an empty datagram has no byte to point at
	for {
		at, n := w.next(if d.len > 0 { unsafe { &d[0] } } else { unsafe { &first[0] } })
		out << Piece{at, n}
		if w.done() {
			return out
		}
		assert out.len <= max_datagram / header_len, 'the walk does not end'
	}
	return out
}

// event_bytes is one notification as it lies on the wire: header, then `n` payload bytes.
fn event_bytes(event u16, session u16, n int) []u8 {
	mut h := notification(0x0100, event, 1, n)
	h.session = session
	mut d := []u8{len: header_len + n, init: u8(0xA0 + index)}
	encode(h, unsafe { &d[0] })
	return d
}

fn test_walk_one_message() {
	assert walked(event_bytes(0x8001, 0, 4)) == [Piece{0, 20}]
	assert walked(event_bytes(0x8001, 0, 0)) == [Piece{0, 16}] // no payload: Length 8
}

// each message ends where its own Length says, so the ones after a 1-byte payload are unaligned
fn test_walk_takes_each_message_of_a_packed_datagram() {
	mut d := event_bytes(0x8001, 1, 1)
	d << event_bytes(0x8002, 1, 3)
	d << event_bytes(0x8001, 2, 0)
	pieces := walked(d)
	assert pieces == [Piece{0, 17}, Piece{17, 19}, Piece{36, 16}]
	for i, event in [u16(0x8001), 0x8002, 0x8001] {
		h, ok := decode(unsafe { &d[pieces[i].at] }, pieces[i].len)
		assert ok
		assert h.method == event
		assert check_event(h, pieces[i].len, 0x0100, 1) == Drop.none
	}
	// the most a datagram holds
	mut full := []u8{}
	for _ in 0 .. max_datagram / header_len {
		full << event_bytes(0x8001, 0, 0)
	}
	assert full.len == max_datagram
	assert walked(full).len == max_datagram / header_len
}

// What is not a whole message ends the walk with ONE refusal; the messages before it stand.
fn test_walk_ends_at_what_is_not_a_message() {
	good := event_bytes(0x8001, 1, 2)
	assert walked([]u8{}) == [Piece{0, 0}] // empty
	assert walked(good[..header_len - 1]) == [Piece{0, 0}] // no room for a header
	assert walked(good[..good.len - 1]) == [Piece{0, 0}] // claims a byte that is not there
	mut tail := good.clone()
	tail << [u8(1), 2, 3]
	assert walked(tail) == [Piece{0, 18}, Piece{18, 0}]
	// a Length no message can have: under the 8 bytes it always covers, or past the datagram —
	// 0xFFFFFFF8 + 8 is 0 in 32 bits, and must not read as an empty message
	for length in [u32(0), 7, 11, 0x7FFFFFFF, 0xFFFFFFF7, 0xFFFFFFF8, 0xFFFFFFFF] {
		mut second := event_bytes(0x8002, 1, 2)
		second[4] = u8(length >> 24)
		second[5] = u8(length >> 16)
		second[6] = u8(length >> 8)
		second[7] = u8(length)
		mut d := good.clone()
		d << second
		assert walked(d) == [Piece{0, 18}, Piece{18, 0}], 'Length 0x${length.hex()}'
	}
}

// A drain bounded in messages stops inside a datagram and goes on from there in its next pass; a
// new datagram starts from its own beginning.
fn test_walk_is_kept_between_passes() {
	mut d := event_bytes(0x8001, 1, 1)
	d << event_bytes(0x8002, 1, 1)
	mut w := Walk{}
	assert w.done() // nothing received yet
	w.begin(d.len)
	at, n := w.next(unsafe { &d[0] })
	assert at == 0 && n == 17
	assert !w.done()
	at2, n2 := w.next(unsafe { &d[0] })
	assert at2 == 17 && n2 == 17
	assert w.done()
	w.begin(17)
	at3, n3 := w.next(unsafe { &d[0] })
	assert at3 == 0 && n3 == 17
}

// --- P3 RPC transport: builders + the server-side request gate ------------
// Groundwork for REQ-NET-016, deliberately left untagged for trace: 016
// verifies when a configured method is invocable end to end (the routing
// rung), not from the transport layer alone.

// the doc's sketch: method 0x0001 on the same service, client 0x0E01,
// session 7, 2-byte payload
fn golden_req() Header {
	return request(0x0100, 0x0001, 0x0E01, 7, 1, 2)
}

const golden_req_bytes = [u8(0x01), 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x0A, 0x0E, 0x01, 0x00,
	0x07, 0x01, 0x01, 0x00, 0x00]

fn test_request_matches_golden_vector() {
	mut buf := [header_len]u8{}
	n := encode(golden_req(), &buf[0])
	assert n == header_len
	for i in 0 .. header_len {
		assert buf[i] == golden_req_bytes[i], 'byte ${i}'
	}
}

fn test_response_mirrors_the_request_id() {
	// the correlation law (REQ-NET-016's core): service/method/client/session
	// mirrored verbatim; only type, length and rc may differ
	r := response(golden_req(), 4)
	assert r.service == golden_req().service
	assert r.method == golden_req().method
	assert r.client == golden_req().client
	assert r.session == golden_req().session
	assert r.iface == golden_req().iface
	assert r.mtype == mt_response
	assert r.rcode == rc_ok
	assert r.length == u32(8 + 4)
}

fn test_error_response_is_distinguishable() {
	e := error_response(golden_req(), rc_unknown_method)
	assert e.mtype == mt_error
	assert e.rcode == rc_unknown_method
	assert e.length == u32(8) // no payload: failures carry no schema
	// still attributable to the originating request
	assert e.client == golden_req().client
	assert e.session == golden_req().session
}

fn test_request_gate_accepts_the_golden_envelope() {
	assert check_request(golden_req(), header_len + 2, 0x0100, 1) == Drop.none
}

fn test_request_gate_drops_by_reason() {
	dlen := header_len + 2
	mut h := golden_req()
	h.proto = 0x02
	assert check_request(h, dlen, 0x0100, 1) == Drop.proto

	h = golden_req()
	assert check_request(h, dlen, 0x0200, 1) == Drop.service // foreign service
	assert check_request(h, dlen, 0x0100, 2) == Drop.iface // stale build

	h.mtype = mt_notification
	assert check_request(h, dlen, 0x0100, 1) == Drop.mtype

	h = golden_req()
	h.method = 0x8001 // an event id where a method must be
	assert check_request(h, dlen, 0x0100, 1) == Drop.method

	h = golden_req()
	h.session = 0 // a dead session id could not correlate the response
	assert check_request(h, dlen, 0x0100, 1) == Drop.fixed
	h = golden_req()
	h.client = 0 // the non-request reserve: an invalid correlation id
	assert check_request(h, dlen, 0x0100, 1) == Drop.fixed
	h = golden_req()
	h.rcode = rc_not_ok
	assert check_request(h, dlen, 0x0100, 1) == Drop.fixed

	assert check_request(golden_req(), header_len + 6, 0x0100, 1) == Drop.length

	ho := request(0x0100, 0x0001, 0x0E01, 7, 1, max_payload + 1)
	assert check_request(ho, header_len + max_payload + 1, 0x0100, 1) == Drop.oversize
}
