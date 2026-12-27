// ecumodel — the shared ecu.toml helpers + partition/thread/fb VALIDATION rules. loom2v (the
// generator) and ecucheck (the up-front validator) both call `validate()`, so the cross-field
// rules can't drift between the gate and the generator (they had, twice, when duplicated).
//
// `validate()` collects EVERY structural error (empty slice = valid) with tool-neutral
// messages: ecucheck reports them; loom2v panics if any (then builds its maps assuming valid
// input). The rules encoded here are exactly loom2v's current capabilities:
//   - every partition has a `name` (a valid identifier) and >=1 [[partition.thread]];
//   - thread names are GLOBALLY unique (so an fb names one and its partition is derived);
//   - at most FOUR threads per partition (one scheduler + TCB/stack + load slot per thread);
//   - every fb has a unique `name` and a `thread` that resolves to a declared thread;
//   - every handler has exactly one trigger, `period_ms` or `on = "<queued signal>"` (`irq` is
//     reserved, not generated yet).
module ecumodel

import toml
import tools.cfgschema
import tools.candb

// toml_arr returns the array of tables under `key`, or empty when the key is absent — so an
// ecu.toml that omits an optional section doesn't phantom-iterate a single empty entry.
pub fn toml_arr(doc toml.Doc, key string) []toml.Any {
	if v := doc.value_opt(key) {
		return v.array()
	}
	return []toml.Any{}
}

