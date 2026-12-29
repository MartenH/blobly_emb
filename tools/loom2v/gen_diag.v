module main

import toml
import boot
import boot.bufs
import comm.fault
import comm.uds
import comm.udsauth
import tools.doipcfg

// The diagnostic server's wiring (comm/diag.Connection). What the server does in a pass is the
// module's; what is emitted here is only how an owner configures it and where it calls it — the
// host bus bridge (gen_com.v) and the ThreadX comm thread (below). Both configure it through
// conn_init_lines, so the service table, and what this build performs, is one answer for both.

// UdsCfg is [uds]: the node's ONE ISO 14229 server, whichever transport carries a request to it
// ([isotp] on CAN, and [doip] on a ThreadX target).
struct UdsCfg {
mut:
	on    bool // [uds] declared
	s3_ms int  // 0 = the server's default (5 s)
	// 0x27: failed keys before the lockout, and the lockout delay (0 = the server's defaults)
	security_attempts int
	security_delay_ms int
	// the 0x27 key on a target: 'reference' = blobly_net's public bench key, opted into by name;
	// '' = the OEM's diag_sa_key_ok, which the node's glue must supply (no default is linked)
	security_key string
	// a node-internal signal the comm thread writes and FBs read: how many passes the server has
	// been engaged (a non-default session open or an answer owed), counted from start (wrapping)
	engaged string
	// a node-internal signal FBs of one owner thread write and the comm thread reads: while its value
	// is 0 the vehicle's power mode does not allow diagnostics that change the node, so DoIP's
	// diagnostic power mode answers "not ready" and the programming handoff is refused (0x22)
	ready string
	// how a level is unlocked: 'seed_key' (0x27, the default) or 'authentication' (0x29)
	access string
	// access = 'authentication': per level, the tester's Ed25519 public key (32 bytes), and whether
	// the file named it "reference" (the dev tester key — a bench key, REQ-NET-012)
	auth_keys map[int][]u8
	auth_ref  map[int]bool
	// some auth_keys entry names the dev tester key (doipcfg.auth_reference, syscheck's reading too)
	auth_bench bool
	// `services` declared: the server answers exactly `services`. Absent = the default table —
	// every service this build performs (diag_unbuilt), in its default sessions.
	table    bool
	services []SvcCfg
	// the "0x10 02" row: the programming handoff's own gate ([boot]) — kept apart from `services`,
	// which it neither lists nor counts: it narrows the 0x10 row, it is not a service of its own
	handoff_row      bool
	handoff_sessions u8 // uds.in_* mask; 0 = uds.default_handoff_sessions
	handoff_security u8
}

// auth: the node unlocks by Authentication (0x29) rather than SecurityAccess (0x27)
fn (u UdsCfg) auth() bool {
	return u.access == 'authentication'
}

// auth_reference: an auth key names the dev tester key (a bench key over the network, REQ-NET-012)
fn (u UdsCfg) auth_reference() bool {
	return u.auth_bench
}

// BootCfg is [boot]: the node runs behind the bootloader (docs/bootloader.md), so its server's
// 0x10 02 hands the ECU over — the boot request cell written, then the reset — instead of refusing,
// and its bootloader is built from this node's config (gen/boot_gen.h, boot/boot.mk).
struct BootCfg {
mut:
	on bool
	// the two trust anchors the bootloader verifies with (examples/keys/README.md): the PUBLIC
	// halves, 32 bytes each — the image-signing (release) key and the 0x29 session (tester) key
	image_key   []u8
	session_key []u8
}


fn parse_boot(doc toml.Doc) BootCfg {
	bv := doc.value_opt('boot') or { return BootCfg{} }
	if bv !is map[string]toml.Any {
		panic('loom2v: `boot` must be the [boot] table — its presence is the declaration')
	}
	bm := bv.as_map()
	for k, _ in bm {
		if k !in ['image_key', 'session_key'] {
			panic('loom2v: [boot] has "${k}" — [boot] takes `image_key` and `session_key`')
		}
	}
	c := BootCfg{
		on:          true
		image_key:   boot_key(bm, 'image_key')
		session_key: boot_key(bm, 'session_key')
	}
	// two anchors with two custodies (examples/keys/README.md): one key for both means the tester's
	// key signs firmware — leak the field key and you have forged images
	if c.image_key == c.session_key {
		panic('loom2v: [boot] image_key and session_key are the same key — the release (image) key and the tester (0x29) key must differ')
	}
	return c
}

// boot_key: a [boot] public key — 64 hex characters, required: a bootloader baked with no key, or
// with one nobody named, is not one this generator writes (the dev keys are named, by value)
fn boot_key(bm map[string]toml.Any, key string) []u8 {
	h := (bm[key] or {
		panic('loom2v: [boot] needs `${key}` — the PUBLIC key (64 hex characters) the bootloader verifies with (examples/keys/README.md)')
	}).string()
	out := hex_key(h) or { panic('loom2v: [boot] ${key} ${err}') }
	// boot.Prog reads an all-zero key as "no check" (unsigned images, no 0x29): never generated
	if out.all(it == 0) {
		panic('loom2v: [boot] ${key} is all zeros — the bootloader would take that as "no check" (boot.Prog); name the real public key')
	}
	why := doipcfg.key_refusal(fix_key(out))
	if why != '' {
		panic('loom2v: [boot] ${key} ${why}')
	}
	return out
}

// hex_key: an Ed25519 public key written as 64 hex characters — the one rule [boot]'s keys and
// [uds] auth_keys share (doipcfg.key_bytes, the bench-key comparison's decoding too)
fn hex_key(text string) ![]u8 {
	k := doipcfg.key_bytes(text) or {
		return error('must be 64 hex characters (a 32-byte Ed25519 public key), got "${text.trim_space().to_lower()}"')
	}
	return k[..].clone()
}

fn fix_key(key []u8) [32]u8 {
	mut fixed := [32]u8{}
	for i in 0 .. 32 {
		fixed[i] = key[i]
	}
	return fixed
}

// parse_auth_keys: [uds] auth_keys — level ("1".."8") -> "reference" or 64 hex (the dev tester key's
// own hex is the bench key too: doipcfg.names_bench_key); a key all zeros, not a curve point or of
// small order is refused (doipcfg.key_refusal). Which levels need one is validate_uds's.
fn parse_auth_keys(v toml.Any) (map[int][]u8, map[int]bool) {
	if v !is map[string]toml.Any {
		panic('loom2v: [uds] auth_keys must be a table, level = "<key>" (e.g. auth_keys = { "1" = "reference" })')
	}
	mut keys := map[int][]u8{}
	mut refs := map[int]bool{}
	for lk, kv in v.as_map() {
		level := if lk.len == 1 && lk[0] >= `1` && lk[0] <= `0` + u8(uds.max_security_level) {
			int(lk[0] - `0`)
		} else {
			0
		}
		if level == 0 {
			panic('loom2v: [uds] auth_keys "${lk}" is not a security level — write "1".."${uds.max_security_level}"')
		}
		if kv !is string {
			panic('loom2v: [uds] auth_keys "${lk}" must be a string: "reference" or 64 hex characters')
		}
		text := kv.string()
		if doipcfg.names_bench_key(kv) {
			keys[level] = udsauth.reference_key[..].clone()
			refs[level] = true
			continue
		}
		key := hex_key(text) or { panic('loom2v: [uds] auth_keys "${lk}" ${err}, or "reference"') }
		if key.all(it == 0) {
			panic('loom2v: [uds] auth_keys "${lk}" is all zeros — it verifies nothing; name the tester\'s public key')
		}
		why := doipcfg.key_refusal(fix_key(key))
		if why != '' {
			panic('loom2v: [uds] auth_keys "${lk}" ${why}')
		}
		keys[level] = key
		refs[level] = false
	}
	return keys, refs
}

