module main

// e2e: build the example, run the binary, and listen on the configured peer
// endpoint (127.0.0.1:30491) — the io e2e pattern carried to the eth bus
// (proven-on-lo, docs/someip.md). Every datagram is decoded through the REAL
// rx envelope gate (comm/someip check_event) AND its payload decoded per the
// CONFIGURED derived layout (lengths, LE offsets, field relations — an
// endianness or offset regression fails here, not just pattern checks). Then
// each COM tx mode is asserted by the behavior that DISTINGUISHES it:
//   cyclic (0x8001): retransmits on PURE cadence — the 400 ms payload steps
//     land mid-cycle (300 ms), so a change-driven impostor shows an
//     off-cadence gap that every-gap-at-cadence rejects; unchanged-layout
//     resends must appear, and the E2E trailer counter steps loss-free;
//   event  (0x8002): the DEBOUNCE prover — the app steps the value every
//     100 ms against min_delay 350 ms, so the frame must coalesce: strictly
//     increasing levels, median pace at the configured delay, progressing
//     through the whole window;
//   mixed  (0x8003): heartbeats between changes (median repeat gap AT the
//     configured 300 ms, bounded both ways) AND publishes a change
//     immediately (a beat well inside the heartbeat interval).
// Timing uses dequeue timestamps, which a scheduler stall can compress —
// sub-20 ms gaps are treated as burst artifacts, and pacing claims use
// MEDIANS, so neither a stall nor an outlier flips a verdict.
// @verifies REQ-NET-013
import comm.e2e
import comm.someip
import net
import os
import time

fn C.waitpid(pid int, status &int, options int) int

// the example's endpoints, as ecu.toml configures them ([someip] port / peer), and the rogue
// talker's port beside them
const app_port = 30490
const peer_port = 30491
const rogue_port = 30492
const service = u16(0x0100)
const iface_ver = u8(1)
const id_cyclic = u16(0x8001)
const id_event = u16(0x8002)
const id_mixed = u16(0x8003)
const id_echo = u16(0x8004)
const id_wave_out = u16(0x8005)
const id_wave_in = u16(0x8012)
const id_cmd = u16(0x8010)
const id_block_in = u16(0x8013)
const id_block_out = u16(0x8006)
const id_cmd_safe = u16(0x8011)

struct Rx {
	at  time.Time
	pay []u8
}

fn le32(p []u8, o int) u32 {
	return u32(p[o]) | (u32(p[o + 1]) << 8) | (u32(p[o + 2]) << 16) | (u32(p[o + 3]) << 24)
}

fn le16(p []u8, o int) u16 {
	return u16(p[o]) | (u16(p[o + 1]) << 8)
}

// take_endpoints serialises this test's use of the example's UDP endpoints across processes.
// They are FIXED by ecu.toml and every socket on them sets SO_REUSEADDR, so a second run on the
// same host — another worktree's test — binds the same ports without error and the LATER binder
// silently takes every datagram: this run's echoes reach the other run's listener and its probes
// reach the other run's app. So each run first waits its turn on a lock, and then proves the
// ports free, so anything that does not take the lock fails here by name instead of downstream.
//
// The lock is an ABSTRACT unix socket name: scoped to the network namespace exactly as the ports
// are (a /tmp file is per mount, and a sandbox may give each session its own), owned by no file,
// and released by the kernel when the holder exits however it exits. SOCK_CLOEXEC keeps it out
// of the app, so an app orphaned by a killed run does not hold it — the port check names that
// app instead. Linux-only, as the eth host backend under test is. Close the fd to release.
fn take_endpoints() !int {
	name := 'blobly_emb-host_someip-udp-${app_port}'
	mut sa := [110]u8{} // sockaddr_un: family, then a NUL-led (abstract) path
	unsafe {
		*(&u16(&sa[0])) = u16(C.AF_UNIX) // sa_family_t, host order
	}
	for i, b in name.bytes() {
		sa[3 + i] = b
	}
	fd := C.socket(C.AF_UNIX, C.SOCK_DGRAM | C.SOCK_CLOEXEC, 0)
	if fd < 0 {
		return error('lock socket: ${os.get_error_msg(C.errno)}')
	}
	sw := time.new_stopwatch()
	for C.bind(fd, voidptr(&sa[0]), u32(3 + name.len)) != 0 {
		if sw.elapsed() > 300 * time.second { // a run holds it ~15 s
			C.close(fd)
			return error('UDP endpoints :${app_port}-${rogue_port} still taken by another run after 300 s')
		}
		time.sleep(50 * time.millisecond)
	}
	for port in [app_port, peer_port, rogue_port] {
		if !udp_port_free(port) {
			C.close(fd)
			return error('127.0.0.1:${port} is already bound by another process (an orphaned bin/app, a hand-run nc?) — it would take the datagrams meant for this run')
		}
	}
	return fd
}