// ident_ok reports whether s is a safe name — [A-Za-z_][A-Za-z0-9_]* — for both V codegen
// (names become struct/field identifiers) and the manifest CSV (a comma/space corrupts a row).
pub fn ident_ok(s string) bool {
	if s == '' {
		return false
	}
	for i, c in s {
		alpha := (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || c == `_`
		if i == 0 {
			if !alpha {
				return false
			}
		} else if !(alpha || (c >= `0` && c <= `9`)) {
			return false
		}
	}
	return true
}

fn str_of(m map[string]toml.Any, key string) string {
	if v := m[key] {
		if v is string {
			return v
		}
	}
	return ''
}

fn arr_of(m map[string]toml.Any, key string) []toml.Any {
	if v := m[key] {
		if v is []toml.Any {
			return v
		}
	}
	return []toml.Any{}
}

// validate returns every partition/thread/fb/handler structural error (empty = valid).
pub fn validate(doc toml.Doc) []string {
	mut errs := []string{}
	mut part_names := map[string]bool{}
	mut part_core := map[string]int{} // partition -> core index (for cross-core transport rules)
	mut thread_part := map[string]string{} // thread -> partition (globally unique)
	mut fb_names := map[string]bool{}
	mut fb_scope := snake_scope('fb')

	for p in toml_arr(doc, 'partition') {
		pm := p.as_map()
		pname := str_of(pm, 'name')
		if 'name' !in pm {
			errs << 'a [[partition]] is missing `name`'
		} else if !ident_ok(pname) {
			errs << 'partition name "${pname}" is not a valid identifier ([A-Za-z_][A-Za-z0-9_]*)'
		} else if pname in part_names {
			errs << 'duplicate partition name "${pname}" — partition names must be unique'
		} else {
			part_names[pname] = true
			part_core[pname] = int((pm['core'] or { toml.Any(0) }).int())
		}
		// core is required — omitting it would silently pin the partition to core 0 (loom2v
		// and cfg2v default to 0), emitting the wrong partition table / manifest.
		if 'core' !in pm {
			errs << 'partition "${pname}" is missing `core` (the core index it is pinned to)'
		}
		mut nthreads := 0
		for t in arr_of(pm, 'thread') {
			nthreads++
			tm := t.as_map()
			tname := str_of(tm, 'name')
			if 'name' !in tm {
				errs << 'partition "${pname}" has a [[partition.thread]] missing `name`'
			} else if !ident_ok(tname) {
				errs << 'thread name "${tname}" (partition "${pname}") is not a valid identifier'
			} else if tname in thread_part {
				errs << 'duplicate thread name "${tname}" — thread names must be globally unique (already in partition "${thread_part[tname]}")'
			} else {
				thread_part[tname] = pname
			}
		}
		if nthreads == 0 {
			errs << 'partition "${pname}" declares no [[partition.thread]] — every partition needs at least one thread'
		} else if nthreads > 4 {
			errs << 'partition "${pname}" declares ${nthreads} threads — at most 4 are generated (one scheduler per thread; static TCB/stack + a load slot each)'
		}
	}

	for c in toml_arr(doc, 'fb') {
		cm := c.as_map()
		fbname := str_of(cm, 'name')
		if 'name' !in cm {
			errs << 'a [[fb]] is missing `name`'
		} else if !pascal_ok(fbname) {
			errs << 'fb name "${fbname}" is not PascalCase ([A-Z][A-Za-z0-9]*) — the one spelling a config name takes'
		} else if e := fb_scope.add(fbname) {
			errs << e
		} else {
			fb_names[fbname] = true
		}
		thr := str_of(cm, 'thread')
		if 'thread' !in cm {
			errs << 'fb "${fbname}" is missing `thread` (thread = "<a globally-unique [[partition.thread]] name>")'
		} else if thr !in thread_part {
			errs << 'fb "${fbname}" names unknown thread "${thr}" (no [[partition.thread]] with that name)'
		}
		mut nhandlers := 0
		for h in arr_of(cm, 'handler') {
			nhandlers++
			hm := h.as_map()
			hname := str_of(hm, 'name')
			if 'name' !in hm {
				errs << 'fb "${fbname}" has a [[fb.handler]] missing `name`'
			} else if !ident_ok(hname) {
				errs << 'fb "${fbname}" handler name "${hname}" is not a valid identifier'
			}
			has_period := 'period_ms' in hm
			has_irq := 'irq' in hm
			has_on := 'on' in hm
			if has_irq {
				errs << 'fb "${fbname}" handler "${hname}": irq-triggered handlers are not generated yet (reserved trigger); use period_ms'
			} else if has_period && has_on {
				errs << 'fb "${fbname}" handler "${hname}" has two triggers, period_ms and on — a handler has one; split it'
			} else if has_on && handler_on(hm) == '' {
				errs << 'fb "${fbname}" handler "${hname}": on = "" names no signal'
			} else if !has_period && !has_on {
				errs << 'fb "${fbname}" handler "${hname}" needs a trigger — period_ms, or on = "<a queued signal>"'
			}
		}
		// an fb with no handler is never scheduled (no sched.every, no manifest row) — reject
		// it rather than silently emit a dead fb.
		if nhandlers == 0 {
			errs << 'fb "${fbname}" has no [[fb.handler]] — an fb needs at least one handler'
		}
	}

	errs << validate_services(doc, mut fb_scope)
	errs << validate_watchdog(doc)

	// [io] — physical IO points (docs/io.md). The reserved-name rule is load-bearing:
	// an endpoint that matches no bus silently becomes a phantom partition in the
	// generator, so "io" must be impossible to shadow. NOTE: this section must stay
	// BEFORE [trace] — trace's disabled-path returns early.
	mut bus_names := map[string]bool{}
	mut bus_scope := snake_scope('bus')
	if bv := doc.value_opt('bus') {
		for bname, _ in bv.as_map() {
			bus_names[bname] = true
			if e := bus_scope.add(bname) {
				errs << e
			}
		}
	}
	errs << validate_signal_names(doc, bus_names)
	errs << validate_signal_field_types(doc)
	errs << validate_signal_sizes(doc)
	for reserved_holder in ['partition', 'thread', 'bus'] {
		names := match reserved_holder {
			'partition' { part_names.keys() }
			'thread' { thread_part.keys() }
			else { bus_names.keys() }
		}

		if 'io' in names {
			errs << 'a ${reserved_holder} is named "io" — reserved endpoint name (io points, docs/io.md)'
		}
	}
	// every signal's endpoints, as written or derived from the FBs (endpoints.v, REQ-INV-007)
	ends, end_errs := signal_endpoints(doc)
	errs << end_errs
	errs << validate_queues(doc, ends, bus_names)
	errs << validate_io(doc, ends, part_names, thread_part, bus_names)

	// [someip] / eth buses — must also stay BEFORE [trace] (early return below).
	errs << validate_someip(doc, ends, part_names, thread_part, bus_names)

	// the removed [[signal]] transport (cells.v). Must stay BEFORE [trace].
	errs << transport_errors(doc)

	// [bulk] — bulk transport pools (docs/bulk-transport.md). Must stay BEFORE [trace].
	errs << validate_bulk(doc, part_names, thread_part, part_core)
	errs << validate_pool_events(doc)

	// [isotp] / [uds] — the diagnostic layout. Must stay BEFORE [trace].
	errs << validate_diag_layout(doc)

	// [trace] — the runtime-observability block loom2v generates the trace wiring from. Validate
	// the enums loom2v switches on (level, mode), the numeric ranges (pre_pct, buffer_records),
	// and the CAN channel the traffic binds to. Frame ids are handled by loom2v (see below).
	if tr := doc.value_opt('trace') {
		trm := tr.as_map()
		// A [trace] block is active unless explicitly disabled — so it can be turned off (no bus
		// needed) without deleting the block. Disabled: nothing to validate (this is the last
		// section, so returning here skips only [trace]'s rules).
		if !(trm['enabled'] or { toml.Any(true) }).bool() {
			return errs
		}
		mut buses := map[string]bool{}
		if bv := doc.value_opt('bus') {
			for bname, _ in bv.as_map() {
				buses[bname] = true
			}
		}
		// The cmd/rsp + dump ride a CAN channel: `trace.bus`, or `[telemetry].bus` by default.
		// Whichever applies must resolve to a declared [bus.X], else the traffic has no bus.
		mut tbus := str_of(trm, 'bus')
		mut bus_src := 'trace.bus'
		if 'bus' !in trm {
			bus_src = '[telemetry].bus (default)'
			if telem := doc.value_opt('telemetry') {
				tbus = str_of(telem.as_map(), 'bus')
			}
		}
		if tbus == '' {
			errs << '[trace] has no bus — set trace.bus (or [telemetry].bus) to a declared [bus.X]'
		} else if tbus !in buses {
			errs << '[trace] bus "${tbus}" from ${bus_src} is not a declared [bus.${tbus}]'
		}
		if 'level' in trm {
			lvl := str_of(trm, 'level')
			levels := cfgschema.ecu.key('trace', 'level').choices
			if lvl !in levels {
				errs << '[trace] level "${lvl}" is invalid (${levels.join(' | ')})'
			}
		}
		if 'mode' in trm {
			md := str_of(trm, 'mode')
			modes := cfgschema.ecu.key('trace', 'mode').choices
			if md !in modes {
				errs << '[trace] mode "${md}" is invalid (${modes.join(' | ')})'
			}
		}
		// pre_pct/buffer_records: only range-check actual integers. .i64() returns 0 for a
		// non-numeric value, so a string like "150" would slip through when loom2v calls
		// validate() without ecucheck's type pass first — check the type here too.
		if v := trm['pre_pct'] {
			pk := cfgschema.ecu.key('trace', 'pre_pct')
			if v is i64 {
				if !pk.in_range(v) {
					errs << '[trace] pre_pct ${v} out of range (${pk.min}..${pk.max})'
				}
			} else {
				errs << '[trace] pre_pct must be an integer (${pk.min}..${pk.max})'
			}
		}
		if v := trm['push_ms'] {
			if v is i64 {
				if !cfgschema.ecu.key('trace', 'push_ms').in_range(v) {
					errs << '[trace] push_ms ${v} must be >= ${cfgschema.ecu.key('trace', 'push_ms').min} (0 disables the HandlerStat heartbeat)'
				}
			} else {
				errs << '[trace] push_ms must be an integer (0 = off)'
			}
		}
		if v := trm['buffer_records'] {
			// The dump streams the window as MULTIPLE self-describing blocks (each ~one
			// transport payload, header more-flag until the last), so the ring is no longer
			// capped by a single payload. The bound left is memory sanity — 4096 records is
			// 32 KB of ring — and the ThreadX exec-hook path also can't snapshot more than
			// the recorder's RING_CAP (256 in trace_hooks.c).
			bk := cfgschema.ecu.key('trace', 'buffer_records')
			if v is i64 {
				if !bk.in_range(v) {
					errs << '[trace] buffer_records ${v} out of range (${bk.min}..${bk.max} — the dump is multi-block; ${bk.max} records = ${bk.max * 8 / 1024} KB of ring)'
				}
			} else {
				errs << '[trace] buffer_records must be an integer (${bk.min}..${bk.max})'
			}
		}
		// Frame ids (cmd_id/rsp_id/stat_id/record_id/dump_fc_id) are each either a literal CAN id
		// (used as-is — allocating a non-colliding id is the author's responsibility) or the name
		// of a message in bus.dbc. The name case is resolved + checked-to-exist by loom2v, which
		// loads the DBC; this validator doesn't, so it does not police the ids here.

		// trigger: only "overrun" is generated today. Any other/misspelled source would silently
		// produce a capture that never freezes, so reject it. "overrun" needs a positive budget_us
		// (else the ring never freezes and a dump has nothing to read).
		if tg := trm['trigger'] {
			tgm := tg.as_map()
			src := str_of(tgm, 'source')
			if src == '' {
				errs << '[trace] trigger table has no source — set source = "overrun", or omit the whole [trace.trigger] table for no trigger'
			} else if src !in cfgschema.ecu.key('trigger', 'source').choices {
				errs << '[trace] trigger source "${src}" is not supported (only "overrun" is generated today)'
			} else {
				b := tgm['budget_us'] or { toml.Any(0) }
				if b !is i64 || !cfgschema.ecu.key('trigger', 'budget_us').in_range(b.i64()) {
					errs << '[trace] trigger source "overrun" needs a positive budget_us (µs a handler may run before the ring freezes)'
				}
			}
		}
	}
	return errs
}

// scalar_width returns the wire width of a fixed-width scalar field type, or 0
// for anything else (a string has no fixed natural width, and heap-shaped types
// violate no-alloc in generated code; an array is names.v's field_width).
fn scalar_width(t string) int {
	return match t {
		'bool', 'u8', 'i8' { 1 }
		'u16', 'i16' { 2 }
		'u32', 'i32', 'f32' { 4 }
		'u64', 'i64', 'f64' { 8 }
		else { 0 }
	}
}

// group_problem says why s is not the multicast group of an event, '' when it is one: an address:port
// as a peer's, its address in 224.0.0.0/4 and outside 224.0.0.0/24, which is the routers' own (RFC
// 5771) and which a switch floods whoever joined. Groups are compared as text, here and in sysmodel,
// so a group has one spelling.
pub fn group_problem(s string) string {
	if !peer_ok(s) {
		return 'must be an address:port pair with a valid port (1..65535)'
	}
	octets := s.all_before(':').split('.').map(it.int())
	if s != '${octets.map(it.str()).join('.')}:${s.all_after(':').int()}' {
		return 'is written with a leading zero'
	}
	if octets[0] < 224 || octets[0] > 239 {
		return 'is not a multicast address (224.0.0.0 to 239.255.255.255; 239.x.y.z is the range for private use)'
	}
	if octets[0] == 224 && octets[1] == 0 && octets[2] == 0 {
		return 'is in 224.0.0.0/24, which is reserved for routing protocols (239.x.y.z is the range for private use)'
	}
	return ''
}

// group_max is how many groups a node can be in: NetX's table (NX_MAX_MULTICAST_GROUPS), and the
// PC's driver keeps to it (driver/eth/eth_udp.c).
pub const group_max = 7

// peer_ok reports whether s parses as an IPv4 address:port pair — narrowing
// and resolution happen in socket setup, so a bad peer must fail the build
// instead. IPv4 dotted-quad only: the static NetX path takes an IP, not a
// name (hostname support is a host-sim nicety to add if ever needed).
fn peer_ok(s string) bool {
	mut colon := -1
	for i, c in s {
		if c == `:` {
			colon = i
		}
	}
	if colon < 1 || colon == s.len - 1 {
		return false
	}
	port_str := s[colon + 1..]
	for c in port_str {
		if c < `0` || c > `9` {
			return false
		}
	}
	port := port_str.i64()
	if port < 1 || port > 65535 {
		return false
	}
	octets := s[..colon].split('.')
	if octets.len != 4 {
		return false
	}
	for o in octets {
		if o.len < 1 || o.len > 3 {
			return false
		}
		for c in o {
			if c < `0` || c > `9` {
				return false
			}
		}
		if o.i64() > 255 {
			return false
		}
	}
	return true
}

// EthLayoutCell is one derived-layout cell of an eth frame (docs/someip.md).
// The canonical order — signals in list order, fields NAME-SORTED, LE, natural
// widths, byte-aligned — is derived HERE, the single source of truth for the
// loom2v codec, sigmap's provenance table, and the trace manifest the host
// oracle decodes from.
pub struct EthLayoutCell {
pub:
	frame  string
	id     int
	sig    string
	field  string
	offset int
	width  int // of the whole field: an array's elements lie one after another, in index order
	typ    string
}

// bus_fd: whether [bus.<bus>] is CAN-FD (`fd = true`); a bus or key absent reads false. The ONE
// reading of that key: cfg2v's `<bus>_fd` constants (how a host node's channels are opened),
// loom2v (the comm thread's channel, a gateway's route buses, the bootloader's BOOT_CAN_FD, and
// what a frame on the bus may be — a route's frame lengths, a tx_dl above 8) and sysmodel (a
// member's bus against the system's) all ask it here, so no generated code can send a long frame
// on a channel another tool opened classic.
pub fn bus_fd(doc toml.Doc, bus string) bool {
	bv := doc.value_opt('bus') or { return false }
	bc := bv.as_map()[bus] or { return false }
	return (bc.as_map()['fd'] or { toml.Any(false) }).bool()
}

// eth_bus_of returns the (single, ecucheck-enforced) kind = "eth" bus, or ''.
pub fn eth_bus_of(doc toml.Doc) string {
	if bv := doc.value_opt('bus') {
		for bname, bcfg in bv.as_map() {
			if str_of(bcfg.as_map(), 'kind') == 'eth' {
				return bname
			}
		}
	}
	return ''
}

// eth_layouts derives every eth frame's canonical payload layout. Invalid
// pieces (unknown signals, non-scalar fields) contribute nothing — the
// validator reports them; this derivation serves the already-valid config.
pub fn eth_layouts(doc toml.Doc) []EthLayoutCell {
	eth := eth_bus_of(doc)
	mut out := []EthLayoutCell{}
	if eth == '' {
		return out
	}
	mut sig_fields := map[string]map[string]string{}
	for sg in toml_arr(doc, 'signal') {
		sm := sg.as_map()
		received := str_of(sm, 'from') == eth
		mut fields := map[string]string{}
		if f := sm['fields'] {
			for fname, ftyp in f.as_map() {
				// a received signal's `lost` is the bridge's E2E count, never on the wire
				// (its `status` has no wire width and is skipped below anyway)
				if received && fname == 'lost' {
					continue
				}
				fields[fname] = ftyp.string()
			}
		}
		sig_fields[str_of(sm, 'name')] = fields.clone()
	}
	for f in toml_arr(doc, 'frame') {
		fm := f.as_map()
		if str_of(fm, 'bus') != eth {
			continue
		}
		fname := str_of(fm, 'name')
		fid := int((fm['id'] or { toml.Any(0) }).int())
		mut off := 0
		for sv in arr_of(fm, 'signals') {
			sname := sv.string()
			if sname !in sig_fields {
				continue
			}
			fields := sig_fields[sname].clone()
			mut fnames := fields.keys()
			fnames.sort()
			for fn_ in fnames {
				w := field_width(fields[fn_])
				if w == 0 {
					continue
				}
				out << EthLayoutCell{
					frame:  fname
					id:     fid
					sig:    sname
					field:  fn_
					offset: off
					width:  w
					typ:    fields[fn_]
				}
				off += w
			}
		}
	}
	return out
}

// validate_someip checks the eth bus + [someip] + eth [[frame]] rules
// (docs/someip.md): one eth bus per image, the [someip]/eth-traffic pairing,
// event-class ids unique across bindings, the signals list with its canonical
// fixed-width layout, one direction per frame, and the payload's bounds
// (names.v event_max, and e2e_event_max with a trailer).
fn validate_someip(doc toml.Doc, ends map[string]SigEnds, part_names map[string]bool, thread_part map[string]string, bus_names map[string]bool) []string {
	mut errs := []string{}
	mut eth_buses := []string{}
	if bv := doc.value_opt('bus') {
		for bname, btbl in bv.as_map() {
			kind := str_of(btbl.as_map(), 'kind')
			kinds := cfgschema.ecu.key('bus', 'kind').choices
			if kind != '' && kind !in kinds {
				errs << 'bus "${bname}" kind "${kind}" is invalid (${kinds.join(' | ')})'
			} else if kind == 'eth' {
				eth_buses << bname
			}
		}
	}
	if eth_buses.len > 1 {
		errs << '${eth_buses.len} eth buses declared (${eth_buses.join(', ')}) — one eth bus per image (docs/someip.md; a keyed [someip.<bus>] is the later generalisation)'
	}
	eth := if eth_buses.len == 1 { eth_buses[0] } else { '' }

	// signals by name, for direction/shape checks
	mut sig_from := map[string]string{}
	mut sig_to := map[string]string{}
	mut sig_size := map[string]int{}
	mut sig_badfield := map[string]string{}
	for sg in toml_arr(doc, 'signal') {
		sm := sg.as_map()
		sname := str_of(sm, 'name')
		sig_from[sname] = (ends[sname] or { SigEnds{} }).from
		sig_to[sname] = (ends[sname] or { SigEnds{} }).to
		if f := sm['fields'] {
			mut size := 0
			for fname, ftyp in f.as_map() {
				// a received signal's `status` is the bridge's RxStatus (a u8 enum): in the struct,
				// never on the wire — the layout skips it like any field with no wire width
				if eth != '' && fname == 'status' && ftyp.string() == 'RxStatus' && sig_from[sname] == eth {
					continue
				}
				// ...and its `lost` (u16/u32): the bridge's E2E count, in the struct, never on the wire
				if eth != '' && fname == 'lost' && sig_from[sname] == eth && ftyp.string() in ['u16', 'u32'] {
					continue
				}
				w := field_width(ftyp.string())
				if w == 0 {
					sig_badfield[sname] = '${fname} "${ftyp.string()}"'
					continue
				}
				size += w
			}
			sig_size[sname] = size
		}
	}

	// FB reads/writes fan-in per signal (the io validator's pattern): the eth
	// channel topology must stay SPSC — the bridge owns one side, so extra or
	// wrong-side or wrong-partition accessors are config errors, not surprises.
	// SPSC counts execution CONTEXTS, not handler references: two handlers on
	// one Loom thread publish serially (race-free), so track the set of
	// distinct THREADS touching each signal.
	mut reader_threads := map[string]map[string]bool{}
	mut writer_threads := map[string]map[string]bool{}
	for c in app_units(doc) {
		cm := c.as_map()
		fb_thread := str_of(cm, 'thread')
		for h in arr_of(cm, 'handler') {
			hm := h.as_map()
			for r in arr_of(hm, 'reads') {
				reader_threads[r.string()][fb_thread] = true
			}
			for w in arr_of(hm, 'writes') {
				writer_threads[w.string()][fb_thread] = true
			}
		}
	}

	mut frame_scope := snake_scope('eth frame') // names become generated consts/pack fns
	mut seen_ids := map[i64]string{} // event id -> frame (unique across bindings)
	mut sig_frame := map[string]string{} // signal -> frame (a signal rides one frame)
	mut n_eth_frames := 0
	mut rx_groups := map[string]string{} // the groups this node joins -> an event that arrives on it
	for f in toml_arr(doc, 'frame') {
		fm := f.as_map()
		if eth == '' || str_of(fm, 'bus') != eth {
			// on a CAN bus the eth-frame keys are silently ignored by loom2v
			// (identity/layout come from the DBC) — reject them loud instead
			if 'id' in fm || 'signals' in fm || 'peer' in fm || 'group' in fm || 'pool' in fm {
				errs << 'frame "${str_of(fm, 'name')}" is not on an eth bus but declares eth-frame keys (`id`/`signals`/`peer`/`group`/`pool`) — CAN identity and layout come from the DBC, and a CAN bus has no peer'
			}
			continue
		}
		n_eth_frames++
		fname := str_of(fm, 'name')
		// the name reaches generated identifiers AND unquoted manifest CSV rows; an eth frame
		// has no DBC, so the name is ours and takes the one spelling
		if !pascal_ok(fname) {
			errs << 'eth frame name "${fname}" is not PascalCase ([A-Z][A-Za-z0-9]*) — it becomes generated code names and manifest CSV cells'
			continue
		}
		if e := frame_scope.add(fname) {
			errs << e
			continue
		}
		if v := fm['id'] {
			if v is i64 {
				if !cfgschema.ecu.key('frame', 'id').in_range(v) { // the SOME/IP event-id range
					errs << 'eth frame "${fname}" id 0x${v.hex()} is not an event id — signal frames are events (bit 15 set: 0x8000..0xFFFF); methods are module-bound and arrive with the RPC phase'
				} else if v in seen_ids {
					errs << 'eth frame "${fname}" reuses event id 0x${v.hex()} (already bound by "${seen_ids[v]}") — ids are unique across all bindings'
				} else {
					seen_ids[v] = fname
				}
			} else {
				errs << 'eth frame "${fname}" id must be an integer event id'
			}
		} else {
			errs << 'eth frame "${fname}" is missing `id` (the SOME/IP event id, 0x8000..0xFFFF)'
		}
		// the event's own static endpoint — where a tx event goes, the one source an rx event is
		// accepted from — when it is not [someip].peer (a member of a larger segment, docs/someip.md)
		if 'peer' in fm && !peer_ok(str_of(fm, 'peer')) {
			errs << 'eth frame "${fname}" peer "${str_of(fm, 'peer')}" must be an address:port pair with a valid port (1..65535)'
		}
		group := str_of(fm, 'group')
		if 'group' in fm {
			why := group_problem(group)
			if why != '' {
				errs << 'eth frame "${fname}" group "${group}" ${why}'
			}
		}
		if 'pool' in fm {
			errs << pool_event_rules(doc, fm)
			if 'group' in fm && pool_event_end(doc, str_of(fm, 'pool')) == 'producer' {
				rx_groups[group] = fname
			}
			continue
		}
		sigs := arr_of(fm, 'signals')
		if sigs.len == 0 {
			errs << 'eth frame "${fname}" needs a non-empty `signals` list, or a `pool` — membership and the derived layout come from it (docs/someip.md; module frames bind through their module block instead)'
			continue
		}
		mut ntx := 0
		mut nrx := 0
		mut size := 0
		for s in sigs {
			sname := s.string()
			if sname !in sig_from {
				errs << 'eth frame "${fname}" lists unknown signal "${sname}"'
				continue
			}
			if sname in sig_frame {
				errs << 'signal "${sname}" rides two eth frames ("${sig_frame[sname]}" and "${fname}") — a signal rides exactly one frame'
			} else {
				sig_frame[sname] = fname
			}
			if sig_from[sname] == eth && sig_to[sname] == eth {
				errs << 'signal "${sname}" names eth bus "${eth}" on BOTH sides — a signal has the bus on exactly one side (the bridge cannot hold both channel roles: SPSC)'
			} else if sig_to[sname] == eth {
				ntx++
				// SPSC ownership, tx: the app side produces, the bridge consumes.
				mut other := sig_from[sname]
				if other in bus_names {
					errs << 'signal "${sname}": the non-eth side is bus "${other}" — an eth signal passes through the application, never bus-to-bus'
				} else {
					if other in thread_part {
						other = thread_part[other]
					} else if other !in part_names {
						errs << 'signal "${sname}": endpoint "${other}" is not a declared partition or thread'
						other = ''
					}
					wthreads := (writer_threads[sname] or {
						map[string]bool{}
					}).keys()
					if wthreads.len > 1 {
						errs << 'eth tx signal "${sname}" is written from ${wthreads.len} execution contexts (threads ${wthreads.join(', ')}) — one producing context per SPSC channel'
					} else if wthreads.len == 1 && other != '' && (thread_part[wthreads[0]] or {
						''
					}) != other {
						errs << 'eth tx signal "${sname}" is written from partition "${thread_part[wthreads[0]] or {
							'?'
						}}" but declares endpoint "${other}" — the writer must live in the declared partition'
					} else if wthreads.len == 0 && other != '' {
						// the io output rule: zero writers behind a valid-looking
						// config is a channel that never publishes — fail loud
						errs << 'eth tx signal "${sname}" has no writing handler — the frame would only ever carry init values (io output rule: exactly one producing context)'
					}
					if (reader_threads[sname] or {
						map[string]bool{}
					}).len > 0 {
						errs << 'eth tx signal "${sname}" appears in a handler\'s reads — the bridge owns that channel side (single-reader transport)'
					}
				}
			} else if sig_from[sname] == eth {
				nrx++
				// SPSC ownership, rx: the bridge produces, the app side consumes.
				mut other := sig_to[sname]
				if other in bus_names {
					errs << 'signal "${sname}": the non-eth side is bus "${other}" — an eth signal passes through the application, never bus-to-bus'
				} else {
					if other in thread_part {
						other = thread_part[other]
					} else if other !in part_names {
						errs << 'signal "${sname}": endpoint "${other}" is not a declared partition or thread'
						other = ''
					}
					rthreads := (reader_threads[sname] or {
						map[string]bool{}
					}).keys()
					if rthreads.len > 1 {
						errs << 'eth rx signal "${sname}" is read from ${rthreads.len} execution contexts (threads ${rthreads.join(', ')}) — the channel is single-reader'
					} else if rthreads.len == 1 && other != '' && (thread_part[rthreads[0]] or {
						''
					}) != other {
						errs << 'eth rx signal "${sname}" is read from partition "${thread_part[rthreads[0]] or {
							'?'
						}}" but declares endpoint "${other}" — the reader must live in the declared partition'
					} else if rthreads.len == 0 && other != '' {
						// the tx zero-writer rule, mirrored: a channel nothing
						// reads is dead config — the bridge would receive,
						// decode and publish into it forever
						errs << 'eth rx signal "${sname}" has no reading handler — received values would feed a channel nothing consumes (symmetric to the zero-writer rule)'
					}
					if (writer_threads[sname] or {
						map[string]bool{}
					}).len > 0 {
						errs << 'eth rx signal "${sname}" appears in a handler\'s writes — the bridge is its only producer'
					}
				}
			} else {
				errs << 'eth frame "${fname}" lists signal "${sname}" which does not name bus "${eth}" on either side'
			}
			if bad := sig_badfield[sname] {
				errs << 'signal "${sname}" field ${bad} is not a fixed-width scalar (bool, u8..u64, i8..i64, f32/f64) — the derived eth layout has no meaning for it'
			}
			size += sig_size[sname] or { 0 }
		}
		if ntx > 0 && nrx > 0 {
			errs << 'eth frame "${fname}" mixes tx and rx signals — one direction per frame (a mixed frame would make the bridge a second writer on an SPSC channel)'
		}
		if 'group' in fm && ntx > 0 && 'peer' in fm {
			errs << 'eth frame "${fname}" is sent to its `group`, so it has no `peer` — a received one has both: the group it arrives on, and the one node it is accepted from'
		}
		if 'group' in fm && nrx > 0 {
			rx_groups[group] = fname
		}
		// the tx mode + timings are authoritative manifest metadata with no
		// compiled com.TxMode reference to catch a typo, and the generator
		// narrows/multiplies them (ms -> us int) — validate values AND bounds
		// (1e6 ms cap: far above any real cadence; x1000 stays inside 32-bit us)
		if txv := fm['tx'] {
			txm := txv.as_map()
			mode := str_of(txm, 'mode')
			// an eth frame IS a SOME/IP event: the system [[frame]]'s modes and bounds are its own
			if 'mode' in txm && mode !in cfgschema.eth_tx_modes() {
				errs << 'eth frame "${fname}" tx mode "${mode}" is invalid (cyclic | event | mixed — the P1 modes; triggered has no generated trigger path)'
			}
			// bound cycle_ms whenever PRESENT (the generator always narrows +
			// emits it), and require it valid for the modes that consume it
			if mode in ['', 'cyclic', 'mixed'] || 'cycle_ms' in txm {
				cyc := txm['cycle_ms'] or { toml.Any(i64(100)) }
				ck := cfgschema.system.key('sys_frame_tx', 'cycle_ms')
				if cyc !is i64 || !ck.in_range(cyc.i64()) {
					errs << 'eth frame "${fname}" tx cycle_ms must be ${ck.min}..${ck.max}'
				}
			}
			if v := txm['min_delay_ms'] {
				gk := cfgschema.system.key('sys_frame_tx', 'min_delay_ms')
				if v !is i64 || !gk.in_range(v.i64()) {
					errs << 'eth frame "${fname}" tx min_delay_ms must be ${gk.min}..${gk.max}'
				}
			}
		}
		// the bridge derives direction from the signal endpoints — a behavior
		// block for the OTHER direction is silently ignored (a tx mode that
		// never publishes, an rx deadline never enforced): reject it
		if nrx > 0 && ntx == 0 && 'tx' in fm {
			errs << 'eth frame "${fname}" is rx (signals from the bus) but declares a tx block — the mode would silently never publish'
		}
		if ntx > 0 && nrx == 0 && 'rx' in fm {
			errs << 'eth frame "${fname}" is tx (signals to the bus) but declares an rx block — the deadline would silently never be enforced'
		}
		// the eth bridge generates no RxState yet: a declared rx deadline
		// would silently never invalidate — a stale command would LOOK fresh
		if nrx > 0 && ntx == 0 && 'rx' in fm {
			errs << 'eth frame "${fname}" declares an rx block — the eth rx deadline is not generated yet (a stale value would look fresh); it arrives with its own rung'
		}
		// SecOC has no eth story yet: the derived payload reserves no
		// freshness/MAC bytes and no appended auth layout is defined
		if 'secoc' in fm {
			errs << 'eth frame "${fname}" declares secoc — SecOC on eth is not defined (no reserved freshness/MAC bytes in the derived layout); an appended auth layout is its own rung'
		}
		// the E2E loss protection is an APPENDED trailer on eth (docs/someip.md):
		// the counter byte sits at the derived layout size, the CRC after it —
		// comm/e2e.protect writes THROUGH the configured positions, so anything
		// else would overwrite signal bytes, not append. The trailer counts
		// toward the bound.
		if ev := fm['e2e'] {
			evm := ev.as_map()
			// the trailer is Profile 1's counter-then-CRC: a SOME/IP Profile 5 is not implemented
			if pv := evm['profile'] {
				if !(pv is string && candb.profile_from_dbc(pv) == candb.p01) {
					errs << 'eth frame "${fname}" e2e.profile = ${pv.to_toml()}: the SOME/IP trailer is Profile 1 (P01) — Profile 5 is implemented on CAN frames only'
				}
			}
			cpos := (evm['counter_pos'] or { toml.Any(i64(-1)) }).i64()
			crc := (evm['crc_pos'] or { toml.Any(i64(-1)) }).i64()
			if cpos != size || crc != size + 1 {
				errs << 'eth frame "${fname}" E2E is an appended trailer: counter_pos must equal the derived layout size (${size}) and crc_pos ${
					size + 1} (got ${cpos}/${crc}) — other positions overwrite signal bytes'
			}
			// the generated protect call narrows data_id to u16 — distinct
			// over-wide ids would silently alias one E2E identity. Type-check
			// too: .i64() coerces a string to 0, which would pass the range
			// when loom2v runs without ecucheck's schema pass.
			if dv := evm['data_id'] {
				if dv !is i64 || !cfgschema.ecu.key('e2e', 'data_id').in_range(dv.i64()) {
					errs << 'eth frame "${fname}" E2E data_id must be an integer fitting 16 bits (0..0xFFFF)'
				}
			} else {
				errs << 'eth frame "${fname}" E2E data_id must be an integer fitting 16 bits (0..0xFFFF)'
			}
			size += 2
		}
		if 'e2e' in fm && size > e2e_event_max {
			errs << 'eth frame "${fname}" derived payload is ${size} bytes with its E2E trailer — Profile 1 protects at most ${e2e_event_max}: its 8-bit CRC is made for short data'
		}
		if size > event_max {
			errs << 'eth frame "${fname}" derived payload is ${size} bytes (E2E trailer included) — an event carries at most ${event_max}, which is one Ethernet packet (SOME/IP-TP is not implemented): split it into several events'
		}
	}
	if rx_groups.len > group_max {
		errs << 'eth [[frame]]s arrive on ${rx_groups.len} multicast groups — a node joins at most ${group_max}, the size of the network stack\'s table (events sent to the same nodes can share one group)'
	}
	// [target] images: the generated eth thread is a ThreadX thread over the
	// NetX seam (docs/someip.md target rung) — the bare-metal superloop has no
	// threads to run it on, so only kind = "threadx" carries eth frames. An
	// eth-bound [shell] (the RPC form, telemetry-bus inherit included) runs
	// the SAME battery: an rpc-only image binds the same endpoint and creates
	// the same threads, so it must not skip the interface/core/trace checks.
	mut eth_rpc_bound := false
	if eth != '' {
		if sv2 := doc.value_opt('shell') {
			sm2 := sv2.as_map()
			if (sm2['enabled'] or { toml.Any(true) }).bool() {
				eth_rpc_bound = module_bus(doc, 'shell') == eth
			}
		}
	}
	if n_eth_frames > 0 || eth_rpc_bound {
		if tv := doc.value_opt('target') {
			tm := tv.as_map()
			if (tm['kind'] or { toml.Any('') }).string() != 'threadx' {
				errs << 'eth [[frame]]s need [target] kind = "threadx" — the eth comm thread is a ThreadX thread over the NetX seam; the bare-metal superloop has no thread to run it on (docs/someip.md)'
			}
			// a board has ONE UDP socket, bound to [someip].port: a datagram sent to a group's
			// other port reaches no socket, with nothing to show for it
			spv := doc.value_opt('someip') or { toml.Any(map[string]toml.Any{}) }
			someip_port := (spv.as_map()['port'] or { toml.Any(0) }).int()
			for g, fname in rx_groups {
				if g.all_after_last(':').int() != someip_port {
					errs << 'eth frame "${fname}" arrives on group "${g}", but a board receives on one port, [someip].port = ${someip_port} — give the group that port'
				}
			}
			// the NetX backend binds a dotted-quad only — a hostname or typo'd
			// interface would make blob_eth_open return -1 and the eth thread
			// park forever with no wire symptom; fail the BUILD instead
			if bv2 := doc.value_opt('bus') {
				if bc2 := bv2.as_map()[eth] {
					iface2 := (bc2.as_map()['interface'] or { toml.Any('') }).string()
					mut octs := 0
					mut digits := 0
					mut oval := 0
					mut osum := 0
					mut bad := iface2 == ''
					for ch2 in iface2 {
						if ch2 == `.` {
							if digits == 0 || oval > 255 {
								bad = true
							}
							osum += oval
							octs++
							digits = 0
							oval = 0
						} else if ch2 >= `0` && ch2 <= `9` {
							oval = oval * 10 + int(ch2 - `0`)
							digits++
						} else {
							bad = true
						}
					}
					osum += oval
					// each octet 0..255, and 0.0.0.0 is not a bindable endpoint —
					// the NetX backend refuses both, so refuse them at build time
					if bad || octs != 3 || digits == 0 || oval > 255 || osum == 0 {
						errs << 'eth bus "${eth}" interface "${iface2}" is not a bindable dotted-quad IPv4 address (each octet 0..255, not 0.0.0.0) — the target NetX backend binds a numeric address only (a bad one would park the eth thread forever at boot)'
					}
					// the eth thread is created inside THIS image on the local
					// partition's core — a different [bus].core would claim an
					// affinity nothing implements (and the manifest would lie)
					bcore := int((bc2.as_map()['core'] or { toml.Any(0) }).int())
					for p2 in toml_arr(doc, 'partition') {
						pm2 := p2.as_map()
						if 'image' in pm2 {
							continue
						}
						if ev3 := pm2['external'] {
							if ev3 is bool && ev3 {
								continue
							}
						}
						pcore := int((pm2['core'] or { toml.Any(0) }).int())
						if pcore != bcore {
							errs << 'eth bus "${eth}" core ${bcore} differs from local partition "${str_of(pm2,
								'name')}" core ${pcore} — the eth thread runs inside this image on the partition\'s core; no cross-core eth handoff exists (docs/someip.md)'
						}
					}
				}
			}
			// [trace] + eth on one image: blob_eth_open creates NetX-internal
			// threads (the IP thread, eth-svc) at RUNTIME order the trace
			// manifest's first-sight id model does not describe — every lane
			// after them would be mislabeled. Reject until the manifest models
			// them (their creation times are load-dependent, so this needs its
			// own design, not a quick row).
			if trv := doc.value_opt('trace') {
				if (trv.as_map()['enabled'] or { toml.Any(true) }).bool() {
					errs << 'eth [[frame]]s with [trace] on a target image — the NetX-internal threads (IP thread, eth-svc) would take first-sight trace ids the manifest does not model; trace + eth on one image is its own rung (docs/someip.md)'
				}
			}
			// multi-image: a satellite-produced eth signal rides the xioc drain,
			// which no generated path connects to the eth thread's byte IOC —
			// reject until that transport rung exists
			for p in toml_arr(doc, 'partition') {
				pm := p.as_map()
				// both satellite forms: a generated image AND a hand-written
				// external core — either way the signal rides xioc, not the
				// eth thread's byte IOC
				mut is_sat := 'image' in pm
				if ev2 := pm['external'] {
					if ev2 is bool && ev2 {
						is_sat = true
					}
				}
				if !is_sat {
					continue
				}
				pname := str_of(pm, 'name')
				mut pthreads := map[string]bool{}
				pthreads[pname] = true
				for t in arr_of(pm, 'thread') {
					pthreads[str_of(t.as_map(), 'name')] = true
				}
				for sname, _ in sig_frame {
					other := if sig_from[sname] == eth { sig_to[sname] } else { sig_from[sname] }
					if other in pthreads {
						errs << 'eth signal "${sname}" ends in satellite partition "${pname}" (image = ...) — the cross-image transport to the eth thread is not generated yet (docs/multi-image.md); keep eth signals on the bus-owner image'
					}
				}
			}
		}
	}

	// the reverse membership check: an eth-bound signal outside every frame
	// would be a phantom endpoint — no layout, no route, silently dead
	if eth != '' {
		for sname, from in sig_from {
			if (from == eth || sig_to[sname] == eth) && sname !in sig_frame {
				errs << 'signal "${sname}" is bound to eth bus "${eth}" but rides no eth frame — an unpublished input or a never-transmitted output'
			}
		}
		// a diagnostic DID reading an eth signal is a SECOND reader on its
		// SPSC channel (the CAN bridge emits its own acquire) — same rule as io
		for d in toml_arr(doc, 'did') {
			dsig := str_of(d.as_map(), 'signal')
			if dsig != '' && (sig_from[dsig] == eth || sig_to[dsig] == eth) {
				errs << 'diagnostic DID reads eth signal "${dsig}" — a second reader on a single-reader channel; mirror it through an FB-owned signal instead'
			}
		}
	}

	// ENABLED modules bound to the eth bus count as eth traffic for the pairing
	// rule — but only once at least one endpoint id is validly bound (a block
	// that names the bus with no endpoints has nothing riding it). Their ids
	// join the shared event-id space (unique across ALL bindings,
	// docs/someip.md). Defaults mirror loom2v: telemetry is off unless enabled,
	// the others on unless disabled; trace and shell INHERIT [telemetry].bus
	// when they omit their own (the generators do). NM on eth is its own phase
	// (comm/nm_udp), and the eth shell is the RPC phase (P3: method-form + the
	// access gate) — both rejected rather than half-bound as events.
	mod_id_keys := {
		'trace':     ['cmd', 'rsp', 'record']
		'telemetry': ['id', 'detail_id']
	}
	mut mod_on_eth := false
	for blk in ['trace', 'telemetry', 'shell', 'nm'] {
		bt := doc.value_opt(blk) or { continue }
		bm := bt.as_map()
		def_on := blk != 'telemetry'
		on := (bm['enabled'] or { toml.Any(def_on) }).bool()
		mbus := module_bus(doc, blk)
		if eth == '' || !on || mbus != eth {
			if blk == 'shell' && on && 'method' in bm {
				// a declared RPC method that is NOT bound to the eth bus would
				// build an image that silently never serves it
				errs << '[shell] declares `method` but resolves to bus "${mbus}", not the eth bus — bind the shell to the eth bus (bus = "${eth}") or drop the method (docs/someip.md P3)'
			}
			continue
		}

		if blk == 'nm' {
			errs << '[nm] is bound to eth bus "${eth}" — NM over eth (comm/nm_udp) is its own phase and is not generated; keep NM on a CAN bus'
			continue
		}

		if blk == 'shell' {
			// the eth shell is the RPC phase (docs/someip.md P3): the module
			// binds ONE method id (bit 15 clear — a method, not an event) and
			// the generated eth thread serves request -> dispatch -> response.
			// ThreadX-only, like every module; the access gate defaults CLOSED
			// (allow_mutate=false: a build without the gate exposes only
			// read-class methods, REQ-NET-018).
			mut tkind := ''
			if tv2 := doc.value_opt('target') {
				tkind = str_of(tv2.as_map(), 'kind')
			}
			if tkind != 'threadx' {
				errs << '[shell] on eth bus "${eth}" needs [target] kind = "threadx" — the eth RPC path is served by the generated eth thread (docs/someip.md P3)'
			}
			if mv := bm['method'] {
				if mv is i64 {
					if !cfgschema.ecu.key('shell', 'method').in_range(mv) {
						errs << '[shell] method 0x${mv.hex()} is not a method id — methods have bit 15 CLEAR and are nonzero (0x0001..0x7FFF; events own 0x8000..)'
					}
				} else {
					errs << '[shell] method must be an integer method id'
				}
			} else {
				errs << '[shell] on eth bus "${eth}" is missing `method` (the SOME/IP method id its command line rides, 0x0001..0x7FFF)'
			}
			if av := bm['allow_mutate'] {
				if av !is bool {
					errs << '[shell] allow_mutate must be a boolean (the REQ-NET-018 access gate; default false)'
				}
			}
			// single-bus images only for this rung: on a mixed image the CAN
			// comm thread's module registrations (nm/stat) and the eth thread
			// would share the registry across execution contexts
			if bus_names.len > 1 {
				errs << '[shell] on eth needs a single-bus (eth-only) image for now — a CAN comm thread would register its shell commands from another execution context (docs/someip.md P3)'
			}
			// the served method IS SOME/IP traffic: an RPC-only image ([someip]
			// + [shell], no [[frame]]) is a whole, valid configuration
			mod_on_eth = true
			continue
		}
		// the TARGET emitters still generate the CAN telemetry path
		// unconditionally — an eth binding is host-sim only until the NetX
		// rung brings the UDP producer to silicon
		// trace/telemetry-on-eth: the id bindings below stay validated (the P1
		// surface, and the manifest emitters are ready), but no generated
		// producer serves either module over eth yet — reject until their
		// rung, or the accepted stream would be silently absent on the wire
		if blk == 'telemetry' {
			errs << '[telemetry] is bound to eth bus "${eth}" — the eth telemetry producer arrives with its own rung (docs/someip.md); keep telemetry on a CAN bus for now'
		}
		if blk == 'trace' {
			errs << '[trace] is bound to eth bus "${eth}" — the eth trace egress arrives with its own rung (docs/someip.md); keep trace on a CAN bus for now'
		}
		mut bound := 0
		for kk in mod_id_keys[blk] {
			v := bm[kk] or { continue }
			if v is i64 {
				if !cfgschema.ecu.key('frame', 'id').in_range(v) { // the SOME/IP event-id range
					errs << '[${blk}] ${kk} id 0x${v.hex()} on the eth bus is not an event id (0x8000..0xFFFF)'
				} else if v in seen_ids {
					errs << '[${blk}] ${kk} reuses event id 0x${v.hex()} (already bound by "${seen_ids[v]}") — ids are unique across all bindings'
				} else {
					seen_ids[v] = '[${blk}] ${kk}'
					bound++
				}
			} else {
				errs << '[${blk}] ${kk} on the eth bus must be a literal event id — there is no DBC to resolve a name against'
			}
		}
		// trace's dump_fc selects the ISO-TP block-dump path (comm/trace) —
		// eth has no segmentation, so the adapter cannot honor it
		if blk == 'trace' && 'dump_fc' in bm {
			errs << '[trace] dump_fc is bound on the eth bus — the flow-controlled ISO-TP dump path has no eth counterpart (no segmentation, docs/someip.md); an eth block-transfer layout is its own rung'
		}
		// telemetry always transmits its CpuLoad frame on `id`, and the
		// generator defaults an absent id to 0 — a method-class id that would
		// bypass every check above
		if blk == 'telemetry' && 'id' !in bm {
			errs << '[telemetry] on eth bus "${eth}" needs an explicit `id` (the generator defaults it to 0, outside the event range)'
		}
		if bound == 0 {
			errs << '[${blk}] is bound to eth bus "${eth}" but binds no valid endpoint id — nothing rides the bus (the generator would default ids outside the event range)'
		} else {
			mod_on_eth = true
		}
	}

	// ISO-TP is CAN machinery too: an [isotp] connection on the eth bus would
	// emit isotp.Pdu traffic as can.Frame ops — no segmentation path on eth
	if eth != '' {
		if iv := doc.value_opt('isotp') {
			if iv is map[string]toml.Any && str_of(iv, 'bus') == eth {
				errs << '[isotp] is bound to eth bus "${eth}" — there is no ISO-TP/segmentation path on eth (docs/someip.md); DoIP is the diagnostic transport on Ethernet ([doip])'
			}
		}
	}

	// raw [[route]] gateways are CAN machinery (DBC-resolved, can.Channel both
	// ends) — a route touching the eth bus would emit a raw-CAN gateway for a
	// SOME/IP endpoint; a CAN↔SOME/IP gateway is its own explicit rung
	if eth != '' {
		for r in toml_arr(doc, 'route') {
			rm := r.as_map()
			mut fbus := ''
			mut tbus := ''
			if fv := rm['from'] {
				fbus = str_of(fv.as_map(), 'bus')
			}
			if tv := rm['to'] {
				tbus = str_of(tv.as_map(), 'bus')
			}
			if fbus == eth || tbus == eth {
				errs << 'a [[route]] touches eth bus "${eth}" — raw-frame routing is CAN machinery; a CAN↔SOME/IP gateway is its own rung, not an implicit route'
			}
		}
	}

	if sp := doc.value_opt('someip') {
		spm := sp.as_map()
		if eth == '' {
			errs << '[someip] declared but no bus has kind = "eth" — half-configured transports fail loud'
		} else {
			if str_of(spm, 'bus') != eth {
				errs << '[someip] bus "${str_of(spm, 'bus')}" is not the eth bus ("${eth}")'
			}
			if n_eth_frames == 0 && !mod_on_eth {
				errs << '[someip] declared but nothing rides bus "${eth}" — no eth [[frame]] and no module bound to it'
			}
		}
		if v := spm['service'] {
			if v !is i64 || !cfgschema.ecu.key('someip', 'service').in_range(v.i64()) {
				errs << '[someip] service must fit 16 bits (0..0xFFFF)'
			}
		}
		if v := spm['version'] {
			if v !is i64 || !cfgschema.ecu.key('someip', 'version').in_range(v.i64()) {
				errs << '[someip] version must fit 8 bits (0..255) — the interface version byte in every header'
			}
		}
		if v := spm['port'] {
			pk := cfgschema.ecu.key('someip', 'port')
			if v !is i64 || !pk.in_range(v.i64()) {
				errs << '[someip] port must be ${pk.min}..${pk.max}'
			}
		}
		if 'peer' in spm && !peer_ok(str_of(spm, 'peer')) {
			errs << '[someip] peer "${str_of(spm, 'peer')}" must be an address:port pair with a valid port (1..65535)'
		}
	} else if n_eth_frames > 0 || mod_on_eth {
		errs << 'traffic rides eth bus "${eth}" but there is no [someip] block (the service identity + static endpoints)'
	}
	return errs
}

