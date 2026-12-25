module trace

import comm.com
import comm.isotp
import driver.can

// TraceModule makes trace an ordinary bus client (see docs/com-modules.md): it owns a capture ring,
// applies routed commands through the existing handle_cmd primitive, and produces the response +
// record stream. The generator routes frames straight to the endpoint handlers (the mechanical
// `on_<endpoint>` convention) — the module never inspects ids; where each port rides on the wire is
// the ecu.toml binding's business.
//
// Two dump wire formats, selected by which endpoints the config binds:
//   - raw:    no `dump_fc` bound — the frozen ring streams as raw 8-byte records on `record`
//             (no flow control needed; candump/decode_trace.py-friendly).
//   - iso-tp: `dump_fc` bound — the ring streams as ONE pack_block payload (header + epoch +
//             records) through an ISO-TP link, flow-controlled by the host on `dump_fc`. This is
//             the format blobly_net's swimlane consumes natively.
pub const endpoints = [
	com.Endpoint{
		name: 'cmd'
		dir:  .rx
		dlc:  8
		doc:  'TraceCmd control (arm/stop/reset/dump/status)'
	},
	com.Endpoint{
		name: 'dump_fc'
		dir:  .rx
		dlc:  8
		doc:  'ISO-TP flow control for the block dump (binding it selects the ISO-TP dump)'
	},
	com.Endpoint{
		name: 'rsp'
		dir:  .tx
		dlc:  8
		doc:  'command response'
	},
	com.Endpoint{
		name: 'record'
		dir:  .tx
		dlc:  8
		doc:  'the dump stream: raw records, or ISO-TP block frames when dump_fc is bound'
	},
]

// dump_block is the longest ISO-TP message of the dump stream: one self-describing block, an 8-byte
// header and a full 64-record window (8 + 64 x 8). The trace's own stream, not the node's
// diagnostic connection: the host reads a dump at this size whatever the node's [isotp]
// max_message is.
pub const dump_block = 8 + 64 * 8

pub struct TraceModule {
mut:
	rsp_id    u32
	record_id u32
	core      u8
	use_isotp bool // dump_fc bound -> ISO-TP block dump; else the raw record stream
	buf      TraceBuffer
	link     isotp.Link
	rsp      [8]u8
	rsp_due  bool
	// the answers behind `rsp`, oldest first: an owner whose receive drain serves other modules too
	// cannot stop at an unsent answer, so it may give a second command before the first one's is out
	more   [rsp_more][8]u8
	more_n u8
	dumping  bool // raw-stream progress
	dump_pos u32  // next record_at() index while a raw dump streams
	// A SATELLITE core's imported window (multi-image targets): the bus owner fetches the
	// remote core's frozen snapshot over shared memory, loads it here, and produce() streams
	// it as that core's OWN self-describing block once the local block's transfer completes —
	// the host reads one ISO-TP transfer per core (mask_popcount blocks), decoder unchanged.
	remote      TraceBuffer
	remote_core u8
	// The system-wide freeze (FreezeSync, see capture.v) — wired by the multicore runner so the
	// module can start a new GENERATION at the one place a measurement restarts: a host
	// arm/start/reset. The module is the generation's only writer; `freeze_gen` is its copy.
	freeze     &FreezeSync = unsafe { nil }
	freeze_gen u32
	remote_due  bool
	remote_from u32 // continuation cursor into the remote window
	// The satellite's trace clock measured against ours, re-measured per dump (REQ-TRACE-011)
	// and prepended to its block by load_remote. Without it the satellite's records carry a
	// different time origin than ours and the host cannot place both cores on one timeline.
	remote_offset_us    i32  // satellite clock - our clock, signed µs
	remote_bound_us     u16  // half round-trip: the measurement's residual uncertainty
	remote_offset_known bool // false = never measured; emit nothing rather than imply 0 skew
	// local ISO-TP dump continuation: the window streams as SELF-DESCRIBING ~one-payload
	// blocks (header carries a more-flag; each block re-anchors with an epoch), so the ring
	// is no longer capped by one transfer — and the same block stream rides any future
	// transport binding (Ethernet/DoIP) unchanged.
	local_due  bool
	local_from u32
	// The manifest this image was generated with (op_ident): loom2v's hash of it and its
	// handler-row count, set once at startup by the generated runner (set_ident). Unset, op_ident
	// is answered `unsupported` — bss reads zero, so no _vinit is needed on target.
	ident          u32
	ident_handlers u16
	ident_known    bool
	// pack scratch — one dump block, and the link's transmit buffer while that block streams
	// (bound before each send: the module may be built by value, so a pointer bound at init would
	// name a dead copy). The module lives in __global on target, so this is bss; a 520 B STACK
	// local in produce() overran the 4 KB comm stack (baseline ~2.6 K) the moment a dump ran (see
	// stack-copy-boot-hang).
	scratch [dump_block]u8
}