// udp_port_free binds 127.0.0.1:port WITHOUT SO_REUSEADDR, which Linux refuses while any socket
// holds the port — SO_REUSEADDR shares a port only between sockets that BOTH set it.
fn udp_port_free(port int) bool {
	mut sa := [16]u8{} // sockaddr_in: family, port and address in network order
	unsafe {
		*(&u16(&sa[0])) = u16(C.AF_INET) // sa_family_t, host order
	}
	sa[2] = u8(port >> 8)
	sa[3] = u8(port)
	sa[4] = 127
	sa[7] = 1
	fd := C.socket(C.AF_INET, C.SOCK_DGRAM | C.SOCK_CLOEXEC, 0)
	if fd < 0 {
		return false
	}
	ok := C.bind(fd, voidptr(&sa[0]), u32(sa.len)) == 0
	C.close(fd)
	return ok
}

// stop_app kills the app and REAPS it, so its sockets are gone before the lock is released
// (os.Process.wait returns at once after signal_kill, leaving the exit to race the next run).
fn stop_app(mut p os.Process) {
	if p.status == .running {
		p.signal_kill()
		C.waitpid(p.pid, unsafe { nil }, 0)
	}
}

// median inter-arrival gap in ms; burst artifacts (< 20 ms: queued datagrams
// dequeued back-to-back after a stall) are excluded
fn median_gap_ms(rs []Rx) i64 {
	mut gaps := []i64{}
	for i in 1 .. rs.len {
		g := (rs[i].at - rs[i - 1].at).milliseconds()
		if g >= 20 {
			gaps << g
		}
	}
	if gaps.len == 0 {
		return 0
	}
	gaps.sort()
	return gaps[gaps.len / 2]
}