// validate_io checks the [[io.gpio]] points against the io-bound signals (docs/io.md
// P1: GPIO only, single consumer). Every rule here failed loudly in design review
// before it could fail silently on a bench — keep them exhaustive.

fn validate_io(doc toml.Doc, ends map[string]SigEnds, part_names map[string]bool, thread_part map[string]string, bus_names map[string]bool) []string {
	mut errs := []string{}
	// gather points across the io kinds (gpio/adc/pwm), tagged so kind-specific
	// rules (field type, direction, pwm carrier) branch while the shared rules
	// (name, pin exclusivity, period, one-to-one binding) run once (docs/io.md).
	mut points := []toml.Any{}
	mut point_kind := []string{}
	if io_tbl := doc.value_opt('io') {
		iom := io_tbl.as_map()
		for k in ['gpio', 'adc', 'pwm'] {
			for pt in arr_of(iom, k) {
				points << pt
				point_kind << k
			}
		}
	}

	// signals by name, plus the io-bound set (from/to = "io") — scanned BEFORE
	// any early return: an io-bound signal with NO [io] table (or no points)
	// must still fail the reverse one-to-one check, not slip past as a phantom
	mut sig_from := map[string]string{}
	mut sig_to := map[string]string{}
	mut sig_nfields := map[string]int{}
	mut sig_ftype := map[string]string{} // the single field's type when nfields == 1
	for sg in toml_arr(doc, 'signal') {
		sm := sg.as_map()
		sname := str_of(sm, 'name')
		sig_from[sname] = (ends[sname] or { SigEnds{} }).from
		sig_to[sname] = (ends[sname] or { SigEnds{} }).to
		if f := sm['fields'] {
			fm := f.as_map()
			sig_nfields[sname] = fm.len
			if fm.len == 1 {
				for _, ftyp in fm {
					sig_ftype[sname] = ftyp.string()
				}
			}
		}
	}
	mut has_io_sig := false
	for sname, from in sig_from {
		if from == 'io' || sig_to[sname] == 'io' {
			has_io_sig = true
		}
	}
	if points.len == 0 && !has_io_sig {
		return errs // nothing io-related to validate
	}
	// a [[did]] pointing at an io signal would emit its own ioc_acquire — a
	// second reader on the SPSC channel, stealing samples from the real consumer
	for d in toml_arr(doc, 'did') {
		dsig := str_of(d.as_map(), 'signal')
		if dsig != '' && (sig_from[dsig] == 'io' || sig_to[dsig] == 'io') {
			errs << 'diagnostic DID reads io signal ${dsig} — a second reader on a single-reader channel; mirror it through an FB-owned signal instead'
		}
	}
	if points.len > 32 {
		errs << '${points.len} io points configured — the driver backend holds at most 32 (BLOB_IO_MAX)'
	}

	// reads/writes fan-in per signal across every handler (P1: exactly one each
	// side), plus the partition each access runs in — the accessor must live in
	// the signal's DECLARED application partition or the transport derivation
	// would use the wrong core
	mut readers := map[string]int{}
	mut writers := map[string]int{}
	mut reader_part := map[string]string{}
	mut writer_part := map[string]string{}
	for c in app_units(doc) {
		cm := c.as_map()
		fb_part := thread_part[str_of(cm, 'thread')] or { '' }
		for h in arr_of(cm, 'handler') {
			hm := h.as_map()
			for r in arr_of(hm, 'reads') {
				readers[r.string()]++
				reader_part[r.string()] = fb_part
			}
			for w in arr_of(hm, 'writes') {
				writers[w.string()]++
				writer_part[w.string()] = fb_part
			}
		}
	}

	mut fastest := i64(0)
	mut periods := map[string]i64{}
	mut period_kind := map[string]string{}
	mut seen_point := map[string]bool{}
	mut seen_pin := map[string]bool{}
	for pi, p in points {
		kind := point_kind[pi]
		pm := p.as_map()
		name := str_of(pm, 'name')
		if !ident_ok(name) {
			errs << 'io.${kind} point name "${name}" is not a valid identifier'
			continue
		}
		if name.len > 63 {
			// the driver mirrors names into fixed 64-byte buffers; a longer name
			// would silently truncate — two prefix-sharing names on one mirror file
			errs << 'io.${kind} point name "${name}" is ${name.len} bytes — the driver name buffer holds at most 63'
			continue
		}
		if name in seen_point {
			errs << 'duplicate io.${kind} point "${name}" — one point per signal (one-to-one binding)'
			continue
		}
		seen_point[name] = true
		pin := str_of(pm, 'pin')
		// exclusivity by NAME only: the model is backend-neutral (AGENTS.md —
		// pin GRAMMAR belongs below the driver boundary; an STM32 'PB0', an
		// 'GPIO17', a 'P0.3' are all opaque here). The stm32 backend rejects
		// non-canonical spellings at cfg (io_stm32.c pin_parse: no leading
		// zeros), so one pad has exactly one accepted spelling and string
		// uniqueness is sufficient (codex on emb#150, both rounds).
		if pin in seen_pin {
			errs << 'io.${kind} "${name}" reuses pad "${pin}" — one physical pad cannot serve two points'
		}
		seen_pin[pin] = true
		mut period := i64(0)
		if v := pm['period_ms'] {
			if v is i64 {
				period = v
			}
		}
		if period < 1 {
			errs << 'io.${kind} "${name}" period_ms must be >= 1 ms (the Loom tick)'
		} else {
			periods[name] = period
			period_kind[name] = kind
			if fastest == 0 || period < fastest {
				fastest = period
			}
		}

		// binding: the signal must exist, with io on exactly one side and the
		// application (a partition or thread) on the other
		if name !in sig_from {
			errs << 'io.${kind} "${name}" has no [[signal]] of that name (one-to-one binding)'
			continue
		}
		from := sig_from[name]
		to := sig_to[name]
		is_input := from == 'io'
		is_output := to == 'io'
		if is_input == is_output { // both or neither
			errs << 'signal "${name}": an io-bound signal needs io on exactly one side (from = "io" for an input, to = "io" for an output)'
			continue
		}
		// kind-fixed direction: adc is input-only, pwm is output-only; gpio is either
		if kind == 'adc' && !is_input {
			errs << 'io.adc "${name}" is an analog INPUT — it must flow from = "io" (an ADC cannot be an output)'
		}
		if kind == 'pwm' && !is_output {
			errs << 'io.pwm "${name}" is a PWM OUTPUT — it must flow to = "io" (a PWM cannot be an input)'
		}
		mut other := if is_input { to } else { from }
		// bus check FIRST: a bus and a thread may share a name, and the alias
		// rewrite would launder a bus endpoint into a partition
		if other in bus_names {
			errs << 'signal "${name}": the non-io side is bus "${other}" — an io signal must pass through the application (REQ-IO-002), never bus-to-pin'
		} else if other in thread_part {
			other = thread_part[other] // a thread endpoint resolves to its partition
		} else if other !in part_names {
			errs << 'signal "${name}": endpoint "${other}" is not a declared partition or thread'
		}
		// shape: exactly one field, bool, for gpio
		nf := sig_nfields[name] or { 0 }
		if nf != 1 {
			errs << 'signal "${name}": an io-bound signal carries exactly one field (found ${nf})'
		} else {
			ft := sig_ftype[name]
			if kind == 'gpio' && ft != 'bool' {
				errs << 'signal "${name}": a gpio point carries a bool field (found "${ft}")'
			} else if kind in ['adc', 'pwm'] && ft != 'u16' && ft != 'u32' {
				// a u8 cannot carry an ADC count / 0..1000 permille; an f32 has
				// no defined digital-level meaning (docs/io.md REQ-IO-019)
				errs << 'signal "${name}": an ${kind} point carries a u16 or u32 field (found "${ft}")'
			}
		}
		// producer/consumer counts: exactly one on the application side (P1),
		// nothing on the io-owned side, and the accessor in the declared partition
		// P1 generates same-core io only: fail at validation, not in build_model
		mut io_core := i64(0)
		if iov := doc.value_opt('io') {
			if cv := iov.as_map()['core'] {
				if cv is i64 {
					io_core = cv
				}
			}
		}
		for pp in toml_arr(doc, 'partition') {
			ppm := pp.as_map()
			if str_of(ppm, 'name') == other {
				if cv := ppm['core'] {
					if cv is i64 && cv != io_core {
						errs << 'signal "${name}": endpoint partition "${other}" is on core ${cv} but [io].core is ${io_core} — cross-core io arrives with the target phase'
					}
				}
				// the io thread + its IOC cell live in the LOCAL image; if the
				// non-io endpoint is a satellite (image = ...), the satellite FB
				// publishes through its cross-image xioc slot, NOT this local cell,
				// so an output stays at init / an input never reaches its consumer
				// (codex emb#150 r11). Reject until io emits into the owning image.
				img := str_of(ppm, 'image')
				is_ext := img != '' || ((ppm['external'] or { toml.Any(false) }).bool())
				if is_ext {
					errs << 'signal "${name}": io endpoint partition "${other}" is an external/satellite image — the io thread and its cell are in the LOCAL image, so the point cannot reach a satellite FB (declare the io point in the owning image)'
				}
			}
		}
		if kind == 'pwm' {
			fh := (pm['freq_hz'] or { toml.Any(0) })
			fk := cfgschema.ecu.key('io_pwm', 'freq_hz')
			if fh !is i64 || !fk.in_range(fh as i64) {
				// 10 MHz PWM ceiling: also keeps freq_hz inside V int / u32 before the
				// generator narrows it (a >2^31 value would wrap — codex emb#152)
				errs << 'io.pwm "${name}" needs a freq_hz in ${fk.min}..${fk.max} (the carrier; a zero divisor is not a timer, and a huge value wraps the 32-bit codegen)'
			}
			if iv := pm['init'] {
				ik := cfgschema.ecu.key('io_pwm', 'init')
				if iv is i64 && !ik.in_range(iv) {
					errs << 'io.pwm "${name}" init must be a permille ${ik.min}..${ik.max} (the pre-publication duty)'
				}
			}
		}
		if is_output {
			if 'init' !in pm {
				errs << 'io.${kind} "${name}" is an output and must declare init (the pre-publication pin state)'
			}
			if 'default' in pm {
				errs << 'io.${kind} "${name}" is an output — default is an input\'s pre-first-sample port value; outputs declare init'
			}
			if writers[name] != 1 {
				errs << 'io output "${name}" needs exactly one writing handler (found ${writers[name]}) — zero leaves the pin at init forever, two break SPSC'
			} else if writer_part[name] != other {
				errs << 'io output "${name}" is written from partition "${writer_part[name]}" but declares endpoint "${other}" — the writer must live in the declared partition'
			}
			if readers[name] > 0 {
				errs << 'io output "${name}" appears in a handler\'s reads — the io thread owns that channel side (single-reader transport); keep the last command in FB state instead'
			}
		} else {
			if 'init' in pm {
				errs << 'io.${kind} "${name}" is an input — init belongs to outputs; an input\'s pre-first-sample port value is `default`'
			}
			if kind == 'adc' {
				if dv := pm['default'] {
					ft := sig_ftype[name]
					maxv := if ft == 'u16' { i64(65535) } else { i64(4294967295) }
					if dv !is i64 || (dv as i64) < 0 || (dv as i64) > maxv {
						errs << 'io.adc "${name}" default must be an integer in 0..${maxv} (the bound ${ft} range) — a negative or oversized default overflows the count'
					}
				}
			}
			if readers[name] != 1 {
				errs << 'io input "${name}" needs exactly one reading handler (found ${readers[name]}) — P1 is single-consumer (fan-out arrives with the to-list form)'
			} else if reader_part[name] != other {
				errs << 'io input "${name}" is read from partition "${reader_part[name]}" but declares endpoint "${other}" — the reader must live in the declared partition'
			}
			if writers[name] > 0 {
				errs << 'io input "${name}" appears in a handler\'s writes — the io thread is its only producer'
			}
		}
	}
	// the H7 ADC regular sequence holds at most 16 ranks — one per adc point
	mut n_adc := 0
	for pi2, _ in points {
		if point_kind[pi2] == 'adc' {
			n_adc++
		}
	}
	if n_adc > 16 {
		errs << 'io.adc: ${n_adc} analog points exceed the 16-channel ADC scan sequence — split across a second ADC (a later phase) or reduce points'
	}
	// every io-bound signal must have its point (the reverse of one-to-one)
	for sname, from in sig_from {
		if (from == 'io' || sig_to[sname] == 'io') && sname !in seen_point {
			errs << 'signal "${sname}" is io-bound but no [[io.<kind>]] point declares it — a phantom endpoint with no hardware'
		}
	}
	// harmonic periods: every period an integer multiple of the fastest
	for pname, period in periods {
		if fastest > 0 && period % fastest != 0 {
			errs << 'io.${period_kind[pname]} "${pname}" period ${period} ms is not a multiple of the fastest io period (${fastest} ms) — the io thread serves points on multiples of its tick'
		}
	}
	return errs
}