// boot_gen_h: gen/boot_gen.h — what the node's bootloader (boot/target/main.v, through
// boards/common/boot_glue.c) serves on: the [isotp] connection's ids and flow control on the comm
// thread's FDCAN, opened in the bus's frame format, and the [boot] keys. The application and its
// bootloader read the SAME config, so a tester addresses them identically.
fn boot_gen_h(m Model, can_idx string, fd bool) []string {
	c := m.isotp_conns[0]
	hexes := fn (k []u8) string {
		return '{' + k.map('0x${it.hex()}').join(', ') + '}'
	}
	mut g := [
		'/* generated by loom2v from ecu.toml [boot] + [isotp] — do not edit (docs/bootloader.md) */',
		'#ifndef BLOBLY_BOOT_GEN_H',
		'#define BLOBLY_BOOT_GEN_H',
		'#define BOOT_CAN_IDX ${can_idx} /* the [isotp] bus "${c.bus}": the comm thread\'s FDCAN */',
		'#define BOOT_CAN_FD ${if fd { 1 } else { 0 }} /* its frame format, as the application opens it */',
		'#define BOOT_RX_ID 0x${c.rx_id.hex()}u',
		'#define BOOT_TX_ID 0x${c.tx_id.hex()}u',
		'#define BOOT_EXT ${int(c.ext)} /* [isotp] ext or normal_fixed: BOOT_RX_ID / BOOT_TX_ID are 29-bit */',
		'#define BOOT_BS ${c.bs}u',
		'#define BOOT_STMIN ${c.stmin}u',
		'#define BOOT_TX_DL ${c.tx_dl}u /* [isotp] tx_dl: the frame length it answers with (above 8 only with BOOT_CAN_FD) */',
		// the node's maximum message length and the one block every message buffer is carved from
		// (boot.bufs: the image lays it out by the same function) — REQ-BOOT-020
		'#define BOOT_MAX_MESSAGE ${c.max_message}u /* [isotp] max_message: the TransferData block follows it */',
		'#define BOOT_BUF_LEN ${bufs.layout(c.max_message, m.doip.on).total}u /* boot.bufs layout */',
		'#define BOOT_IMAGE_KEY ${hexes(m.boot.image_key)}',
		'#define BOOT_SESSION_KEY ${hexes(m.boot.session_key)}',
	]
	g << boot_gen_doip(m)
	g << '#endif'
	return g
}

// doip_link_allowance_ms: PHY auto-negotiation (1.5..3 s on the boards' LAN8742) and the NetX
// bring-up before the first announcement, with margin
const doip_link_allowance_ms = 5000

// doip_net_wait_ms: the longest a handed-off session waits for the boot's DoIP listener
// (boot.Prog.net_wait_us): the link allowance plus every announcement interval of the policy
fn doip_net_wait_ms(count i64, interval_ms i64) i64 {
	return doip_link_allowance_ms + count * interval_ms
}

// boot_gen_doip: a [doip] node's bootloader serves DoIP too (boot/target serve_d_boot_doip.v,
// boards/common/boot_net.c) — as the SAME entity the application is: its address, logical
// address, VIN (DID 0xF190), routing-activation policy, timers and announcements, so a tester
// reconnects to its bootloader exactly as it connected to it.
fn boot_gen_doip(m Model) []string {
	if !m.doip.on {
		return []string{}
	}
	d := m.doip
	p := d.policy
	list := fn (v []i64) string {
		return if v.len == 0 { '{0}' } else { '{' + v.map('0x${it.hex()}').join(', ') + '}' }
	}
	testers := if p.has_testers { p.testers } else { []i64{} }
	types := if p.has_types { p.types } else { []i64{} }
	return [
		'/* [doip]: the bootloader is the application\'s DoIP entity too */',
		'#define BOOT_DOIP 1',
		'#define BOOT_DOIP_ADDR "${d.address}"',
		'#define BOOT_DOIP_LOGICAL 0x${d.logical.hex()}u',
		'#define BOOT_DOIP_FUNCTIONAL 0x${d.functional.hex()}u /* 0 = comm/doip\'s default */',
		'#define BOOT_DOIP_VIN {' + doip_vin(m).bytes().map('0x${it.hex()}').join(', ') + '} /* DID 0xF190 */',
		'#define BOOT_DOIP_N_TESTERS ${testers.len} /* 0 = any tester address */',
		'#define BOOT_DOIP_TESTERS ${list(testers)}',
		'#define BOOT_DOIP_N_ACT_TYPES ${types.len} /* 0 = activation type 0x00 only */',
		'#define BOOT_DOIP_ACT_TYPES ${list(types)}',
		'#define BOOT_DOIP_INITIAL_MS ${p.int_of('initial_inactivity_ms')}u',
		'#define BOOT_DOIP_GENERAL_MS ${p.int_of('general_inactivity_ms')}u',
		'#define BOOT_DOIP_ANNOUNCE_COUNT ${p.int_of('announce_count')}',
		'#define BOOT_DOIP_ANNOUNCE_MS ${p.int_of('announce_interval_ms')}',
		'/* how long a session handed off over DoIP waits for the network: the link start-up allowance',
		' * plus the whole announcement sequence, which goes out before the listener opens */',
		'#define BOOT_DOIP_NET_WAIT_MS ${doip_net_wait_ms(p.int_of('announce_count'), p.int_of('announce_interval_ms'))}u',
	]
}

// handoff_did: the DID a [boot] node answers with its running image's sw_version (the image
// header's, tools/mkimage), so a tester can tell which image the bootloader started
// (systemSupplierECUSoftwareVersionNumber).
const handoff_did = u16(0xF195)

// SvcCfg is one [uds] `services` row (a comm/uds Service).
struct SvcCfg {
	sid      u8
	sessions u8 // uds.in_* mask; 0 = the service's default sessions (uds.default_sessions)
	security u8 // the 0x27 level the service needs; 0 = none
}

fn parse_uds(doc toml.Doc) UdsCfg {
	uv := doc.value_opt('uds') or { return UdsCfg{} }
	um := uv.as_map()
	mut c := UdsCfg{
		on:                true
		s3_ms:             int((um['s3_ms'] or { toml.Any(0) }).int())
		security_attempts: int((um['security_attempts'] or { toml.Any(0) }).int())
		security_delay_ms: int((um['security_delay_ms'] or { toml.Any(0) }).int())
		security_key:      (um['security_key'] or { toml.Any('') }).string()
		engaged:           (um['engaged'] or { toml.Any('') }).string()
		ready:             (um['ready'] or { toml.Any('') }).string()
		access:            (um['access'] or { toml.Any('seed_key') }).string()
		table:             'services' in um
	}
	if c.access !in schema_key('uds', 'access').choices {
		panic('loom2v: [uds] access "${c.access}" — "seed_key" (0x27 SecurityAccess, the default) or "authentication" (0x29)')
	}
	if akv := um['auth_keys'] {
		if !c.auth() {
			panic('loom2v: [uds] auth_keys are the keys 0x29 Authentication verifies with, but access is "${c.access}" — set access = "authentication", or drop auth_keys')
		}
		c.auth_keys, c.auth_ref = parse_auth_keys(akv)
		c.auth_bench = doipcfg.auth_reference(akv)
	}
	if c.auth() && c.security_key != '' {
		panic('loom2v: [uds] security_key is the 0x27 key, but access = "authentication" unlocks with 0x29 — drop security_key (the keys are auth_keys)')
	}
	if c.s3_ms < 0 {
		panic('loom2v: [uds] s3_ms ${c.s3_ms} is negative (0 = the default ${uds.default_s3_us / 1000} ms)')
	}
	ak := schema_key('uds', 'security_attempts')
	if !ak.in_range(c.security_attempts) {
		panic('loom2v: [uds] security_attempts ${c.security_attempts} is out of range (1..${ak.max}; 0 = the default ${uds.default_sa_attempts})')
	}
	if c.security_key != '' && c.security_key !in schema_key('uds', 'security_key').choices {
		panic('loom2v: [uds] security_key "${c.security_key}" — the one named key is "reference" (blobly_net\'s bench key); leave it out for the OEM\'s diag_sa_key_ok')
	}
	if c.security_delay_ms < 0 {
		panic('loom2v: [uds] security_delay_ms ${c.security_delay_ms} is negative (0 = the default ${uds.default_sa_delay_us / 1000} ms)')
	}
	if !c.table {
		return c
	}
	mut seen := map[u8]string{}
	rows := (um['services'] or { toml.Any(map[string]toml.Any{}) }).as_map()
	// SID order, so the generated table does not depend on how the file spelled it
	for key in rows.keys().filter(is_handoff_key(it)) {
		if c.handoff_row {
			panic('loom2v: [uds] services names the programming handoff twice')
		}
		c.handoff_row = true
		c.handoff_sessions, c.handoff_security = row_gates((rows[key] or {
			toml.Any(map[string]toml.Any{})
		}).as_map(), '"${key}"')
	}
	mut keys := rows.keys().filter(!is_handoff_key(it))
	keys.sort_with_compare(fn (a &string, b &string) int {
		return int(parse_sid(*a)) - int(parse_sid(*b))
	})
	for key in keys {
		sid := parse_sid(key)
		if prev := seen[sid] {
			panic('loom2v: [uds] services "${key}" and "${prev}" are one service, 0x${sid.hex()}')
		}
		seen[sid] = key
		rm := (rows[key] or { toml.Any(map[string]toml.Any{}) }).as_map()
		mask, sec := row_gates(rm, '0x${sid.hex()}')
		c.services << SvcCfg{
			sid:      sid
			sessions: mask
			security: sec
		}
	}
	if c.services.len == 0 {
		panic('loom2v: [uds] services is empty — a server answering nothing is no server; omit `services` for the default table')
	}
	if c.services.len > uds.max_services {
		panic('loom2v: [uds] services lists ${c.services.len} — a server table holds at most ${uds.max_services} (comm/uds max_services)')
	}
	return c
}