fn test_tx_modes_on_the_wire() {
	dir := os.real_path(os.dir(@FILE))
	build := os.exec(['make', '-C', dir, 'V=${@VEXE}'])
	assert build.exit_code == 0, build.output

	held := take_endpoints()!
	defer {
		C.close(held) // released LAST: after the app is reaped and the sockets closed
	}
	// the peer endpoint from the example's [someip] config — bind BEFORE the
	// app starts so the first events land in our queue
	mut c := net.listen_udp('127.0.0.1:${peer_port}')!
	c.set_read_timeout(500 * time.millisecond)
	defer {
		c.close() or {}
	}
	mut p := os.new_process(os.join_path(dir, 'bin', 'app'))
	p.run()
	defer {
		stop_app(mut p)
	}

	// collect ~3.5 s of traffic (nominal: ~35 cyclic, ~7 event, ~11+5 mixed)
	mut by_id := map[u16][]Rx{}
	mut buf := []u8{len: 2048}
	start := time.now()
	for time.since(start) < 3500 * time.millisecond {
		n, _ := c.read(mut buf) or { continue }
		if n < someip.header_len {
			continue
		}
		h, ok := someip.decode(unsafe { &buf[0] }, n)
		assert ok
		// the REAL envelope gate accepts every datagram the image emits
		assert someip.check_event(h, n, service, iface_ver) == someip.Drop.none, 'dropped: ${h}'
		by_id[h.method] << Rx{
			at:  time.now()
			pay: buf[someip.header_len..n].clone()
		}
	}

	cyc := by_id[id_cyclic] or { []Rx{} }
	evs := by_id[id_event] or { []Rx{} }
	mixed := by_id[id_mixed] or { []Rx{} }

	// ---- cyclic: layout decode + PURE cadence across the whole window ----
	// 300 ms over ~3.5 s ≈ 11; the app's payload steps every 400 ms land
	// MID-cycle, so a mixed impostor's immediate change-send would create an
	// off-cadence gap — every (non-burst) gap must sit AT the cadence
	assert cyc.len >= 8 && cyc.len <= 16, 'cyclic: ${cyc.len} datagrams (expected ~11 at 300 ms)'
	assert cyc.last().at - start > 3000 * time.millisecond, 'cyclic transmission stopped early'
	for i in 1 .. cyc.len {
		g := (cyc[i].at - cyc[i - 1].at).milliseconds()
		if g >= 20 {
			assert g >= 240, 'cyclic gap ${g} ms — an off-cadence (change-driven) send'
		}
	}
	mut cyc_repeats := 0
	for i, r in cyc {
		// the FIRST frame can legitimately ship before BenchTicks' first IOC
		// publication (separate channels, either-acquired sends) — its field
		// relations are undefined; everything from frame 1 on is strict
		if i == 0 && le32(r.pay, 1) == 0 {
			continue
		}
		// the CONFIGURED derived layout: load u8@0, ticks u32@1 LE, wraps
		// u16@5 LE, E2E trailer ctr@7/crc@8 — 9 bytes exactly
		assert r.pay.len == 9, 'cyclic payload ${r.pay.len} bytes'
		q := le32(r.pay, 1) - 0x01020304 // the all-bytes-live base
		// ticks/wraps are ONE signal (atomic snapshot); BenchLoad rides a
		// separate IOC channel and may legitimately pair with a NEIGHBOR q at
		// a transition — so its relation tolerates ±1 quantum, which still
		// fails a packer that drops or misplaces the byte (stuck 0 dies once
		// q passes 1)
		lo := r.pay[0]
		assert lo == u8(q % 100) || lo == u8((q + 1) % 100) || (q > 0 && lo == u8((q - 1) % 100)), 'cyclic load ${lo} vs q ${q}'
		// wraps = q + 1000: nonzero in both bytes, so a codec that drops the
		// field or misplaces its offset/endianness fails on live values
		assert le16(r.pay, 5) == u16(q + 1000), 'cyclic field relation (wraps)'
		if i > 0 {
			// the app holds the layout for 4 cycles: cyclic MUST resend it
			// unchanged (the signal bytes repeat; only the trailer moves)
			if r.pay[..7] == cyc[i - 1].pay[..7] {
				cyc_repeats++
			}
			// and the E2E counter steps loss-free on lo
			assert r.pay[7] == (cyc[i - 1].pay[7] + 1) % 15, 'cyclic E2E counter skipped' // Profile 1: 0..14, the top bits 0
		}
	}
	assert cyc_repeats >= 2, 'cyclic: only ${cyc_repeats} unchanged-layout resends — cadence is not time-driven'
	cyc_pace := median_gap_ms(cyc)
	assert cyc_pace >= 240 && cyc_pace <= 400, 'cyclic median pace ${cyc_pace} ms (configured 300)'

	// ---- event: debounce + change-driven silence ----
	// the source alternates 1.2 s stepping / 1.2 s holding: coalesced sends
	// at the 350 ms debounce during stepping, SILENCE during holds
	assert evs.len >= 4 && evs.len <= 12, 'event: ${evs.len} datagrams (expected ~6 debounced)'

	assert evs.last().at - start > 2200 * time.millisecond, 'event publication stopped early'
	mut ev_hold_gap := false
	for i, r in evs {
		assert r.pay.len == 1, 'event payload ${r.pay.len} bytes'
		if i > 0 {
			// change-driven: strictly increasing — a cyclic impostor RESENDS
			// during the source's hold phases and fails right here
			assert r.pay[0] > evs[i - 1].pay[0], 'event level did not increase (${evs[i - 1].pay[0]} -> ${r.pay[0]})'
			if (r.at - evs[i - 1].at).milliseconds() >= 600 {
				ev_hold_gap = true
			}
		}
	}
	ev_pace := median_gap_ms(evs)
	assert ev_pace >= 300 && ev_pace <= 700, 'event median pace ${ev_pace} ms (configured 350 ms debounce)'

	assert ev_hold_gap, 'event: no silence over the source hold phase — sends are not change-driven'
	assert evs.last().pay[0] >= 12, 'event level ${evs.last().pay[0]} — publication did not track the source through the window'

	// ---- mixed: heartbeat repeats AND immediate-on-change ----
	// count band: ~11 heartbeats + ~5 changes; a duplicate-burst sender blows
	// the cap even though its sub-20 ms gaps dodge the pacing stats
	assert mixed.len >= 8 && mixed.len <= 26, 'mixed: ${mixed.len} datagrams'

	mut repeats := 0
	mut repeat_gaps := []i64{}
	mut last_repeat_at := start
	mut fast_changes := 0
	mut last_fast_at := start
	for i, r in mixed {
		assert r.pay.len == 2, 'mixed payload ${r.pay.len} bytes'
		if i > 0 {
			prev := mixed[i - 1]
			if le16(r.pay, 0) == le16(prev.pay, 0) {
				repeats++
				last_repeat_at = r.at
				// same burst floor as median_gap_ms: stall-compressed dequeue
				// gaps must not drag the heartbeat median down
				g0 := (r.at - prev.at).milliseconds()
				if g0 >= 20 {
					repeat_gaps << g0
				}
			} else {
				// monotonic, usually +1 — but a stalled bridge legitimately
				// skips setpoints (IOC keeps only the latest), so no exact
				// step assert. Values sit at 1000+n: BOTH bytes are live, so
				// a byte-swapped packer decodes wildly out of range
				assert le16(r.pay, 0) > le16(prev.pay, 0), 'mixed setpoint went backwards'
				assert le16(r.pay, 0) >= 1000 && le16(r.pay, 0) < 1100, 'mixed setpoint ${le16(r.pay, 0)} out of range — layout/endianness'
				// an off-cycle change must be published BEFORE the next
				// heartbeat; the 20 ms floor rejects stall-compressed bursts
				g := (r.at - prev.at).milliseconds()
				if g >= 20 && g < 220 {
					fast_changes++
					last_fast_at = r.at
				}
			}
		}
	}
	assert repeats >= 2, 'mixed: no heartbeat repeats observed (${repeats})'
	// the heartbeat is paced AT the configured 300 ms — bounded BOTH ways
	// (median: robust to stall-compressed and stall-inflated outliers)
	repeat_gaps.sort()
	hb := repeat_gaps[repeat_gaps.len / 2]
	assert hb >= 240 && hb <= 480, 'mixed: heartbeat median gap ${hb} ms (configured 300)'
	// and the heartbeat PERSISTS — a sender that stops repeating after a good
	// start (keeping only change-driven sends) fails this window bound
	assert last_repeat_at - start > 3000 * time.millisecond, 'mixed: heartbeats stopped early'

	// immediate-on-change works REPEATEDLY and into the window's second half —
	// a sender that degrades to cyclic-only after one good change fails
	assert fast_changes >= 2, 'mixed: only ${fast_changes} immediate change-sends'
	assert last_fast_at - start > 1800 * time.millisecond, 'mixed: immediate change-sends stopped early'
}