// new_module builds a module by VALUE — host use only (a spacious stack). On target the
// module lives in __global and MUST be built in place: it carries an ISO-TP link,
// the remote import buffer, and a full-block scratch — a return-copy of all that overran
// the 4 KB comm stack at boot (stack-copy-boot-hang; TraceModule was the 'survived by luck'
// case that note warned about — the scratch field finally tipped it). Use init() on target.
pub fn new_module(rsp_id u32, record_id u32, core u8, use_isotp bool, buf TraceBuffer) TraceModule {
	mut m := TraceModule{}
	m.init(rsp_id, record_id, core, use_isotp, buf)
	return m
}

// init constructs the module IN PLACE (no module-sized stack copy) — the target path.
pub fn (mut m TraceModule) init(rsp_id u32, record_id u32, core u8, use_isotp bool, buf TraceBuffer) {
	m.link.init_defaults() // _vinit never runs on target: timeouts are set HERE
	m.rsp_id = rsp_id
	m.record_id = record_id
	m.core = core
	m.use_isotp = use_isotp
	m.buf = buf
}

// set_ident records the manifest the image was generated with, which op_ident reports.
pub fn (mut m TraceModule) set_ident(ident u32, handlers u16) {
	m.ident = ident
	m.ident_handlers = handlers
	m.ident_known = true
}

// rsp_more bounds the answers waiting behind the one produce() sends next: a host that sends one
// command per core, or a stop and a dump, without waiting for each answer.
const rsp_more = 3

// answer queues a command's response behind the unsent ones (#466). Past the bound the newest
// replaces the one queued last, so a host that polls a bus nothing can leave finds the current state.
fn (mut m TraceModule) answer(b [8]u8) {
	if !m.rsp_due {
		m.rsp = b
		m.rsp_due = true
		return
	}
	if m.more_n < rsp_more {
		m.more_n++
	}
	m.more[m.more_n - 1] = b
}

// withhold keeps only the newest unsent answer: the owner calls it while its network sleeps, so a
// wake finds one current answer and no queue of stale ones (REQ-COM-007).
pub fn (mut m TraceModule) withhold() {
	if m.more_n > 0 {
		m.rsp = m.more[m.more_n - 1]
		m.more_n = 0
	}
}

