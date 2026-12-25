module someip

import comm.com

// SOME/IP wire codec + rx envelope gate (docs/someip.md) — the standard 16-byte
// header, big-endian on the wire; the payload (the config-derived layout, or a
// module's own bytes) is opaque here. Pure bytes-in/bytes-out platform V, no
// sockets, no alloc: the glue owns UDP (the netx_glue byte-pipe seam, as DoIP)
// and checks the source endpoint; the router owns payload-vs-route length.
//
// Scope: encode/decode + notification tx + the event rx gate (P1/P2), and
// the RPC transport (P3, this layer): request/response/error builders with
// the correlation law — a response mirrors its request's Request ID — plus
// the server-side request gate. The client adapter state (one in-flight per
// method, deadline, drain) arrives with the method-routing rung; SD does not
// exist on target (static endpoints, REQ-NET-017).

pub const header_len = 16
pub const max_payload = com.max_pdu // of a request: the shell's command line

// max_event bounds an event's payload: with this header, UDP's 8 bytes and IP's 20 it stays inside one
// 1500-byte Ethernet packet, so an event is never fragmented and never segmented (no SOME/IP-TP).
pub const max_event = 1400

// max_rpc bounds a method RESPONSE payload — the one place a real payload
// outgrows a CAN-FD frame (the doc's open-question trigger: shell help/ps
// run to hundreds of bytes). RESPONSES ONLY: a request stays at
// max_payload; a response rides one datagram (~1.4 KB available), never segmentation.
pub const max_rpc = 1024

// max_datagram bounds what is RECEIVED: the largest UDP payload one unfragmented Ethernet frame
// carries (1500 less 20 IP and 8 UDP). Longer than one message on purpose — a sender may pack
// several into a datagram (Walk below), and a packed one is as long as its sender made it.
pub const max_datagram = 1472

pub const proto_ver = u8(0x01)
pub const event_bit = u16(0x8000) // bit 15 of the method/event id: set = event

// message types (the subset the design admits)
pub const mt_request = u8(0x00)
pub const mt_notification = u8(0x02)
pub const mt_response = u8(0x80)
pub const mt_error = u8(0x81)

// return codes (the standard set the phases use)
pub const rc_ok = u8(0x00)
pub const rc_not_ok = u8(0x01)
pub const rc_unknown_service = u8(0x02)
pub const rc_unknown_method = u8(0x03)
pub const rc_not_ready = u8(0x04)
pub const rc_timeout = u8(0x06)
pub const rc_wrong_proto = u8(0x07)
pub const rc_wrong_iface = u8(0x08)
pub const rc_malformed = u8(0x09)
pub const rc_wrong_type = u8(0x0A)

// deployment-defined return codes (the standard's 0x20..0x5E application
// range): denied = the access gate refused a state-changing method
// (REQ-NET-018 — reachability alone grants no mutation).
pub const rc_denied = u8(0x20)

pub struct Header {
pub mut:
	service u16
	method  u16 // method/event id; bit 15 set = event/notification
	length  u32 // 8 + payload bytes (everything after the Length field)
	client  u16 // Request ID high half; 0 on notifications
	session u16 // Request ID low half; 0 on the notifications we send, any value on a received one
	proto   u8
	iface   u8
	mtype   u8
	rcode   u8
}

// encode writes the 16-byte header into dst (big-endian) and returns header_len.
pub fn encode(h Header, dst &u8) int {
	unsafe {
		dst[0] = u8(h.service >> 8)
		dst[1] = u8(h.service)
		dst[2] = u8(h.method >> 8)
		dst[3] = u8(h.method)
		dst[4] = u8(h.length >> 24)
		dst[5] = u8(h.length >> 16)
		dst[6] = u8(h.length >> 8)
		dst[7] = u8(h.length)
		dst[8] = u8(h.client >> 8)
		dst[9] = u8(h.client)
		dst[10] = u8(h.session >> 8)
		dst[11] = u8(h.session)
		dst[12] = h.proto
		dst[13] = h.iface
		dst[14] = h.mtype
		dst[15] = h.rcode
	}
	return header_len
}

// decode parses a datagram's header. ok = false when the datagram cannot hold one.
pub fn decode(data &u8, data_len int) (Header, bool) {
	if data_len < header_len {
		return Header{}, false
	}
	mut h := Header{}
	unsafe {
		h.service = (u16(data[0]) << 8) | u16(data[1])
		h.method = (u16(data[2]) << 8) | u16(data[3])
		h.length = (u32(data[4]) << 24) | (u32(data[5]) << 16) | (u32(data[6]) << 8) | u32(data[7])
		h.client = (u16(data[8]) << 8) | u16(data[9])
		h.session = (u16(data[10]) << 8) | u16(data[11])
		h.proto = data[12]
		h.iface = data[13]
		h.mtype = data[14]
		h.rcode = data[15]
	}
	return h, true
}

// Walk takes the SOME/IP messages of one received datagram in turn: a sender may put several in
// one, each with its own header, and the Length field is where one ends and the next begins
// (AUTOSAR PRS_SOMEIP_00535/_00140; at any alignment, _00142). vsomeip packs the events it sends
// close together by default.
pub struct Walk {
mut:
	len int // the datagram's bytes
	at  int // where its next message begins
}

// begin starts on a datagram of `len` bytes. An empty one holds no message; the caller counts it.
pub fn (mut w Walk) begin(len int) {
	w.len = len
	w.at = 0
}

// done: every message of the datagram has been taken, so the next one can be received.
pub fn (w Walk) done() bool {
	return w.at >= w.len
}