// cmd_datagram builds a BenchCmd notification carrying one level byte —
// through the REAL tx codec, so the probe cannot drift from the wire format.
fn cmd_datagram(level u8) []u8 {
	h := someip.notification(service, id_cmd, iface_ver, 1)
	mut d := []u8{len: someip.header_len + 1}
	someip.encode(h, unsafe { &d[0] })
	d[someip.header_len] = level
	return d
}

// with_session is an event as a sender with session handling writes it.
fn with_session(event []u8, session u16) []u8 {
	mut d := event.clone()
	d[10] = u8(session >> 8)
	d[11] = u8(session)
	return d
}

// drain_echoes collects every BenchEcho level arriving on the peer socket
// within the window (the app's other event frames stream interleaved and are
// skipped by id).
fn drain_echoes(mut c net.UdpConn, window time.Duration) []u8 {
	mut out := []u8{}
	mut buf := []u8{len: 2048}
	start := time.now()
	for time.since(start) < window {
		n, _ := c.read(mut buf) or { continue }
		if n < someip.header_len {
			continue
		}
		h, ok := someip.decode(unsafe { &buf[0] }, n)
		if !ok || h.method != id_echo {
			continue
		}
		assert n - someip.header_len == 1, 'echo payload ${n - someip.header_len} bytes'
		out << buf[someip.header_len]
	}
	return out
}