// row_gates: a `services` row's session mask (0 = the default sessions) and 0x27 level (0 = none);
// `what` names the row in an error.
fn row_gates(rm map[string]toml.Any, what string) (u8, u8) {
	for rk, _ in rm {
		if rk !in ['sessions', 'security'] {
			panic('loom2v: [uds] services ${what} has "${rk}" — a row takes `sessions` and `security`')
		}
	}
	mut mask := u8(0)
	for sv in (rm['sessions'] or { toml.Any([]toml.Any{}) }).array() {
		mask |= session_bit(sv.string()) or { panic('loom2v: [uds] services ${what} sessions ${err}') }
	}
	if 'sessions' in rm && mask == 0 {
		panic('loom2v: [uds] services ${what} sessions is empty — omit it for the default sessions')
	}
	sec := (rm['security'] or { toml.Any(0) }).int()
	if !schema_key('uds_service', 'security').in_range(sec) {
		panic('loom2v: [uds] services ${what} security ${sec} is not a 0x27 level (1..${schema_key('uds_service',
			'security').max})')
	}
	return mask, u8(sec)
}

// is_handoff_key: a `services` key naming a SUB-FUNCTION row ("<sid> <sub>", hex), which only the
// programming handoff has — "0x10 02". Any other sub-function row is refused.
fn is_handoff_key(key string) bool {
	parts := key.fields()
	if parts.len != 2 {
		return false
	}
	sub := parts[1].to_lower().trim_string_left('0x')
	ok := sub.len in [1, 2] && sub.bytes().all(it.is_hex_digit())
	n := if ok { sub.parse_uint(16, 8) or { 0 } } else { u64(0) }
	if parse_sid(parts[0]) != 0x10 || n != u64(uds.session_programming) {
		panic('loom2v: [uds] services "${key}": the one sub-function row is the programming handoff, "0x10 02"')
	}
	return true
}

// parse_sid: a `services` key, the SID in hex ("0x22").
fn parse_sid(key string) u8 {
	h := key.to_lower()
	if !h.starts_with('0x') || h.len < 3 || h.len > 4 || !h[2..].bytes().all(it.is_hex_digit()) {
		panic('loom2v: [uds] services key "${key}" is not a service id — write the SID in hex, e.g. "0x22"')
	}
	return u8(h[2..].parse_uint(16, 8) or { 0 })
}

// diag_unbuilt: why THIS build cannot perform service `sid` ('' = it can). The one statement of
// what each owner wires — conn_init_lines wires 0x11 / 0x28 from it, and validate_uds refuses a
// table row it names — so a configured table can never claim a service that does nothing.
fn diag_unbuilt(m Model, sid u8) string {
	return match sid {
		0x10, 0x22, 0x2E, 0x3E {
			''
		}
		0x11 {
			'' // both owners perform the reset once the answer is out (housekeep / diag_target_reset)
		}
		0x28 {
			if m.target.on && !m.target.threadx {
				'nothing on a bare-metal target gates its frames on CommunicationControl'
			} else if m.part.bus_part.len > 0 && m.eth != '' {
				'CommunicationControl silences the buses of both cores together, and this node\'s Ethernet frames are not gated on it'
			} else {
				'' // the host bridge and the ThreadX comm thread gate their application frames
			}
		}
		0x14, 0x19, 0x85 {
			if m.faults.len == 0 { 'the node has no fault memory (no [[fault]])' } else { '' }
		}
		0x27 {
			if m.uds.auth() {
				'the node unlocks by Authentication ([uds] access = "authentication"), so 0x27 is not served'
			} else if sa_levels(m) == 0 {
				'no [[did]] gate or service row names a security level, so there is nothing to unlock'
			} else {
				''
			}
		}
		0x29 {
			if !m.uds.auth() {
				'the node unlocks by SecurityAccess (0x27); 0x29 is served only with [uds] access = "authentication"'
			} else if sa_levels(m) == 0 {
				'no [[did]] gate or service row names a security level, so there is nothing to unlock'
			} else {
				''
			}
		}
		0x31 {
			if m.target.on && !m.target.threadx {
				'a bare-metal target runs no FB beside the server that could serve a routine'
			} else if m.routines.len == 0 {
				'the node has no [[routine]]'
			} else {
				'' // the host bridge and the ThreadX comm thread, each routine run by its FB
			}
		}
		0x2F {
			if io_controls(m).len == 0 { 'no [[did]] declares a `control`' } else { '' }
		}
		else {
			'comm/uds does not implement it'
		}
	}
}

// auth_on: the node's server unlocks by 0x29 Authentication — a level to unlock, on a connection
fn auth_on(m Model) bool {
	return m.uds.auth() && m.isotp_conns.len > 0 && sa_levels(m) != 0
}

// unlock_sid: the service a tester unlocks this node's levels with
fn unlock_sid(m Model) u8 {
	return if m.uds.auth() { u8(0x29) } else { u8(0x27) }
}

// sa_levels: the 0x27 (or 0x29) levels the server serves — every level a [[did]] gate or control, a [[routine]] or a
// service row names (bit L-1 for level L). A level nothing is gated on is not offered: unlocking it opens nothing.
fn sa_levels(m Model) u8 {
	mut mask := security_levels(m.dids) | routine_levels(m.routines)
	for r in m.uds.services {
		if r.security != 0 {
			mask |= u8(1) << (r.security - 1)
		}
	}
	if m.uds.handoff_security != 0 {
		mask |= u8(1) << (m.uds.handoff_security - 1)
	}
	return mask
}

// sa_level_count: how many 0x27 levels the node serves
fn sa_level_count(m Model) int {
	mut n := 0
	for i in 0 .. uds.max_security_level {
		if sa_levels(m) & (u8(1) << i) != 0 {
			n++
		}
	}
	return n
}

// svc_listed: the server answers `sid` if this build performs it — the default table answers
// everything built
fn svc_listed(m Model, sid u8) bool {
	return !m.uds.table || m.uds.services.any(it.sid == sid)
}

// handoff_sessions: where the handoff is accepted — its row's sessions, else the default
fn handoff_sessions(m Model) u8 {
	return if m.uds.handoff_sessions != 0 { m.uds.handoff_sessions } else { uds.default_handoff_sessions }
}

// validate_boot refuses a [boot] the comm thread cannot perform, and a handoff row with nothing to
// gate or a gate nobody could pass.
fn validate_boot(m Model) {
	u := m.uds
	if !m.boot.on {
		if u.handoff_row {
			panic('loom2v: [uds] services "0x10 02" gates the programming handoff, but the node has no [boot] — without a bootloader 0x10 02 is refused outright')
		}
		return
	}
	if !m.target.threadx {
		panic('loom2v: [boot] is a ThreadX target\'s: the handoff is performed by the comm thread (a reset into the bootloader), and a host build has no bootloader to reset into')
	}
	if m.isotp_conns.len == 0 {
		panic('loom2v: [boot] hands the ECU over on 0x10 02, which the diagnostic server answers — declare its [isotp] connection')
	}
	if fdcan_index(m.isotp_conns[0].bus) == '' {
		panic('loom2v: [boot]: the [isotp] bus "${m.isotp_conns[0].bus}" names no single FDCAN index 0..2 — the bootloader opens it by that index, as the comm thread does')
	}
	if m.isotp_conns[0].max_message < boot.min_message {
		panic('loom2v: [isotp] max_message = ${m.isotp_conns[0].max_message} is too short for the [boot] node\'s bootloader: its 0x29 proof request is ${boot.min_message} bytes (REQ-CAN-TP-022)')
	}
	mask := handoff_sessions(m)
	if mask & uds.in_programming != 0 {
		panic('loom2v: [uds] services "0x10 02" names the programming session — the application never runs it; the bootloader does')
	}
	if u.handoff_security != 0 && mask & uds.in_extended == 0 {
		panic('loom2v: [uds] services "0x10 02" needs security ${u.handoff_security} but is not accepted in the extended session, the only one an application server unlocks in — it could never be passed')
	}
	row, listed := svc_row(m, 0x10)
	if !listed {
		panic('loom2v: [boot]: [uds] services leaves out 0x10 — the handoff (0x10 02) could never be asked for')
	}
	if row.sessions != 0 && row.sessions & mask == 0 {
		panic('loom2v: [uds] services 0x10 and "0x10 02" share no session — the handoff could never be reached')
	}
	for d in m.dids {
		if d.id == handoff_did {
			panic('loom2v: [[did]] 0x${handoff_did.hex()} is the [boot] node\'s image version (the header sw_version the bootloader verified) — leave it to [boot]')
		}
	}
	if m.dids.len + 1 > uds.max_dids {
		panic('loom2v: [boot] adds DID 0x${handoff_did.hex()} to ${m.dids.len} [[did]]s — a diagnostic server holds at most ${uds.max_dids} (comm/uds max_dids)')
	}
}