// on_cmd serves the `cmd` endpoint: apply a routed command frame to our ring via handle_cmd,
// stashing the response for the next produce() and arming the dump stream when one was granted.
pub fn (mut m TraceModule) on_cmd(f can.Frame) {
	if f.len < 8 {
		return // short frame on the wire — never decode stale bytes
	}
	mut b := [8]u8{}
	for i in 0 .. 8 {
		b[i] = f.data[i]
	}
	if b[0] == op_ident {
		// one manifest describes every core of the node, so the core mask selects nothing here:
		// the module answers for the node, and no ring is touched
		result := if m.ident_known { result_ok } else { result_unsupported }
		m.answer(ident_rsp(result, m.ident, m.ident_handlers))
		return
	}
	mut rsp, do_dump, has := handle_cmd(mut m.buf, decode_cmd(b), m.core)
	if do_dump && m.use_isotp && m.link.busy() {
		// the previous dump is still streaming — answer BUSY instead of silently dropping the
		// request (link.send would fail); the host drains/waits and retries.
		rsp[1] = result_busy
		if has {
			m.answer(rsp)
		}
		return
	}
	if has {
		m.answer(rsp)
	}
	if do_dump {
		if m.use_isotp {
			// stream the window as continuation blocks; produce() packs + sends each one as
			// the previous transfer completes (multi-block: the ring outgrows one payload)
			m.local_due = true
			m.local_from = 0
		} else {
			m.dumping = true
			m.dump_pos = 0
		}
	}
}

// on_dump_fc serves the `dump_fc` endpoint: the host's ISO-TP flow control for an in-flight dump
// — only a flow control reaches the link (isotp on_flow_control, REQ-CAN-TP-024).
pub fn (mut m TraceModule) on_dump_fc(now u64, f can.Frame) {
	m.link.on_flow_control(now, &f.data[0], int(f.len))
}

// produce fills at most ONE tx frame per call and reports whether it did — the bus owner loops
// `for ch.tx_ready() && m.produce(now, mut f) { ch.send(f) }`, so pacing/backpressure stays with
// the channel and the module never blocks or allocates. Priority: the pending command response
// first, then the dump stream (ISO-TP frames or raw records, per the bound endpoints).
pub fn (mut m TraceModule) produce(now u64, mut f can.Frame) bool {
	if m.rsp_due {
		fill(mut f, m.rsp_id, m.rsp)
		if m.more_n == 0 {
			m.rsp_due = false
			return true
		}
		m.rsp = m.more[0]
		m.more_n--
		for i in 0 .. int(m.more_n) {
			m.more[i] = m.more[i + 1]
		}
		return true
	}
	if m.use_isotp {
		m.link.tick(now) // advance the N_Bs timeout even when tx_ready gates poll out
		mut p := isotp.Pdu{}
		if m.link.poll(now, mut p) {
			// the link transmits at TX_DL 8 (its tx_dl is never set): every frame is 8 bytes
			mut b := [8]u8{}
			for i in 0 .. 8 {
				b[i] = p.data[i]
			}
			fill(mut f, m.record_id, b)
			return true
		}
		if !m.link.busy() {
			// the previous transfer completed: send the next continuation block — the local
			// window first, then the satellite's, each block its own FC-handshaked transfer
			m.link.bind_tx(&m.scratch[0], dump_block) // the block streams from where it is packed
			if m.local_due {
				n, next, more := m.buf.pack_chunk(&m.scratch[0], dump_block, m.core, m.local_from)
				m.local_from = next
				m.local_due = more
				if n > 0 {
					m.link.send(&m.scratch[0], n)
				}
			} else if m.remote_due {
				n, next, more := m.remote.pack_chunk(&m.scratch[0], dump_block, m.remote_core,
					m.remote_from)
				m.remote_from = next
				m.remote_due = more
				if n > 0 {
					m.link.send(&m.scratch[0], n)
				}
			}
		}
		return false
	}
	if m.dumping {
		if m.dump_pos >= m.buf.used() {
			m.dumping = false
			return false
		}
		fill(mut f, m.record_id, encode_record(m.buf.record_at(m.dump_pos)))
		m.dump_pos++
		return true
	}
	return false
}

fn fill(mut f can.Frame, id u32, b [8]u8) {
	f.id = id
	f.len = 8
	for i in 0 .. 8 {
		f.data[i] = b[i]
	}
}

// push feeds the module's ring — this is where the three enter/exit hook families (ISR, thread, FB)
// deliver their timestamped records. The hooks own WHEN; the module owns the ring and the bus side.
pub fn (mut m TraceModule) push(r Record) {
	m.buf.push(r)
}