// rx direction: the app's comm thread must accept exactly the datagrams the
// design admits — the configured peer endpoint (source filter, REQ-NET-017),
// a valid notification envelope (gate, REQ-NET-015), a routed event id with
// the exact payload length — and prove acceptance end to end by the app
// echoing the received level back on the wire. Every refusal is a silent
// counted drop: the app must keep serving good frames through a malformed
// flood, never faulting.
// @verifies REQ-NET-015 REQ-NET-017
fn test_rx_gate_filter_router() {
	dir := os.real_path(os.dir(@FILE))
	build := os.exec(['make', '-C', dir, 'V=${@VEXE}'])
	assert build.exit_code == 0, build.output

	held := take_endpoints()!
	defer {
		C.close(held) // released LAST: after the app is reaped and the sockets closed
	}
	// the configured peer endpoint — the ONE legal talker
	mut c := net.listen_udp('127.0.0.1:${peer_port}')!
	c.set_read_timeout(100 * time.millisecond)
	defer {
		c.close() or {}
	}
	// a rogue source: same host, different port — must be filtered
	mut rogue := net.listen_udp('127.0.0.1:${rogue_port}')!
	defer {
		rogue.close() or {}
	}
	app_addr := net.resolve_addrs('127.0.0.1:${app_port}', .ip, .udp)![0]
	mut p := os.new_process(os.join_path(dir, 'bin', 'app'))
	// capture stderr: the rate-limited drop notice is the counter's observable
	// face — REQ-NET-015/017 require refusals COUNTED, not just not-echoed
	p.set_redirect_stdio()
	p.run()
	defer {
		stop_app(mut p)
	}
	time.sleep(500 * time.millisecond) // let the comm thread bind + settle

	// ---- round-trip: a good frame from the good source echoes back ----
	c.write_to(app_addr, cmd_datagram(42))!
	mut echoes := drain_echoes(mut c, 2000 * time.millisecond)
	assert 42 in echoes, 'no echo of level 42 — the rx chain (filter/gate/route/unpack/publish) is broken'

	// ---- source filter: the same valid frame from a rogue port is dropped ----
	rogue.write_to(app_addr, cmd_datagram(77))!
	echoes = drain_echoes(mut c, 1000 * time.millisecond)
	assert 77 !in echoes, 'level 77 echoed — a non-peer source got through the filter (REQ-NET-017)'

	// ---- a sender that counts its events in the Session ID (vsomeip's default) ----
	c.write_to(app_addr, with_session(cmd_datagram(43), 1))!
	echoes = drain_echoes(mut c, 1000 * time.millisecond)
	assert 43 in echoes, 'an event with a session number was refused (REQ-NET-015)'

	// ---- several events in one datagram, each routed by its own header ----
	// both rx events, the first of odd length so the second is unaligned: the echo is their sum
	mut prot := e2e.TxState{}
	mut packed := with_session(cmd_datagram(20), 2)
	packed << with_session(safe_cmd_datagram(mut prot, 6), 1)
	c.write_to(app_addr, packed)!
	echoes = drain_echoes(mut c, 1000 * time.millisecond)
	assert 26 in echoes, 'two events in one datagram were not both taken (REQ-NET-015): ${echoes}'
	// a pass is bounded in datagrams (16), not in messages: the last of 40 arrives too
	packed = []u8{}
	for i in 0 .. 40 {
		packed << cmd_datagram(if i == 39 { u8(44) } else { u8(1) })
	}
	c.write_to(app_addr, packed)!
	echoes = drain_echoes(mut c, 1000 * time.millisecond)
	assert 44 in echoes, 'the end of a long packed datagram was lost: ${echoes}'
	// what follows a whole event and is not one is refused without it; an unrouted event is
	// passed over
	packed = cmd_datagram(45)
	packed << [u8(1), 2, 3]
	c.write_to(app_addr, packed)!
	echoes = drain_echoes(mut c, 1000 * time.millisecond)
	assert 45 in echoes, 'an event was lost to the bytes after it: ${echoes}'
	packed = cmd_datagram(9)
	packed[3] = 0x99 // an event id the config does not route
	packed << cmd_datagram(46)
	c.write_to(app_addr, packed)!
	echoes = drain_echoes(mut c, 1000 * time.millisecond)
	assert 46 in echoes && 9 !in echoes, 'an event was lost to the unrouted one before it: ${echoes}'
	// the longest datagram is read to its last message, a longer one not at all
	filler_len := someip.max_datagram - cmd_datagram(0).len
	packed = []u8{len: filler_len}
	someip.encode(someip.notification(service, u16(0x8099), iface_ver, filler_len - someip.header_len),
		unsafe { &packed[0] })
	packed << cmd_datagram(48)
	assert packed.len == someip.max_datagram
	c.write_to(app_addr, packed)!
	echoes = drain_echoes(mut c, 1000 * time.millisecond)
	assert 48 in echoes, 'the last event of a full datagram was lost: ${echoes}'
	mut over := cmd_datagram(47)
	over << []u8{len: someip.max_datagram + 1 - over.len}
	c.write_to(app_addr, over)!
	echoes = drain_echoes(mut c, 500 * time.millisecond)
	assert 47 !in echoes, 'a datagram past the buffer was read (REQ-NET-015)'

	// ---- envelope gate + router: a malformed flood, then a good frame ----
	// each refused for a different reason; the app must neither fault nor
	// wedge, and must still serve the good frame that follows
	c.write_to(app_addr, [u8(1), 2, 3])! // short: no header
	c.write_to(app_addr, []u8{len: 1, init: 0}[..0])! // zero-length: a REAL datagram, counted not idle
	mut d := cmd_datagram(9)
	d[12] = 2 // wrong protocol version
	c.write_to(app_addr, d)!
	d = cmd_datagram(9)
	d[0] = 0x99 // foreign service id
	c.write_to(app_addr, d)!
	d = cmd_datagram(9)
	d[13] = 9 // interface version mismatch
	c.write_to(app_addr, d)!
	d = cmd_datagram(9)
	d[2] &= 0x7F // event bit cleared: not an event id
	c.write_to(app_addr, d)!
	d = cmd_datagram(9)
	d[7] = 0x30 // Length inconsistent with the datagram
	c.write_to(app_addr, d)!
	d = cmd_datagram(9)
	d << u8(0)
	d << u8(0)
	d[7] += 2 // consistent envelope, wrong payload length for the route
	c.write_to(app_addr, d)!
	h := someip.notification(service, u16(0x8099), iface_ver, 1) // unrouted id
	d = []u8{len: someip.header_len + 1}
	someip.encode(h, unsafe { &d[0] })
	c.write_to(app_addr, d)!
	c.write_to(app_addr, cmd_datagram(55))! // and the good one after the storm
	echoes = drain_echoes(mut c, 2000 * time.millisecond)
	assert 9 !in echoes, 'a malformed frame was decoded and echoed (REQ-NET-015)'
	assert 55 in echoes, 'no echo after the malformed flood — a bad frame faulted the rx path'

	// ---- E2E-protected rx (BenchCmdSafe): checked BEFORE unpack ----
	// the echo sums both rx levels; the plain level rests at 55 here, so the
	// protected legs live in a disjoint range (echo = 55 + safe level)
	// a properly protected frame is accepted end to end
	c.write_to(app_addr, safe_cmd_datagram(mut prot, 100))!
	echoes = drain_echoes(mut c, 2000 * time.millisecond)
	assert 155 in echoes, 'no echo of the protected level — the E2E-checked rx path is broken'
	// a tampered payload (CRC no longer matches) is a counted drop, and the
	// good frame after it still lands (the rx state survives a bad frame)
	mut bad := safe_cmd_datagram(mut prot, 7)
	bad[someip.header_len] = 9 // flip the level AFTER protect: CRC now lies
	c.write_to(app_addr, bad)!
	c.write_to(app_addr, safe_cmd_datagram(mut prot, 110))!
	echoes = drain_echoes(mut c, 2000 * time.millisecond)
	assert 62 !in echoes && 64 !in echoes, 'a tampered protected frame was decoded (E2E rx check dead)'
	assert 165 in echoes, 'no echo after the tampered frame — a bad trailer wedged the protected path'
	// and with the sender silent, E2E's own 500 ms timeout withdraws the protected level
	// (REQ-E2E-002 on the SOME/IP path): the echo falls back to the plain 55 after the 165
	i165 := echoes.index(165)
	assert echoes[i165..].contains(55), 'the protected level outlived its sender — no E2E timeout on the eth rx path'

	// the refusals must have been COUNTED, not merely not-echoed: the drop
	// counter's observable face is the rate-limited stderr notice, printed
	// only when the count advances — silence here means the counter is dead
	stop_app(mut p)
	errout := p.stderr_slurp()
	assert errout.contains('someip: rx drops counted'), 'no drop notice on stderr — refusals were not counted (REQ-NET-015/017)'
}