// validate_bulk checks [[bulk]] pool definitions (docs/bulk-transport.md).
pub fn validate_bulk(doc toml.Doc, part_names map[string]bool, thread_part map[string]string, part_core map[string]int) []string {
	mut errs := []string{}
	mut bulk_names := map[string]bool{}

	// The cross-core transport is the H755 shared window, only present on the ThreadX target.
	target_kind := if tv := doc.value_opt('target') {
		(tv.as_map()['kind'] or { toml.Any('') }).string()
	} else {
		''
	}

	services := service_threads(doc)
	eth := eth_bus_of(doc) // may hold an end (pool_event.v)
	for b in toml_arr(doc, 'bulk') {
		bm := b.as_map()
		bname := str_of(bm, 'name')
		if 'name' !in bm {
			errs << 'a [[bulk]] is missing `name`'
		} else if !ident_ok(bname) {
			errs << 'bulk pool name "${bname}" is not a valid identifier'
		} else if bname in bulk_names {
			errs << 'duplicate bulk pool name "${bname}" — bulk pool names must be unique'
		} else {
			bulk_names[bname] = true
		}

		prod := str_of(bm, 'producer')
		if 'producer' !in bm {
			errs << 'bulk pool "${bname}" is missing `producer`'
		} else if prod !in thread_part && prod !in part_names && (eth == '' || prod != eth) {
			errs << 'bulk pool "${bname}" producer "${prod}" is not a declared partition or thread'
		}

		cons := str_of(bm, 'consumer')
		if 'consumer' !in bm {
			errs << 'bulk pool "${bname}" is missing `consumer`'
		} else if cons !in thread_part && cons !in part_names && (eth == '' || cons != eth) {
			errs << 'bulk pool "${bname}" consumer "${cons}" is not a declared partition or thread'
		}

		errs << bulk_service_ends(doc, bname, prod, cons)
		both_services := prod in services && cons in services
		if prod in thread_part || prod in part_names {
			if cons in thread_part || cons in part_names {
				prod_part := thread_part[prod] or { prod }
				cons_part := thread_part[cons] or { cons }
				if prod_part != cons_part {
					same_core := (part_core[prod_part] or { 0 }) == (part_core[cons_part] or { 0 })
					if both_services {
						// one image holds both ends: services run in the owner's alone, and on the host
						// every partition is a thread of one process
					} else if same_core {
						// A cross-partition SAME-core pool would need an intra-image shared
						// region, which isn't built, so it stays rejected.
						errs << 'bulk pool "${bname}" producer "${prod}" (partition "${prod_part}") and consumer "${cons}" (partition "${cons_part}") cross partitions on the SAME core — same-core cross-partition bulk needs an intra-image shared region, which is not built unless a [[service]] holds each end (a CROSS-core pool is transported through the shared window)'
					} else if target_kind != 'threadx' {
						// A cross-CORE pool is transported through the H755 shared window
						// (loom2v places it in the shared window), which only exists on the ThreadX
						// target — a host/sim build has no `xcore_bulk_own()` backend to link.
						errs << 'bulk pool "${bname}" is cross-core (producer "${prod}" on core ${part_core[prod_part] or {
							0
						}}, consumer "${cons}" on core ${part_core[cons_part] or {
							0
						}}) but the target kind is "${target_kind}" — cross-core bulk needs the shared-window backend, only present on the ThreadX target, or a [[service]] at each end'
					}
				}
			}
		}

		// Sane upper bounds keep nbuf*bufsz well inside 32-bit range so the pool-footprint
		// arithmetic (BULK_BYTES, the shared-window offset accumulation) can never overflow and
		// silently pass the budget check. 1 MiB buffers x 1024 deep is already far beyond any
		// real on-chip pool; a cross-core pool is separately bounded by the shared window.
		bufsz_key := cfgschema.ecu.key('bulk', 'bufsz')
		nbuf_key := cfgschema.ecu.key('bulk', 'nbuf')
		max_bufsz := bufsz_key.max // 1 MiB
		max_nbuf := nbuf_key.max
		if 'bufsz' !in bm {
			errs << 'bulk pool "${bname}" is missing `bufsz`'
		} else if v := bm['bufsz'] {
			if v is i64 {
				if v < bufsz_key.min {
					errs << 'bulk pool "${bname}" bufsz ${v} must be > ${bufsz_key.min - 1}'
				} else if v % 32 != 0 {
					errs << 'bulk pool "${bname}" bufsz ${v} must be a multiple of 32 (cache line alignment)'
				} else if v > max_bufsz {
					errs << 'bulk pool "${bname}" bufsz ${v} exceeds the ${max_bufsz} B limit'
				}
			} else {
				errs << 'bulk pool "${bname}" bufsz must be an integer'
			}
		}

		if 'nbuf' !in bm {
			errs << 'bulk pool "${bname}" is missing `nbuf`'
		} else if v := bm['nbuf'] {
			if v is i64 {
				if v < nbuf_key.min {
					errs << 'bulk pool "${bname}" nbuf ${v} must be > ${nbuf_key.min - 1}'
				} else if v > max_nbuf {
					errs << 'bulk pool "${bname}" nbuf ${v} exceeds the ${max_nbuf} limit'
				}
			} else {
				errs << 'bulk pool "${bname}" nbuf must be an integer'
			}
		}
	}
	return errs
}