// arm starts the module's own ring, the way an op_arm command would. A flight recorder that only
// begins recording once a host has connected has nothing to say about the boot it was installed to
// observe — so a generated runner arms at startup and the host's arm/stop/dump still work exactly
// as before. Separate from new_module() deliberately: constructing a module and choosing to start
// capturing are different decisions, and the target path builds the module in place long before it
// wants records.
// set_freeze wires the system-wide freeze so arm/start/reset start a new generation (multicore
// runner only; a single-core module has no peer and leaves it nil).
pub fn (mut m TraceModule) set_freeze(cell &FreezeSync) {
	unsafe {
		m.freeze = cell
	}
}

// bump starts the next freeze generation — the retirement of whatever the previous window raised.
// Called BEFORE any ring restarts. `restart_sat` posts the satellite's re-arm for the new
// generation FIRST, so a satellite that adopts it always finds its request (FreezeSync). A raise
// still in flight from the ending window then fails its compare-and-swap, and a trip in the new
// window raises against the new generation: nothing is left to check-then-clear (#273).
//
// `clock` stamps when the generation began (FreezeSync.since), read HERE, immediately before the
// stores: a stamp taken earlier (the loop's pass time) would let a dispatch starting between the
// stamp and the bump pass as new-window. Written BEFORE the word, so a hook that sees the new
// generation always finds a stamp at least this new. What remains is one clock read and two
// stores wide.
fn (mut m TraceModule) bump(restart_sat bool, clock fn () u64) {
	if m.freeze == unsafe { nil } {
		return
	}
	m.freeze_gen = (m.freeze_gen + 1) & gen_mask
	C.atomic_store_u32(voidptr(&m.freeze.since[m.freeze_gen & 1]), u32(clock()))
	if restart_sat {
		C.atomic_store_u32(voidptr(&m.freeze.rearm), m.freeze_gen)
	}
	C.atomic_store_u32(voidptr(&m.freeze.word), m.freeze_gen << 1)
}

// sat_restart_pending: a re-arm addressed the satellite and it has not adopted it yet — its ring
// still holds the window the host asked to discard, so nothing may stop or read it until it has.
fn (m TraceModule) sat_restart_pending() bool {
	if m.freeze == unsafe { nil } {
		return false
	}
	return gen_after(C.atomic_load_u32(voidptr(&m.freeze.rearm)),
		C.atomic_load_u32(voidptr(&m.freeze.ack)))
}

pub fn (mut m TraceModule) arm() {
	m.buf.start()
}

// set_remote wires the import buffer for ONE satellite core (caller-owned backing, like
// new_buffer) — the single-dump-owner rule: remote cores never touch the bus themselves.
pub fn (mut m TraceModule) set_remote(core u8, backing &Record, capacity u32) {
	m.remote = new_buffer(backing, capacity, .oneshot, 0)
	m.remote_core = core
}

// set_core_offset records the satellite's trace clock measured against ours — `offset_us` signed
// (satellite - us), `bound_us` the half round-trip that bounds the measurement error. Call it
// from the transport that just completed a request/ack exchange with the satellite, BEFORE
// load_remote: that round trip IS the measurement (REQ-TRACE-011), so the offset is fresh for
// this dump instead of a startup constant that a core restart would silently invalidate.
pub fn (mut m TraceModule) set_core_offset(offset_us i32, bound_us u16) {
	m.remote_offset_us = offset_us
	m.remote_bound_us = bound_us
	m.remote_offset_known = true
}

// clear_core_offset — call when THIS dump's measurement was rejected (wrap guard, bound
// past the wire field). Without it a PREVIOUS dump's offset stays latched and ships as if
// it were this dump's measurement — exactly the stale-correlation lie the per-dump
// re-measurement exists to prevent (codex #207).
pub fn (mut m TraceModule) clear_core_offset() {
	m.remote_offset_known = false
}