// safe_cmd_datagram builds a BenchCmdSafe notification: one level byte behind
// the configured E2E trailer (data_id 0x22, ctr@1, crc@2) — protected through
// the REAL comm/e2e, so the probe stamps exactly what the bridge checks.
fn safe_cmd_datagram(mut tx e2e.TxState, level u8) []u8 {
	h := someip.notification(service, id_cmd_safe, iface_ver, 3)
	mut d := []u8{len: someip.header_len + 3}
	someip.encode(h, unsafe { &d[0] })
	d[someip.header_len] = level
	tx.protect(unsafe { &d[someip.header_len] }, 3, 0x22, 2, 1)
	return d
}

// wave is a 1,400-byte event whose every byte differs from the one before it: [4]bool, then [349]f32
// whose bit patterns count up (integers below 2^23 as floats would leave bytes at zero).
fn wave(seed u32) []u8 {
	mut d := []u8{len: someip.header_len + someip.max_event}
	someip.encode(someip.notification(service, id_wave_in, iface_ver, someip.max_event), unsafe { &d[0] })
	for i in 0 .. 4 {
		d[someip.header_len + i] = u8((seed >> i) & 1)
	}
	for i in 0 .. 349 {
		bits := u32(0x3F800000) + seed * 0x010101 + u32(i) * 0x000301 // finite, and live in all four bytes
		at := someip.header_len + 4 + 4 * i
		for k in 0 .. 4 {
			d[at + k] = u8(bits >> (8 * k))
		}
	}
	return d
}