// validate_uds refuses a [uds] whose table this build cannot honour, and server settings that
// mean nothing.
fn validate_uds(m Model) {
	validate_boot(m)
	if m.isotp_conns.len == 0 {
		if m.uds.on {
			panic('loom2v: [uds] is the diagnostic server, but nothing carries a request to it — declare its [isotp] connection')
		}
		return
	}
	u := m.uds
	// the 0x27 settings mean something only where a gate names a level (sa_levels)
	if sa_levels(m) == 0 && (u.security_attempts != 0 || u.security_delay_ms != 0 || u.security_key != '') {
		panic('loom2v: [uds] configures security_attempts / security_delay_ms / security_key, but no [[did]] gate or service row names a security level — there is nothing to unlock')
	}
	validate_auth(m)
	if !u.table {
		validate_did_rows(m) // the default table's rows: 0x2F runs in extended only
		return
	}
	for r in u.services {
		h := '0x${r.sid.hex()}'
		why := diag_unbuilt(m, r.sid)
		if why != '' {
			panic('loom2v: [uds] services ${h}: this build cannot perform it — ${why}')
		}
		if r.sessions & uds.in_programming != 0 {
			panic('loom2v: [uds] services ${h} names the programming session — an application server refuses it (programming is the bootloader\'s)')
		}
		if r.sid == 0x29 && r.sessions & uds.in_default != 0 {
			// ISO 14229-1 allows Authentication in the default session; this server does not
			panic('loom2v: [uds] services 0x29 names the default session — ISO 14229-1 allows Authentication there, but this server serves it only in a non-default session, like 0x27 (REQ-DIAG-121, docs/diagnostics.md §3.1): every session entry relocks, so a level unlocked in the default session is gone by the extended session every gate needs; drop "default"')
		}
		if uds.default_sessions(r.sid) != 0 && r.sessions & uds.in_default != 0 {
			panic('loom2v: [uds] services ${h} names the default session, but ISO 14229-1 runs it only in a non-default one')
		}
		if r.sid == 0x10 && r.sessions != 0 && r.sessions & uds.in_default == 0 {
			panic('loom2v: [uds] services 0x10 leaves out the default session — no other session could ever be entered')
		}
		mask := if r.sessions != 0 { r.sessions } else { uds.default_sessions(r.sid) }
		if !svc_listed(m, 0x10) && mask != 0 && mask & uds.in_default == 0 {
			panic('loom2v: [uds] services ${h} runs only outside the default session, but the table leaves out 0x10 — it could never be reached')
		}
		// 0x27 / 0x29 unlock in extended (an application refuses programming) and every session entry
		// relocks: one kept out of extended unlocks nothing any gate (always extended) can use
		if r.sid in [u8(0x27), 0x29] && mask & uds.in_extended == 0 {
			panic('loom2v: [uds] services ${h} leaves out the extended session — an unlock elsewhere is relocked by the session change every gate needs')
		}
		if r.security == 0 {
			continue
		}
		if r.sid in [u8(0x10), 0x27, 0x29, 0x3E] {
			panic('loom2v: [uds] services ${h} cannot need a security level — it is how a tester reaches, unlocks or keeps the session')
		}
		if mask != 0 && mask & uds.in_extended == 0 {
			panic('loom2v: [uds] services ${h} needs security ${r.security} but is not allowed in the extended session, the only one an application server unlocks in — it could never be opened')
		}
	}
	// what the table leaves out must not strand what the rest of the config declares
	if sa_levels(m) != 0 && !svc_listed(m, unlock_sid(m)) {
		panic('loom2v: [uds] services leaves out 0x${unlock_sid(m).hex()}, but a [[did]] gate or service row needs a security level — nothing could unlock it')
	}
	if m.faults.len > 0 && !svc_listed(m, 0x19) {
		panic('loom2v: [[fault]] "${m.faults[0].name}": [uds] services leaves out 0x19 — nothing could read the faults')
	}
	validate_did_rows(m)
}

// validate_did_rows: a DID is reached through its service's row too — the default table's
// included, whose 0x2F row runs in extended only: both gates must be satisfiable at once — a
// session they share, and one level (0x27 unlocks exactly one, and both compare exactly)
fn validate_did_rows(m Model) {
	for d in m.dids {
		for acc in [
			DidAccess{'read', 0x22, true, d.read_sessions, d.read_security},
			DidAccess{'write', 0x2E, d.writable, d.write_sessions, d.write_security},
			DidAccess{'control', 0x2F, d.control_params != 0, d.control_sessions, d.control_security},
		] {
			if !acc.used {
				continue
			}
			row, listed := svc_row(m, acc.sid)
			if !listed {
				panic('loom2v: [[did]] 0x${d.id.hex()}: [uds] services leaves out 0x${acc.sid.hex()} — nothing could ${acc.what} it')
			}
			if row.sessions != 0 && acc.sessions != 0 && row.sessions & acc.sessions == 0 {
				panic('loom2v: [[did]] 0x${d.id.hex()} ${acc.what} gate shares no session with [uds] services 0x${acc.sid.hex()} — it could never be reached')
			}
			if row.security != 0 && acc.security != 0 && row.security != acc.security {
				panic('loom2v: [[did]] 0x${d.id.hex()} ${acc.what} needs security ${acc.security}, but [uds] services 0x${acc.sid.hex()} needs ${row.security} — one unlock cannot satisfy both')
			}
			// judged on the gate the server enforces: a level the row gives it needs the extended
			// session among those both allow, as one of its own does (parse_did_access)
			eff, level := access_gate(acc.sessions, acc.security, row)
			if level != 0 && eff != 0 && eff & uds.in_extended == 0 {
				panic('loom2v: [[did]] 0x${d.id.hex()} ${acc.what} needs security ${level} but the sessions it is accepted in (its own and [uds] services 0x${acc.sid.hex()}\'s) leave out the extended session, the only one an application server unlocks in — entering another relocks it, so it could never be opened')
			}
		}
	}
}

// access_gate: the gate the server enforces for a DID access whose own gate is (`sessions`,
// `security`) behind its service's `row` — its sessions within the row's (0 = every session), and
// its level, else the row's
fn access_gate(sessions u8, security u8, row SvcCfg) (u8, u8) {
	level := if security != 0 { security } else { row.security }
	return sess_and(sessions, row.sessions), level
}

// validate_auth refuses an access = "authentication" whose keys do not match the levels it serves
// (REQ-DIAG-120, REQ-DIAG-126): a served level with no key could never be unlocked, a key for a level
// nothing gates opens nothing, and a key equal to the bootloader's image key gives the field key
// the power to sign firmware.
fn validate_auth(m Model) {
	u := m.uds
	if !u.auth() {
		return
	}
	levels := sa_levels(m)
	if levels == 0 {
		panic('loom2v: [uds] access = "authentication", but no [[did]] gate or service row names a security level — there is nothing to unlock')
	}
	for l in 1 .. uds.max_security_level + 1 {
		gated := levels & (u8(1) << (l - 1)) != 0
		if gated && l !in u.auth_keys {
			panic('loom2v: [uds] access = "authentication": security level ${l} is gated but auth_keys has no key for it — give "${l}" = "<64 hex>" (or "reference")')
		}
		if !gated && l in u.auth_keys {
			panic('loom2v: [uds] auth_keys "${l}": no [[did]] gate or service row names security level ${l} — the key would unlock nothing')
		}
	}
	if m.boot.on {
		for l, k in u.auth_keys {
			if k == m.boot.image_key {
				panic('loom2v: [uds] auth_keys "${l}" is the [boot] image_key — the release (image) key and a tester key must differ, or a tester\'s key signs firmware')
			}
		}
	}
}

// DidAccess is one [[did]] access (read / write / control) as the service that carries it sees it
struct DidAccess {
	what     string
	sid      u8
	used     bool
	sessions u8
	security u8
}

// svc_row: the table's row for `sid`, its sessions resolved to the service's default when it
// names none — false when a configured table leaves it out (the default table lists everything)
fn svc_row(m Model, sid u8) (SvcCfg, bool) {
	if !m.uds.table {
		return SvcCfg{
			sid:      sid
			sessions: uds.default_sessions(sid)
		}, true
	}
	for r in m.uds.services {
		if r.sid == sid {
			return SvcCfg{
				sid:      sid
				sessions: if r.sessions != 0 { r.sessions } else { uds.default_sessions(sid) }
				security: r.security
			}, true
		}
	}
	return SvcCfg{}, false
}