// fault_fbs is THE rule for which FBs own [[fault]]s, shared by cfg2v (which numbers their report /
// control channels) and loom2v (which names and wires them): the FB part of each `from =
// "Fb.handler"`, in first-declaration order.
pub fn fault_fbs(froms []string) []string {
	mut out := []string{}
	for from in froms {
		fb := from.all_before('.')
		if fb != '' && fb !in out {
			out << fb
		}
	}
	return out
}

// module_bus: the LOCAL bus key a comm module block ([trace], [telemetry], [shell], [nm]) rides —
// its own `bus`, or, for [trace] and [shell] that name none, [telemetry].bus. The ONE spelling of
// that inherit rule: the validator, loom2v (which emits the shell on that bus) and sysmodel
// (which asks whether a node serves RPC on its SOME/IP segment) all read it from here.
pub fn module_bus(doc toml.Doc, blk string) string {
	bv := doc.value_opt(blk) or { return '' }
	own := str_of(bv.as_map(), 'bus')
	if own != '' || blk !in ['trace', 'shell'] {
		return own
	}
	tv := doc.value_opt('telemetry') or { return '' }
	return str_of(tv.as_map(), 'bus')
}

// isotp_server_keys: the ISO 14229 server's settings, which [[isotp]] used to carry beside its
// ISO 15765-2 transport keys and which now live in [uds].
const isotp_server_keys = ['s3_ms', 'security_attempts', 'security_delay_ms', 'security_key']