// An event of one whole Ethernet packet, arrays of floats and of bools in it, received, handed to an FB
// and sent back: byte for byte the same, and on a change only.
// @verifies REQ-NET-023
fn test_the_largest_event_goes_round_unchanged() {
	dir := os.real_path(os.dir(@FILE))
	build := os.exec(['make', '-C', dir, 'V=${@VEXE}'])
	assert build.exit_code == 0, build.output
	held := take_endpoints()!
	defer {
		C.close(held)
	}
	mut c := net.listen_udp('127.0.0.1:${peer_port}')!
	c.set_read_timeout(100 * time.millisecond)
	defer {
		c.close() or {}
	}
	app_addr := net.resolve_addrs('127.0.0.1:${app_port}', .ip, .udp)![0]
	mut p := os.new_process(os.join_path(dir, 'bin', 'app'))
	p.run()
	defer {
		stop_app(mut p)
	}
	time.sleep(500 * time.millisecond)
	mut buf := []u8{len: 2048}
	mut telems := 0
	for seed in [u32(5), 10] {
		sent := wave(seed)
		c.write_to(app_addr, sent)!
		mut back := [][]u8{}
		start := time.now()
		for time.since(start) < 1500 * time.millisecond {
			n, _ := c.read(mut buf) or { continue }
			h, ok := someip.decode(unsafe { &buf[0] }, n)
			if ok && h.method == id_wave_out {
				back << buf[someip.header_len..n].clone()
			}
			if ok && h.method == id_cyclic {
				// both are built in one buffer, and nothing of the large one stays in the small one
				ctr := buf[someip.header_len + 7]
				assert ctr < 15, 'the E2E counter byte carries another event: 0x${ctr:x}'
				telems++
			}
		}
		fresh := back.filter(it.len > 4 && it[4..].any(it != 0)) // before the first, zeros
		assert fresh.len == 1, 'seed ${seed}: ${fresh.len} events back, expected one per change'
		assert fresh[0] == sent[someip.header_len..], 'seed ${seed}: the event came back changed'
	}
	assert telems >= 4, 'BenchTelem every 300 ms: heard ${telems}'
	// one byte more is no event of this layout: refused, not cut
	mut long := wave(3)
	long << u8(1)
	someip.encode(someip.notification(service, id_wave_in, iface_ver, someip.max_event + 1), unsafe { &long[0] })
	c.write_to(app_addr, long)!
	start := time.now()
	for time.since(start) < 500 * time.millisecond {
		n, _ := c.read(mut buf) or { continue }
		h, ok := someip.decode(unsafe { &buf[0] }, n)
		assert !ok || h.method != id_wave_out, 'an event past its length was taken'
	}
}