// conn_init_lines configures connection `c` held at `conn` (e.g. `st.conn_diag`, `g_diag`): the
// link, the default session, the services this build performs (diag_unbuilt) and the table that
// narrows them, and the DID table.
fn conn_init_lines(m Model, c IsotpConn, conn string) []string {
	srv := '${conn}.server'
	mut g := []string{}
	// the request and response buffers are the owner's, max_message bytes each: `<conn>_req` /
	// `<conn>_resp` beside the connection (diag_target_globals, the host bridge state)
	g << '\t${conn}.init(u32(0x${c.rx_id.hex()}), u32(0x${c.tx_id.hex()}), u32(0x${c.functional_id.hex()}), ${c.bs}, ${c.stmin}, &${conn}_req[0], &${conn}_resp[0], ${c.max_message})'
	if c.tx_dl != 8 {
		// its channel is opened CAN-FD: read_tx_dl refused the rest (REQ-CAN-TP-026)
		g << '\t${conn}.link.tx_dl = ${c.tx_dl} // [isotp] tx_dl: CAN-FD frames of up to ${c.tx_dl} bytes'
	}
	if c.ext {
		// emitted only when set: an 11-bit node's generated code stays as it was
		g << '\t${conn}.ext = true // [isotp]: 29-bit identifiers (REQ-CAN-TP-040/041)'
	}
	g << '\t${srv}.no_programming = true // programming is the bootloader\'s'
	if m.boot.on {
		// [boot]: 0x10 02 is answered and handed to the owner (reset_into_boot) — behind its own
		// row when the table has one, else in the server's default handoff sessions
		g << '\t${srv}.boot_handoff = true // [boot]: 0x10 02 hands the ECU to its bootloader'
		if m.doip.on {
			// its bootloader serves DoIP too (boot/target): a network tester may ask for the handoff
			g << '\t${conn}.handoff_remote = true // [boot] + [doip]: the bootloader answers over DoIP'
		}
		if m.uds.handoff_row {
			// a row naming no sessions takes the default ones (in comm/uds a row's 0 is "every")
			mut f := ['sid: 0x10', 'sub: 0x02', 'sessions: 0x${handoff_sessions(m).hex()}']
			if m.uds.handoff_security != 0 {
				f << 'security: ${m.uds.handoff_security}'
			}
			g << '\t${srv}.subs[0] = uds.SubService{${f.join(', ')}}'
			g << '\t${srv}.nsubs = 1'
		}
	}
	if m.uds.s3_ms > 0 {
		g << '\t${srv}.s3_us = u64(${m.uds.s3_ms}) * 1000'
	}
	if diag_unbuilt(m, 0x11) == '' {
		g << '\t${srv}.serves_reset = true // the owner performs reset_req once answered'
	}
	if diag_unbuilt(m, 0x28) == '' {
		g << '\t${srv}.serves_comm_control = true // and gates its frames on 0x28'
		if m.buses.len == 1 {
			g << '\t${srv}.single_network = true // 0x28 "all networks" = this one'
		} else if m.part.bus_part.len > 0 {
			g << '\t${srv}.all_networks = true // 0x28 silences this node\'s buses together, the other core\'s too (gen_satcomm.v)'
		}
	}
	for i, r in m.uds.services {
		mut f := ['sid: 0x${r.sid.hex()}']
		if r.sessions != 0 {
			f << 'sessions: 0x${r.sessions.hex()}'
		}
		if r.security != 0 {
			f << 'security: ${r.security}'
		}
		g << '\t${srv}.services[${i}] = uds.Service{${f.join(', ')}}'
	}
	if m.uds.table {
		g << '\t${srv}.nservices = ${m.uds.services.len} // [uds] services: exactly these'
	}
	for idx, did in m.dids {
		g << '\t${srv}.dids[${idx}] = uds.Did{'
		g << '\t\tid: u16(0x${did.id.hex()})'
		if did.writable {
			g << '\t\twritable: true'
		}
		if did.read_sessions != 0 {
			g << '\t\tread_sessions: u8(0x${did.read_sessions.hex()})'
		}
		if did.write_sessions != 0 {
			g << '\t\twrite_sessions: u8(0x${did.write_sessions.hex()})'
		}
		if did.read_security != 0 {
			g << '\t\tread_security: u8(${did.read_security})'
		}
		if did.write_security != 0 {
			g << '\t\twrite_security: u8(${did.write_security})'
		}
		g << '\t}'
		if !did.crash && did.can_errors == '' { // gen_crash.v and gen_canerr.v fill those
			for bi, b in did.bytes {
				g << '\t${srv}.dids[${idx}].data[${bi}] = u8(0x${b.hex()})'
			}
		}
		if did.bytes.len > 0 {
			g << '\t${srv}.dids[${idx}].len = ${did.bytes.len}'
		}
	}
	g << '\t${srv}.ndid = ${m.dids.len}'
	g << routine_config_lines(m, srv)
	g << io_init_lines(m, srv) // 0x2F's controls (gen_ioctl.v)
	return g
}

// validate_diag_threadx refuses, on a ThreadX image, what the target comm thread does not serve
// yet — rather than generate a server that answers for something nothing performs.
fn validate_diag_threadx(m Model) {
	for c in m.isotp_conns {
		if c.bus != m.telem.bus {
			panic('loom2v: [target] kind="threadx": [isotp] is on bus "${c.bus}", but the ' +
				'comm thread owns only [telemetry].bus "${m.telem.bus}" — put the connection there')
		}
	}
}

// validate_diag_live_dids: on the target a live DID reads what the node TRANSMITS from a local
// FB — the cells the comm thread already reads (`tx_cells`, recorded where they are allocated, so
// this is that rule and not a second copy of it) — or what an FB on a satellite writes, from its
// up channel (did_xup_sigs). A cell has ONE reader (its slot is reader-private,
// boards/common/ioc.h): an input's cell is read by the FB it feeds, and an eth signal has no cell
// on this thread.
fn validate_diag_live_dids(m Model, tx_cells map[string]bool) {
	for d in m.dids {
		if d.signal == '' {
			continue
		}
		// a transmitted signal a word does not carry crosses as its struct, in a byte cell the refresh
		// does not read; a node-internal signal's cell carries two words
		si := m.sig_of[d.signal] or { SigInfo{} }
		if si.external && !si.rx && !si.remote && (m.eth == '' || si.bus != m.eth) && !tx_word(si) {
			panic('loom2v: [target] kind="threadx": [[did]] 0x${d.id.hex()} reads "${d.signal}", but a live ' +
				'DID there reads a transmitted signal of one field, at most 32 bits wide')
		}
		if d.signal !in tx_cells && d.signal !in m.xcore_xw_off {
			panic('loom2v: [target] kind="threadx": [[did]] 0x${d.id.hex()} reads signal "${d.signal}", ' +
				'but on the target a live DID reads only what this node TRANSMITS on CAN from an owner FB, ' +
				'a node-internal signal FBs of one owner thread write, or what an FB on a generated ' +
				'satellite writes (its IOC cell is the comm thread\'s to read; an input\'s cell is its ' +
				'FB\'s, and a cell has one reader)')
		}
	}
}

// diag_target_fns: the live-DID refresh the connection calls before every dispatch — each
// signal-backed DID takes its cell's current value, the value the comm thread transmits once the FB
// has published (zero until then, while the bus carries the frame's initial payload, REQ-COM-011).
fn diag_target_fns(m Model, ioc_idx map[string]int) []string {
	if m.isotp_conns.len == 0 || !m.dids.any(it.signal != '') {
		return []string{}
	}
	mut g := ['', 'fn diag_refresh_${snake(m.isotp_conns[0].name)}(mut srv uds.Server) {']
	for idx, did in m.dids {
		if did.signal == '' {
			continue
		}
		si := m.sig_of[did.signal] or { panic('loom2v: [[did]] 0x${did.id.hex()}: no signal "${did.signal}"') }
		if off := m.xcore_xw_off[did.signal] {
			g << did_xup_read_lines(m, idx, si, did.signal, off)
			continue
		}
		cell := ioc_idx[did.signal] or {
			panic('loom2v: [[did]] 0x${did.id.hex()}: signal "${did.signal}" has no IOC cell on the comm thread')
		}
		v := 'v_${idx}'
		g << '\tmut ${v} := u32(0)'
		g << '\tmut ${v}_b := u32(0)'
		if k := io_index(m, did.signal) {
			// a controlled signal: the FB's value noted for 0x2F 02, and the DID reads what is
			// published — the control's value, the FB's, or the initial value before its first
			g << '\t${v}_ever := C.ioc_get_ever(${cell}, &${v}, &${v}_b) != 0 // ${did.signal}'
			g << '\tsrv.io_note(${k}, ${as_i64(si.val_type, v, true)}, ${v}_ever)'
			g << did_io_encode_lines(idx, k, v, si.val_type)
			continue
		}
		g << '\tC.ioc_get(${cell}, &${v}, &${v}_b) // ${did.signal}'
		mut val := if si.val_type == 'bool' { '${v} != 0' } else { v }
		if (did_value_width(si.val_type) or { 0 }) > 4 {
			g << '\t${v}_w := u64(${v}_b) << 32 | u64(${v}) // low word, then high'
			val = '${v}_w'
		}
		g << did_encode_lines(idx, val, si.val_type, '\t')
	}
	g << '}'
	return g
}