// validate_diag_layout refuses the pre-[uds] diagnostic layout, naming the move it needs rather
// than translating it: [[isotp]] (an array, with a `name`) is now the [isotp] table — a node has
// ONE diagnostic server, and so one connection — and the server's own keys moved to [uds]. Then
// the connection's ids, by the one reader of how an id is stated (addressing.v diag_ids: normal or
// normal fixed addressing, 11- or 29-bit, REQ-CAN-TP-040/041), and a gateway's routes' ids in
// their node's format (route_id_errors, REQ-NET-021).
pub fn validate_diag_layout(doc toml.Doc) []string {
	mut errs := isotp_layout_errors(doc)
	errs << route_id_errors(doc)
	return errs
}

fn isotp_layout_errors(doc toml.Doc) []string {
	mut errs := []string{}
	iv := doc.value_opt('isotp') or { return errs }
	if iv is []toml.Any {
		mut moved := []string{}
		for c in iv {
			for k in isotp_server_keys {
				if k in c.as_map() && k !in moved {
					moved << k
				}
			}
		}
		mut msg := '[[isotp]] is now the [isotp] table: a node has ONE diagnostic connection, so write `[isotp]` and drop its `name`'
		if moved.len > 0 {
			msg += ', and move ${moved.join(' / ')} to [uds] (the ISO 14229 server; [isotp] is its ISO 15765-2 transport)'
		}
		errs << msg + ' — docs/diagnostics.md'
		return errs
	}
	if iv !is map[string]toml.Any {
		return errs
	}
	im := iv.as_map()
	for k in isotp_server_keys {
		if k in im {
			errs << '[isotp] `${k}` is the ISO 14229 server\'s setting, not the ISO 15765-2 transport\'s — move it to [uds] (docs/diagnostics.md)'
		}
	}
	if 'name' in im {
		errs << '[isotp] `name` is gone: a node has one diagnostic connection — drop it (docs/diagnostics.md)'
	}
	_, id_errs := diag_ids(cfgschema.ecu, isotp_keys, im, '[isotp]')
	errs << id_errs
	return errs
}