fn block_datagram(block []u8) []u8 {
	mut d := []u8{len: someip.header_len + block.len}
	someip.encode(someip.notification(service, id_block_in, iface_ver, block.len), unsafe { &d[0] })
	for i, b in block {
		d[someip.header_len + i] = b
	}
	return d
}

// blocks_back collects the BenchBlockOut payloads until `want` of them have come or the window is over.
fn blocks_back(mut c net.UdpConn, want int, window time.Duration) [][]u8 {
	mut out := [][]u8{}
	mut buf := []u8{len: 2048}
	start := time.now()
	for out.len < want && time.since(start) < window {
		n, _ := c.read(mut buf) or { continue }
		h, ok := someip.decode(unsafe { &buf[0] }, n)
		if ok && h.method == id_block_out {
			out << buf[someip.header_len..n].clone()
		}
	}
	return out
}

// Blocks from a pool: what arrives is handed to a service in a buffer and sent back from another one,
// each as long as it is; and more blocks than the pool holds go out in order, none missing.
// @verifies REQ-NET-024
fn test_blocks_go_through_the_pools_unchanged() {
	dir := os.real_path(os.dir(@FILE))
	build := os.exec(['make', '-C', dir, 'V=${@VEXE}'])
	assert build.exit_code == 0, build.output
	held := take_endpoints()!
	defer {
		C.close(held)
	}
	mut c := net.listen_udp('127.0.0.1:${peer_port}')!
	c.set_read_timeout(100 * time.millisecond)
	defer {
		c.close() or {}
	}
	app_addr := net.resolve_addrs('127.0.0.1:${app_port}', .ip, .udp)![0]
	mut p := os.new_process(os.join_path(dir, 'bin', 'app'))
	p.run()
	defer {
		stop_app(mut p)
	}
	time.sleep(500 * time.millisecond)
	for size in [someip.max_event, 1, 0, 200, someip.max_event] {
		block := []u8{len: size, init: u8(index * 7 + size)}
		c.write_to(app_addr, block_datagram(block))!
		back := blocks_back(mut c, 1, 2 * time.second)
		assert back.len == 1, 'a block of ${size} bytes did not come back'
		assert back[0] == block, 'a block of ${size} bytes came back changed (${back[0].len} bytes)'
	}
	// as many at once as the pool has buffers
	for i in 0 .. 8 {
		c.write_to(app_addr, block_datagram([u8(i), 1, 2]))!
	}
	burst := blocks_back(mut c, 8, 2 * time.second)
	assert burst == [][]u8{len: 8, init: [u8(index), 1, 2]}, 'a burst of 8: ${burst}'
	// 60 blocks through a pool of 4: the service waits for buffers, and none is lost
	c.write_to(app_addr, block_datagram([u8(0xA5), 60]))!
	many := blocks_back(mut c, 60, 5 * time.second)
	assert many == [][]u8{len: 60, init: [u8(index)]}, 'blocks asked for: ${many}'
	// an empty block that ends a datagram of the longest length: its payload begins past the buffer
	mut full := block_datagram([]u8{len: someip.max_event, init: u8(3)})
	full << block_datagram([]u8{len: someip.max_datagram - full.len - 2 * someip.header_len, init: u8(4)})
	full << block_datagram([]u8{})
	assert full.len == someip.max_datagram
	c.write_to(app_addr, full)!
	packed := blocks_back(mut c, 3, 2 * time.second)
	assert packed.map(it.len) == [someip.max_event, 24, 0], 'three blocks in one datagram: ${packed.map(it.len)}'
	// a payload past an event's limit is refused, although the buffer would hold it
	long := []u8{len: someip.max_event + 1}
	c.write_to(app_addr, block_datagram(long))!
	assert blocks_back(mut c, 1, 300 * time.millisecond).len == 0, 'a block past ${someip.max_event} bytes was taken'
	c.write_to(app_addr, block_datagram([u8(9)]))!
	assert blocks_back(mut c, 1, 2 * time.second) == [[u8(9)]], 'the block after a refused one was lost'
}