// did_xup_read_lines: DID `idx` from satellite signal `sname`'s up channel — the newest value
// behind the layout gate, the last one while nothing newer came, zero until the first (as an owner
// FB's cell reads before its first publish)
fn did_xup_read_lines(m Model, idx int, si SigInfo, sname string, off int) []string {
	r := 'g_didx_${snake(sname)}'
	// lanes from [1]: [0] is the reader's seq
	val := field_value(si, si.val_field, r, 1)
	mut g := []string{}
	if k := io_index(m, sname) {
		// a controlled signal: whether a value ever came, latched, for 0x2F's notes; the DID reads
		// what is published (did_io_encode_lines)
		g << '\tif C.xcore_layout_ok() != 0 { // ${sname}: an FB on the satellite writes it'
		g << '\t\tif C.xcore_poll_n(u32(${off}), ${sig_lanes(si)}, &${r}[0], &${r}[1]) != 0 {'
		g << '\t\t\t${r}_ever = true'
		g << '\t\t}'
		g << '\t}'
		g << '\tsrv.io_note(${k}, ${as_i64(si.val_type, val, false)}, ${r}_ever)'
		g << did_io_encode_lines(idx, k, 'v_${idx}', si.val_type)
		return g
	}
	g << xup_state_lines(m, sname, r, '\t')
	g << did_encode_lines(idx, val, si.val_type, '\t')
	return g
}

// did_io_encode_lines: DID `idx` of a controlled signal (control `k`) reads what is published
// (comm/uds io_published) — both owners' refreshes
fn did_io_encode_lines(idx int, k int, v string, val_type string) []string {
	mut g := ['\t${v}_pub := srv.io_published(${k})']
	g << did_encode_lines(idx, if val_type == 'bool' { '${v}_pub != 0' } else { '${v}_pub' }, val_type,
		'\t')
	return g
}

// did_encode_lines: a live value `expr` into DID `idx` of the server `srv` in a refresh fn — the
// one encode both owners' refreshes emit.
fn did_encode_lines(idx int, expr string, val_type string, ind string) []string {
	return did_signal_encode('srv', idx, expr, val_type).split('\n').map(ind + it.trim_left('\t'))
}

// security_init_lines: 0x27 on `srv`, serving exactly the levels a gate names (sa_levels), with the
// server's attempt limit and lockout delay — every owner's; only the key seam differs
// (`ops`: the host's reference key object, the target's board C seam).
// `keys` holds the node's udsauth.Keys on an authenticating node (auth_on): each level's public
// key set, and the server's 0x29 seam pointed at it.
fn security_init_lines(m Model, srv string, ops string, keys string) []string {
	levels := sa_levels(m) // validate_uds vetted the settings
	if levels == 0 {
		return []string{}
	}
	mut g := ['\t${srv}.security = ${ops}', '\t${srv}.security_levels = u8(0x${levels.hex()})']
	if auth_on(m) {
		mut ls := m.uds.auth_keys.keys()
		ls.sort()
		for l in ls {
			if m.uds.auth_ref[l] {
				g << '\t${keys}.set(${l}, &udsauth.reference_key[0]) // level ${l}: the dev tester key ("reference")'
				continue
			}
			g << '\tauth_key_${l} := [' + m.uds.auth_keys[l].map('u8(0x${it.hex()})').join(', ') + ']!'
			g << '\t${keys}.set(${l}, &auth_key_${l}[0]) // level ${l}: [uds] auth_keys'
		}
		g << '\t${srv}.auth = ${keys}.ops() // 0x29 Authentication: 0x27 is not served'
	}
	if m.uds.security_attempts != 0 {
		g << '\t${srv}.sa_attempts = u8(${m.uds.security_attempts})'
	}
	if m.uds.security_delay_ms != 0 {
		g << '\t${srv}.sa_delay_us = u64(${m.uds.security_delay_ms}) * 1000'
	}
	return g
}

// diag_target_sa_fns: the target's 0x27 seam (boards/common/diag_board.c). The seed is the board's
// TRNG (weak, replaceable); the key check is the OEM's `diag_sa_key_ok`, which has NO default —
// a node that gates on a level and forgets it fails to link, naming the symbol — unless the server
// opts into blobly_net's public reference key by name ([uds] security_key), which is then V's own (comm/uds).
fn diag_target_sa_fns(m Model) []string {
	if m.isotp_conns.len == 0 || sa_levels(m) == 0 {
		return []string{}
	}
	// the seed (or, on an authenticating node, the 0x29 challenge) is the board's TRNG
	mut g := [
		'',
		'fn C.diag_sa_init() int',
		'fn C.diag_sa_seed(&u8, int) int',
		'',
		'fn diag_sa_seed_v(_ voidptr, out &u8, n int) bool {',
		'\treturn C.diag_sa_seed(out, n) != 0',
		'}',
	]
	if m.uds.security_key != 'reference' && !m.uds.auth() {
		g << ''
		g << 'fn C.diag_sa_key_ok(u8, &u8, &u8, int) int'
		g << ''
		g << 'fn diag_sa_key_v(ctx voidptr, level u8, seed &u8, key &u8, n int) bool {'
		g << '\treturn C.diag_sa_key_ok(level, seed, key, n) != 0'
		g << '}'
	}
	return g
}

// sa_target_on: a ThreadX node that performs 0x27 — a security level named by a [[did]] gate, a
// [uds] services row or the "0x10 02" handoff row (sa_levels), served on its comm thread's
// diagnostic connection. Its failed-key state is kept in the NvM journal (validate_sa_target).
fn sa_target_on(m Model) bool {
	return m.target.threadx && m.isotp_conns.len > 0 && sa_levels(m) != 0
}

// sa_persist_on: the image keeps its 0x27 failed-key state in the journal (comm/uds sa_store.v).
fn sa_persist_on(m Model) bool {
	return sa_target_on(m) && m.nvm.on
}

// validate_sa_target refuses a target node that performs 0x27 without [nvm] (REQ-DIAG-066) — a level
// a [[did]] gate or control, a service row or the handoff row names: its
// failed-key counts and a running lockout must survive a power cycle, or one between guesses buys
// fresh attempts. The host bridge has no power cycle and keeps them in RAM.
fn validate_sa_target(m Model) {
	if sa_target_on(m) && !m.nvm.on {
		panic('loom2v: a security level on the target (a [[did]] gate or control, a [uds] services row or the "0x10 02" handoff) needs [nvm] — the 0x27 failed-key (or 0x29 failed-proof) counts and a running lockout are kept in the NvM journal across resets and power loss, so a power cycle between guesses buys nothing (docs/diagnostics.md §3.1); declare the storage')
	}
}

// sa_target_persist: the 0x27 state this pass changed, written — after every request of the pass
// was served (DoIP's in .remote, CAN's in the drain), and before the pass pumps the CAN answer, so a
// count is in the journal before the 0x35 / 0x36 reporting it leaves (REQ-DIAG-067). One append,
// never an erase (REQ-DIAG-062): a write a full journal refuses changes no answer and waits in RAM,
// retried, until the flush before an ECUReset (with NM also a sleep edge) erases and takes it; a
// power cut or a reset the server did not perform meanwhile restores the record last accepted.
fn sa_target_persist(m Model) []string {
	if !sa_persist_on(m) {
		return []string{}
	}
	return ['\t\tg_diag.server.persist_security(false) // the 0x27 state this pass changed, before its answer is pumped']
}

// diag_target_reset: an answered ECUReset, performed — once the answer is not only out of the link
// but on the wire (the controller's Tx FIFO empty, bounded so a dead bus cannot hold the reset
// off: REQ-BOOT-012), the journal flushed first (the 0x27 failed-key state with it).
fn diag_target_reset(m Model) []string {
	if m.isotp_conns.len == 0 {
		return []string{}
	}
	mut g := [
		'\t\tif g_diag.reset_due() != 0 {',
	]
	g << watch_hold_lines(m, '\t\t\t')
	g << '\t\t\tdiag.wire_drain(mut ch, diag_now_us) // REQ-BOOT-012: the answer on the wire, bounded'
	g << doip_reset_wait(m)
	if fault_persist_on(m) {
		// the results the FBs reported since the pass top, and their snapshots, before the flush
		g << fault_target_consume(m, '\t\t\t')
		g << fault_capture_lines(m, 'g_fmem', 'g_diag', '\t\t\t')
		if m.nm.on {
			// a reset ends the operation cycle too: one still waiting for its barrier ends here,
			// after the read above, so the flush below can mark the journal clean
			g << '\t\t\tif g_fmem.ending {'
			g << '\t\t\t\tg_fmem.cycle_end()'
			g << '\t\t\t}'
		}
	}
	if nvm_on(m) {
		// an orderly shutdown, as a sleep edge is: every persisted value durable and the journal
		// marked clean — a tester's reset must not cost calibration the way a power cut would. A
		// flush or marker that fails holds the reset and retries on the following passes; past the
		// bound the reset goes ahead (its answer promised one), leaving the journal exactly as a
		// power cut would — which it is built to survive.
		g << '\t\t\tif nvm_flush(t1, true) != 0 && diag_reset_tries < 20 {'
		g << '\t\t\t\tdiag_reset_tries++'
		g << '\t\t\t\tcontinue'
		g << '\t\t\t}'
	}
	if m.boot.on {
		// the handoff: the request cell makes the bootloader stay and serve the programming session,
		// held by the transport the handoff was asked over (a DoIP tester reconnects to it)
		g << '\t\t\tif g_diag.reset_due() == uds.reset_into_boot {'
		g << '\t\t\t\tC.boot_handoff_request(if g_diag.reset_asked_remotely() { 1 } else { 0 })'
		g << '\t\t\t}'
	}
	g << '\t\t\tC.diag_sys_reset()'
	g << '\t\t}'
	return g
}