// load_remote imports the satellite's snapshot (wire-form records, oldest first) and queues
// it as the next dump block. Call after the LOCAL dump was granted; produce() sequences it.
pub fn (mut m TraceModule) load_remote(src &u8, n u32) {
	m.remote.start()
	// The offset leads the block, so it is in hand before the first record it applies to. When
	// it was never measured we emit NOTHING: a 0 offset would claim perfect correlation, which
	// is the exact false precision this record exists to remove.
	if m.remote_offset_known {
		m.remote.push(new_core_offset(m.remote_offset_us, m.remote_bound_us))
	}
	for i in 0 .. n {
		mut b := [8]u8{}
		for j in 0 .. 8 {
			b[j] = unsafe { src[i * 8 + u32(j)] }
		}
		m.remote.push(decode_record(b))
	}
	m.remote.stop()
	m.remote_due = true
	m.remote_from = 0
}

// load_snapshot imports a window captured OUTSIDE the module in the 8-byte wire form — the
// exec-hook C recorder on an RTOS target: the target glue freezes + snapshots the C ring, then
// loads it here so the protocol (status counts, the dump) serves the real window. The module
// ring ends frozen at n records, oldest first.
pub fn (mut m TraceModule) load_snapshot(src &u8, n u32) {
	m.buf.start()
	for i in 0 .. n {
		mut b := [8]u8{}
		for j in 0 .. 8 {
			b[j] = unsafe { src[i * 8 + u32(j)] }
		}
		m.buf.push(decode_record(b))
	}
	m.buf.stop()
}

// capture / state accessors --------------------------------------------------------------------

// state / rsp_pending / dumping expose the module's control state (accessors for tests + produce()).
// queue_rsp makes the module send a response frame the caller built — used by the multi-core path
// to answer for a SATELLITE core, whose state the owner's own handle_cmd knows nothing about.
// Returns false when a response is already pending, so a caller never silently overwrites one.
pub fn (mut m TraceModule) queue_rsp(b [8]u8) bool {
	if m.rsp_due {
		return false
	}
	m.rsp = b
	m.rsp_due = true
	return true
}

// trigger freezes the module's own ring the way an overrun would. The host multi-core runner uses
// it to propagate ANOTHER core's trigger onto this one, so both windows cover the same instant —
// idempotent, because TraceBuffer.trigger() is a no-op once the ring is no longer capturing.
pub fn (mut m TraceModule) trigger() {
	m.buf.trigger()
}

// froze_cause reports WHY this module's ring stopped. The multi-core runner propagates on the
// cause rather than on the state: TraceBuffer.trigger() sets freeze_trigger IMMEDIATELY, while a
// ring with pre_pct < 100 stays `capturing` until its post-trigger window fills. Waiting for
// `frozen` therefore told the other core up to a whole post-window late — long enough for it to
// have rolled the very event out of its own ring, which is exactly the incoherence the shared
// freeze exists to prevent (codex #271).
pub fn (m TraceModule) froze_cause() u8 {
	return m.buf.froze_cause()
}

pub fn (m TraceModule) state() State {
	return m.buf.state()
}

pub fn (m TraceModule) rsp_pending() bool {
	return m.rsp_due
}

// is_dumping reports whether ANY dump is still in flight — the raw record stream, an ISO-TP
// transfer, or a queued block that produce() has not started yet. A multi-core caller needs this
// before importing a satellite window: dropping a fresh window on top of a live transfer resets
// the continuation cursor under it and re-sends chunks the host already took.
// ONE predicate, one name: this was also spelled `is_streaming()` with the same four terms in a
// different order — two public names for one question, which is how a caller ends up believing
// they differ (self-review on #191).
pub fn (m TraceModule) is_dumping() bool {
	return m.dumping || m.local_due || m.remote_due || m.link.busy()
}