// next takes one message: where it begins in `data` (the datagram) and its length, header
// included. Length 0 = what is left is not a whole message; nothing says where another would
// begin, so the walk is over and the caller counts one drop.
pub fn (mut w Walk) next(data &u8) (int, int) {
	at := w.at
	left := w.len - at
	w.at = w.len
	if left < header_len {
		return at, 0
	}
	length := unsafe { (u32(data[at + 4]) << 24) | (u32(data[at + 5]) << 16) | (u32(data[at + 6]) << 8) | u32(data[at + 7]) }
	// compared before it is added to: the field is the sender's, up to 2^32 - 1
	if length < u32(header_len - 8) || length > u32(left - 8) {
		return at, 0
	}
	w.at = at + 8 + int(length)
	return at, 8 + int(length)
}

// notification builds the tx header for an event publication: rc ok and Request ID zero — no
// client, and the session id 0 of a sender that keeps no session count, which every receiver
// takes (PRS_SOMEIP_00932, _00935).
pub fn notification(service u16, event u16, iface u8, payload_len int) Header {
	return Header{
		service: service
		method:  event
		length:  u32(8 + payload_len)
		proto:   proto_ver
		iface:   iface
		mtype:   mt_notification
		rcode:   rc_ok
	}
}

// Drop is why an inbound datagram was refused — the platform counts by reason
// (REQ-NET-015: counted and dropped, never faulting). .none = accept.
pub enum Drop {
	none
	short   // datagram cannot hold a header
	proto   // wrong protocol version
	service // foreign service id
	iface   // interface version mismatch
	mtype   // message type not legal for the phase
	method  // the id's bit-15 class does not match its role (event set, method clear)
	fixed   // a fixed field violated: a notification's Client ID or Return Code
	// not zero, or a request without a live client and session id / with rc set
	length   // Length inconsistent with the message's bytes
	oversize // payload exceeds the shared PDU bound
}

// --- P3 RPC transport (docs/someip.md): builders + the server-side gate ---

// request builds a client request header for `method` (bit 15 clear). The
// Request ID is the correlation token: client + session, mirrored verbatim by
// the response (REQ-NET-016). Both halves must be live (nonzero; session
// wraps 1..): the server gate refuses a dead client or session id.
pub fn request(service u16, method u16, client u16, session u16, iface u8, payload_len int) Header {
	return Header{
		service: service
		method:  method
		length:  u32(8 + payload_len)
		client:  client
		session: session
		proto:   proto_ver
		iface:   iface
		mtype:   mt_request
		rcode:   rc_ok
	}
}

// response builds the success response to `req`: the correlation law — the
// request's service/method/Request ID mirrored verbatim — with only the
// message type (0x80) and payload differing.
pub fn response(req Header, payload_len int) Header {
	mut h := req
	h.length = u32(8 + payload_len)
	h.mtype = mt_response
	h.rcode = rc_ok
	return h
}

// error_response builds the distinguishable failure answer to `req`: message
// type 0x81, the given nonzero return code, no payload — the outcome stays
// attributable to the originating request (same mirrored Request ID) without
// inventing a payload schema for failures.
pub fn error_response(req Header, rc u8) Header {
	mut h := req
	h.length = u32(8)
	h.mtype = mt_error
	h.rcode = rc
	return h
}

// check_request validates an inbound REQUEST envelope against the configured
// identity — the server-side twin of check_event. Same counter discipline
// (identity before shape); method ids have bit 15 CLEAR, and the Request ID
// must be fully live: nonzero session AND nonzero client (zero client is the
// non-request reserve — mirroring it back would hand strict peers an invalid
// correlation id). Whether the method id is actually served is the router's
// check (unknown method -> rc_unknown_method error response, not a silent
// drop).
pub fn check_request(h Header, msg_len int, service u16, iface u8) Drop {
	if msg_len < header_len {
		return .short
	}
	if h.proto != proto_ver {
		return .proto
	}
	if h.service != service {
		return .service
	}
	if h.iface != iface {
		return .iface
	}
	if h.mtype != mt_request {
		return .mtype
	}
	if (h.method & event_bit) != 0 {
		return .method
	}
	if h.client == 0 || h.session == 0 || h.rcode != rc_ok {
		return .fixed
	}
	if h.length != u32(msg_len - 8) {
		return .length
	}
	if msg_len - header_len > max_payload {
		return .oversize
	}
	return .none
}

// check_event validates an inbound NOTIFICATION envelope against the configured
// identity (docs/someip.md "On rx") — everything except the UDP source (the
// glue's check) and payload-vs-route length (the router's, which knows the
// frame). Order matters for the counters: identity before shape. The Session ID
// is not looked at: a sender with session handling on counts its events there
// (PRS_SOMEIP_00933, vsomeip's default), one without sends 0, and a receiver
// that keeps no session handling ignores it (_00935). Loss is E2E's to report.
pub fn check_event(h Header, msg_len int, service u16, iface u8) Drop {
	if msg_len < header_len {
		return .short
	}
	if h.proto != proto_ver {
		return .proto
	}
	if h.service != service {
		return .service
	}
	if h.iface != iface {
		return .iface
	}
	if h.mtype != mt_notification {
		return .mtype
	}
	if (h.method & event_bit) == 0 {
		return .method
	}
	if h.client != 0 || h.rcode != rc_ok {
		return .fixed
	}
	if h.length != u32(msg_len - 8) {
		return .length
	}
	if msg_len - header_len > max_event {
		return .oversize
	}
	return .none
}