// diag_target_c_decls: the board's reset (boards/common/diag_board.c).
fn diag_target_c_decls(m Model) []string {
	if m.isotp_conns.len == 0 {
		return []string{}
	}
	mut g := ['', 'fn C.diag_sys_reset()', '', 'fn diag_now_us() u64 { // the clock comm/diag wire_drain bounds by',
		'\treturn C.board_now_us()', '}']
	if m.boot.on {
		// the bootloader's side of the handoff (boards/common/boot_handoff.c, the board's bootmap.h)
		g << 'fn C.boot_handoff_request(int)'
		g << 'fn C.boot_handoff_ok() int'
		g << 'fn C.boot_image_version() u32'
		g << 'fn C.boot_running(u64, u32) // the time, and how long the application must run for its start not to have failed (ms)'
	}
	if m.uds.ready != '' {
		// the readiness the comm thread keeps for the handoff and the doip thread (comm_glue.c)
		g << 'fn C.power_ready_set(int)'
		g << 'fn C.power_ready_get() int'
	}
	return g
}

// diag_target_globals: the connection and its request and response buffers (the node's
// max_message each) live in __global — too much for the comm thread's stack — bss-zero until
// diag_target_init.
fn diag_target_globals(m Model) []string {
	if m.isotp_conns.len == 0 {
		return []string{}
	}
	mm := m.isotp_conns[0].max_message
	mut g := ['\tg_diag diag.Connection // the diagnostic server on its ISO-TP connection (bss)',
		'\tg_diag_req [${mm}]u8 // its request buffer: [isotp] max_message',
		'\tg_diag_resp [${mm}]u8 // its response buffer']
	if auth_on(m) {
		g << '\tg_auth_keys udsauth.Keys // the 0x29 public keys per level (bss, set in diag_target_init)'
	}
	for sname in did_xup_sigs(m) {
		si := m.sig_of[sname] or { continue }
		g << '\tg_didx_${snake(sname)} [${sig_lanes(si) + 1}]u32 // ${sname}\'s up channel, the live DIDs\' reader: seq, lanes (xcore_poll_n)'
		if _ := io_index(m, sname) {
			g << '\tg_didx_${snake(sname)}_ever bool // a value has come from it (0x2F\'s notes)'
		}
	}
	if m.uds.ready in m.comm_ups {
		g << comm_up_state(m, m.uds.ready, '[uds] ready')
	}
	return g
}

// did_xup_sigs: the satellite signals live DIDs read — each from its wide up channel, with reader
// state of the refresh's own (REQ-PLACE-009)
fn did_xup_sigs(m Model) []string {
	mut out := []string{}
	for d in m.dids {
		if d.signal != '' && d.signal in m.xcore_xw_off && d.signal !in out {
			out << d.signal
		}
	}
	return out
}

// diag_target_init: configured before the loop. ECUReset is served and performed by the comm
// thread (diag_target_reset); CommunicationControl stays unserved (diag_unbuilt): nothing on the
// target gates its frames on it yet. The 0x27 failed-key state is wired to the NvM journal (which
// boot() mounted before the kernel) and restored from it before the first request: a non-zero count
// since a level's last correct key arms the delay from boot — neither a reset nor a power cycle
// between guesses buys anything (REQ-DIAG-033, REQ-DIAG-065).
fn diag_target_init(m Model) []string {
	if m.isotp_conns.len == 0 {
		return []string{}
	}
	mut g := conn_init_lines(m, m.isotp_conns[0], 'g_diag')
	g << '\tg_diag.owner_resets = true // the comm thread restarts the MCU (diag_target_reset)'
	if nvm_on(m) {
		g << '\tmut diag_reset_tries := 0 // passes a failed NvM flush has held a due reset'
	}
	if m.dids.any(it.signal != '') {
		g << '\tg_diag.refresh = diag_refresh_${snake(m.isotp_conns[0].name)}'
	}
	if io_controls(m).len > 0 {
		g << '\tg_diag.server.io_ok = diag_io_ok_v // 0x2F: the board\'s weak conditions seam'
	}
	if m.boot.on {
		g << boot_target_init(m)
	}
	if sa_levels(m) != 0 {
		// the RNG's clock is set up here, once, before the loop — never inside a request
		g << '\tC.diag_sa_init() // 0 = no RNG: every seed request is then refused'
		if auth_on(m) {
			// the TRNG draws the 0x29 challenge; there is no key to compare
			g << security_init_lines(m, 'g_diag.server', 'uds.SecurityOps{\n\t\tseed: diag_sa_seed_v\n\t}',
				'g_auth_keys')
		} else {
			key := if m.uds.security_key == 'reference' { 'uds.reference_key_ok' } else { 'diag_sa_key_v' }
			g << security_init_lines(m, 'g_diag.server', 'uds.SecurityOps{\n\t\tseed:   diag_sa_seed_v\n\t\tkey_ok: ${key}\n\t}',
				'')
		}
		if sa_persist_on(m) {
			g << '\tg_diag.server.sa_store = uds.SecurityStore{'
			g << '\t\tput:      nvm_store_put'
			g << '\t\tget:      nvm_store_get'
			g << '\t\tid:       u16(0x${m.sa_block_id.hex()}) // the 0x27 state\'s fixed block'
			g << '\t\tretry_us: u64(${m.nvm.min_write_ms}) * 1000 // a refused write waits the system floor'
			g << '\t}'
			g << '\tg_diag.server.restore_persisted_security() // a count runs on from boot'
		}
	}
	return g
}

// boot_target_init: a [boot] node's conditions seam (REQ-BOOT-015: the application may refuse the
// handoff, conditionsNotCorrect) and its image-version DID — the header sw_version of the image
// that is running, which the bootloader verified before it jumped (boot_image_version).
fn boot_target_init(m Model) []string {
	n := m.dids.len // validate_boot reserved the slot
	return [
		'\tg_diag.server.handoff_ok = boot_handoff_ok_v',
		'\tboot_ver := C.boot_image_version()',
		'\tg_diag.server.dids[${n}] = uds.Did{',
		'\t\tid:  u16(0x${handoff_did.hex()}) // the running image\'s sw_version ([boot])',
		'\t\tlen: 4',
		'\t}',
		'\tg_diag.server.dids[${n}].data[0] = u8(boot_ver >> 24)',
		'\tg_diag.server.dids[${n}].data[1] = u8(boot_ver >> 16)',
		'\tg_diag.server.dids[${n}].data[2] = u8(boot_ver >> 8)',
		'\tg_diag.server.dids[${n}].data[3] = u8(boot_ver)',
		'\tg_diag.server.ndid = ${n + 1}',
	]
}

// boot_well_ms: how long the application runs before its start counts as one that did not fail
// (REQ-BOOT-021). Longer where the watchdog waits longer to find that a thread never started.
const boot_well_ms = 10_000

// boot_running_lines: the comm thread's pass, for the boot manager's count of failed starts
fn boot_running_lines(m Model, ind string) []string {
	if !m.boot.on {
		return []string{}
	}
	// a second more than the watchdog waits for the first pass of the last thread, whose core may start later than this one
	found := m.watch.first_ms + 1000
	well := if found < boot_well_ms { boot_well_ms } else { found }
	return ['${ind}C.boot_running(C.board_now_us(), u32(${well})) // for the boot manager: this start has not failed so far']
}

// boot_target_fns: the conditions seam as the server calls it — the board's conditions, and with
// [uds] ready the readiness too (SYS-REQ-PWR-026); and the readiness as the doip thread asks it
fn boot_target_fns(m Model) []string {
	mut g := []string{}
	if m.boot.on {
		ok := if m.uds.ready != '' {
			'C.boot_handoff_ok() != 0 && C.power_ready_get() != 0'
		} else {
			'C.boot_handoff_ok() != 0'
		}
		g << ['', 'fn boot_handoff_ok_v() bool {', '\treturn ${ok}', '}']
	}
	if m.uds.ready != '' && m.doip.on {
		g << ['', 'fn power_ready_v() bool { // [uds] ready, for DoIP\'s diagnostic power mode',
			'\treturn C.power_ready_get() != 0', '}']
	}
	return g
}

// diag_target_housekeep: the top of every pass, before the drain; with [uds] ready, the readiness
// read from its cell (ready until an FB has published it: nothing has said otherwise).
fn diag_target_housekeep(m Model, ioc_idx map[string]int) []string {
	if m.isotp_conns.len == 0 {
		return []string{}
	}
	mut g := ['\t\tg_diag.housekeep(C.board_now_us())']
	if m.uds.ready in m.comm_ups {
		r := comm_up_var(m.uds.ready)
		si := m.sig_of[m.uds.ready] or { SigInfo{} }
		g << xup_state_lines(m, m.uds.ready, r, '\t\t')
		g << '\t\tC.power_ready_set(if ${r}[0] == 0 || ${field_value(si, si.val_field, r, 1)}${if si.val_type == 'bool' { '' } else { ' != 0' }} { 1 } else { 0 }) // [uds] ready: ${m.uds.ready}'
	} else if m.uds.ready != '' {
		cell := ioc_idx[m.uds.ready] or { panic('loom2v: [uds] ready "${m.uds.ready}" has no IOC cell') }
		g << [
			'\t\tmut uds_rdy := u32(0)',
			'\t\tmut uds_rdy_b := u32(0)',
			'\t\tC.power_ready_set(if C.ioc_get_ever(${cell}, &uds_rdy, &uds_rdy_b) == 0 || uds_rdy != 0 { 1 } else { 0 }) // [uds] ready: ${m.uds.ready}',
		]
	}
	return g
}

// uds_ready_refusal: why [uds] ready cannot be read as the node is configured, if it cannot
fn uds_ready_refusal(m Model, fbs []FbRW, p PartMap) ?string {
	name := m.uds.ready
	pre := 'loom2v: [uds] ready "${name}"'
	if !m.target.threadx {
		return '${pre} is read on a [target] kind="threadx" node only — its comm thread reads it'
	}
	if m.isotp_conns.len == 0 {
		return '${pre} needs the diagnostic server ([isotp]) — nothing reads it otherwise'
	}
	if !m.boot.on && !m.doip.on {
		return '${pre} gates the programming handoff ([boot]) and DoIP\'s diagnostic power mode ([doip]), and this node has neither'
	}
	if name == m.nm.demand {
		return '${pre} is also [nm] demand — each needs a signal of its own'
	}
	if m.io_points.any(it.name == name) {
		return '${pre} is an io point — its cell is the io thread\'s to read, and a cell has one reader'
	}
	si := m.sig_of[name] or { return '${pre} is not a signal of this node' }
	on_satellite := name in m.comm_ups
	// a satellite's is not `local` where an FB on the comm thread's core reads it too
	internal := if on_satellite { !si.external } else { si.local && !si.remote }
	if !internal || si.persist != '' || si.fields.len != 1
		|| (did_value_width(si.val_type) or { 8 }) > 4 {
		return '${pre} must be a node-internal signal, not persisted, of one field, a bool or an integer of at most 32 bits'
	}
	if !on_satellite && !one_owner_thread_writes(fbs, p, name) {
		return '${pre} must be written by FBs of one thread — its cell has one producer'
	}
	return none
}

// diag_target_rx_arm: the connection's share of the drain. A request is served where it completes
// and the drain goes on — frames the gateway forwards are not held a pass for a diagnostic
// request — and the reception gate is re-sampled at once, so a 0x28 answered now gates the frames
// queued behind it (a functional request is served on arrival, inside on_frame). In bus sleep
// nothing reaches the server: it could not answer; once served, a request holds the network up
// (diag_target_nm_hold).
fn diag_target_rx_arm(m Model) []string {
	if m.isotp_conns.len == 0 {
		return []string{}
	}
	ind := if m.nm.on { '\t\t\t\t' } else { '\t\t\t' }
	resample := rx_target_resample(m, ind + '\t\t')
	mut out := []string{}
	if m.nm.on {
		out << '\t\t\tif g_nm.awake() {'
	}
	out << '${ind}match g_diag.on_frame(C.board_now_us(), rx) {'
	out << '${ind}\t.request {'
	out << '${ind}\t\tg_diag.serve()'
	out << resample
	out << '${ind}\t}'
	if m.isotp_conns[0].functional_id != 0 && resample.len > 0 {
		out << '${ind}\t.served {'
		out << resample
		out << '${ind}\t}'
	}
	out << '${ind}\telse {}'
	out << '${ind}}'
	if m.nm.on {
		out << '\t\t\t}'
	}
	return out
}

// diag_target_nm_hold: before the NM tick, so a request served this pass keeps the network up
// before NM can decide to sleep — including out of prepare_bus_sleep.
fn diag_target_nm_hold(m Model) []string {
	if m.isotp_conns.len == 0 || !m.nm.on {
		return []string{}
	}
	return ['\t\tg_nm.hold(t1, g_diag.active()) // a diagnostic exchange or session keeps the bus up']
}

// diag_engaged_pub: [uds] engaged — the passes the diagnostic server has been engaged, counted, and
// whether it is engaged now, to its cell (`cell`, -1 for none).
fn diag_engaged_pub(m Model, cell int) []string {
	if cell < 0 || m.isotp_conns.len == 0 {
		return []string{}
	}
	return [
		'\t\tC.ioc_pub(${cell}, g_diag.count_engaged(), if g_diag.engaged() { u32(1) } else { u32(0) }) // [uds] engaged: ${m.uds.engaged}',
	]
}

// diag_target_produce: the answer in flight, tx_ready-gated like every producer, and ahead of all of
// them (telemetry, COM, trace, shell) — an answer is a few frames a tester is timing, and a Tx FIFO
// kept full by periodic traffic must not strand it. A frame
// the channel refuses aborts the transfer; the tester retries. NM cannot sleep under it: the
// connection holds the network while active (diag_target_nm_hold).
fn diag_target_produce(m Model) []string {
	if m.isotp_conns.len == 0 {
		return []string{}
	}
	// comm/diag pump: the one rule the bootloader's serve step uses too
	if m.nm.on {
		return ['\t\tif nm_up {', '\t\t\tg_diag.pump(t1, mut ch)', '\t\t}']
	}
	return ['\t\tg_diag.pump(t1, mut ch)']
}

// diag_did_answer_len: the bytes DID d's record is answered at — its did_len, or the saturation
// count's u32
fn diag_did_answer_len(m Model, d DidCfg) int {
	return if d.tx_saturations { 4 } else { did_len(m, d) }
}

// diag_message_need: the longest message the node's diagnostic server must send or receive whole
// that its configuration determines, and which message that is — a DID's 0x22 answer (and the
// 0x2E request writing it, the same length), the DTC list (0x19 02 / 0A), a DTC's snapshot (0x19
// 04) and extended data (0x19 06). The lengths come from the helpers beside the writers (comm/uds,
// comm/fault), pinned against their bytes there. A multi-DID 0x22 is not here: it is bounded at run
// time, answered responseTooLong past the maximum. (The bootloader's 0x29 proof is validate_boot's.)
fn diag_message_need(m Model) (int, string) {
	mut need := 0
	mut what := ''
	for d in m.dids {
		n := uds.did_answer_len(diag_did_answer_len(m, d))
		if n > need {
			need = n
			what = '[[did]] 0x${d.id.hex()}\'s 0x22 answer' + if d.writable { ' and 0x2E request' } else { '' }
		}
	}
	if auth_on(m) {
		// the 0x29 messages exchanged whole: the 06 proof request (88 bytes) is the longest — the 05
		// answer carrying the challenge is 55, the 06 answer 21
		if uds.auth_proof_req_len > need {
			need = uds.auth_proof_req_len
			what = 'the 0x29 proof request (Authentication, [uds] access = "authentication")'
		}
	}
	if m.faults.len > 0 {
		n := uds.dtc_list_len(m.faults.len)
		if n > need {
			need = n
			what = 'the DTC list (0x19 02 / 0A) of ${m.faults.len} [[fault]]s'
		}
		for f in m.faults {
			if f.freeze.len == 0 {
				continue
			}
			lens := fault_freeze_lens(m, f)
			mut data := 0
			for l in lens {
				data += l
			}
			sn := uds.snapshot_answer_len(fault.snapshot_body_len(lens.len, data))
			if sn > need {
				need = sn
				what = '[[fault]] "${f.name}"\'s snapshot (0x19 04)'
			}
		}
		en := fault.extended_answer_len()
		if en > need {
			need = en
			what = 'a DTC\'s extended data (0x19 06)'
		}
	}
	return need, what
}

// validate_max_message: the node's maximum message length holds every message its server must
// exchange whole (REQ-CAN-TP-022) — refused, naming the message, rather than answered
// responseTooLong or refused with FC.OVFLW at run time.
fn validate_max_message(m Model) {
	if m.isotp_conns.len == 0 {
		return
	}
	mm := m.isotp_conns[0].max_message
	need, what := diag_message_need(m)
	if need > mm {
		panic('loom2v: [isotp] max_message = ${mm} cannot hold ${what}: ${need} bytes (REQ-CAN-TP-022)')
	}
}
