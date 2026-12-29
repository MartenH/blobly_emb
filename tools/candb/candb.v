// candb — minimal CAN signal database: messages, signals, and bit-level
// encode/decode. GUI-free and independently testable (see candb_test.v). This
// is the foundation the DBC phase will build on; for now signals are defined in
// code. Intel (little-endian) bit ordering only, for now.
module candb

import math
import math.big
import comm.com

pub enum ByteOrder {
	little_endian // Intel:    start_bit = LSB, bits ascend in the LSB-0 numbering
	big_endian    // Motorola: start_bit = MSB, bits descend sawtooth across bytes
}

pub struct Signal {
pub:
	name       string
	start_bit  int // start bit (LSB for Intel, MSB for Motorola) in LSB-0 numbering
	length     int // width in bits
	factor     f64 = 1.0
	offset     f64
	minimum    f64 // physical range from the DBC [min|max] (0,0 if unspecified)
	maximum    f64
	unit       string
	desc       string            // human-readable description / interpretation
	receivers  []string          // DBC RX nodes (the SG_ trailing node list; '' / Vector__XXX = none)
	values     map[u64]string    // DBC VAL_ table: raw value -> named state (enum)
	is_signed  bool
	byte_order ByteOrder = .little_endian
	// start_value: the `BA_ "GenSigStartValue" SG_` attribute as the file writes it — a RAW value,
	// '' where the signal declares none (a file-wide BA_DEF_DEF_ default is not a declaration)
	start_value string
	// Multiplexing (DBC 'M' / 'm<N>'): a message may have ONE multiplexor switch
	// signal; multiplexed signals are only present when the switch equals their
	// selector value. is_multiplexor and is_multiplexed can both be true for
	// extended multiplexing ('m<N>M').
	is_multiplexor bool // 'M' — selects which multiplexed signals are present
	is_multiplexed bool // 'm<N>' — present only when the switch == multiplexor_value
	multiplexor_value int // the N in 'm<N>'
}

// label returns the VAL_ table name for the signal's current raw value in
// `data` (e.g. Gear 3 -> "Third"), or '' if the signal has no value table /
// no entry for that value.
pub fn (s Signal) label(data []u8) string {
	return s.values[s.raw_value(data)]
}

pub struct Message {
pub:
	name     string
	id       u32
	ext      bool   // 29-bit extended identifier (DBC EFF high-bit was set)
	dlc      int
	sender   string // transmitting node (DBC BO_ transmitter); '' / 'Vector__XXX' = none
	cycle_ms int    // GenMsgCycleTime attribute if present (0 = not cyclic / unknown)
	signals  []Signal
	e2e      E2eDecl // blobly_net#271's E2E contract attributes, as the file states them
}

// E2eDecl is a message's E2E contract as the DBC declares it through the attributes blobly_net
// defines in docs/dbc_attributes.md (E2ECounterSignal, E2ECrcSignal, E2EProfile, E2EDataId,
// E2ETimeout) — parsed as blobly_net's candb parses them, so both repos read one file the same way.
pub struct E2eDecl {
pub mut:
	counter     string
	crc         string
	profile     string // normalised: 'autosar_p01' / 'autosar_p05' however the file spells Profile 1 / 5
	data_id     u32
	has_data_id bool   // 0 is a legitimate Data ID, so presence is its own fact
	bad_data_id string // an E2EDataId the file wrote that is not a Data ID — never read as absent
	timeout_ms  u32    // E2ETimeout: the receiver's sender-loss timeout, 0 meaning none
	has_timeout bool   // stated per message (0 included)
	bad_timeout string // an E2ETimeout that is not a number of ms
}

// profile_from_dbc is the profile an `E2EProfile` value names: Profile 1 under any of its
// spellings — `P01`, AUTOSAR's `PROFILE_01`, and `autosar_p01` —, Profile 5 likewise (`P05`,
// `PROFILE_05`, `autosar_p05`), and anything else as written — blobly_net's candb reads them so.
pub fn profile_from_dbc(v string) string {
	return match v {
		'P01', 'PROFILE_01', 'autosar_p01' { p01 }
		'P05', 'PROFILE_05', 'autosar_p05' { p05 }
		else { v }
	}
}

// p01 / p05: the normalised names of the two E2E profiles comm/e2e implements.
pub const p01 = 'autosar_p01'
pub const p05 = 'autosar_p05'

pub fn (d E2eDecl) declared() bool {
	return d.counter != '' || d.crc != '' || d.profile != '' || d.has_data_id || d.bad_data_id != ''
}

// raw_value extracts the unsigned raw bits of the signal from `data`. Handles
// both Intel (little-endian) and Motorola (big-endian) bit ordering. Bits use
// the LSB-0 numbering: position p -> byte p/8, bit p%8 (bit 0 = byte LSB).
pub fn (s Signal) raw_value(data []u8) u64 {
	mut raw := u64(0)
	if s.byte_order == .little_endian {
		for i in 0 .. s.length {
			g := s.start_bit + i
			byte_idx := g / 8
			bit_idx := g % 8
			if byte_idx >= data.len {
				continue
			}
			bit := (data[byte_idx] >> bit_idx) & 1
			raw |= u64(bit) << i
		}
	} else {
		// Motorola: start_bit is the MSB; walk MSB->LSB, dropping to the next
		// byte's bit 7 each time we fall off the bottom of a byte (sawtooth).
		mut pos := s.start_bit
		for _ in 0 .. s.length {
			byte_idx := pos / 8
			bit_idx := pos % 8
			raw <<= 1
			if byte_idx < data.len {
				raw |= u64((data[byte_idx] >> bit_idx) & 1)
			}
			pos = if bit_idx == 0 { pos + 15 } else { pos - 1 }
		}
	}
	return raw
}

// physical applies sign-extension, factor and offset: phys = raw * factor + offset.
pub fn (s Signal) physical(data []u8) f64 {
	raw := s.raw_value(data)
	mut v := f64(raw)
	if s.is_signed && s.length > 0 && s.length < 64 {
		sign_bit := u64(1) << (s.length - 1)
		if raw & sign_bit != 0 {
			v = f64(i64(raw) - i64(u64(1) << s.length)) // two's-complement negative
		}
	}
	return v * s.factor + s.offset
}

// Decode is which generated accessor gives a field its value (`decode_with`).
pub enum Decode {
	phys   // the physical value in 64-bit float
	phys32 // the same in 32-bit float
	raw    // the raw value itself: factor 1, no offset
}

// has_phys32: whether the signal is narrow enough to have its 32-bit decode tried on every raw value.
pub fn (s Signal) has_phys32() bool {
	return s.length >= 1 && s.length <= 16
}

// decode_with picks the cheapest decode that gives a field of type `typ` exactly what the 64-bit one
// gives. A raw value that already is the field's needs no float. Otherwise 32-bit float is taken only
// if EVERY raw value of the signal comes out the same, which is tried here, so only for a width of up
// to 16 bits; the rest keep 64-bit float.
pub fn (s Signal) decode_with(typ string) Decode {
	if s.factor == 1.0 && s.offset == 0.0 {
		if typ == 'bool' || (!s.is_signed && s.length <= int_bits(typ)) {
			return .raw
		}
	}
	if !s.has_phys32() {
		return .phys
	}
	for r in 0 .. u32(1) << s.length {
		top := s.is_signed && r >> (s.length - 1) != 0
		v := if top { i64(r) - (i64(1) << s.length) } else { i64(r) }
		wide := f64(v) * s.factor + s.offset
		narrow := s.phys32(v) or { return .phys }
		if !same_field(typ, wide, narrow) {
			return .phys
		}
	}
	return .phys32
}

// phys32: raw * factor + offset in 32-bit float, or none where a core that multiplies and adds in one
// step (one rounding) could answer another value than one that rounds twice.
fn (s Signal) phys32(v i64) ?f32 {
	f, o := f32(s.factor), f32(s.offset)
	scaled := f32(f32(v) * f)
	if o == 0 {
		return scaled
	}
	exact := f64(v) * f64(f) // 16 + 24 bits: exact in 64-bit float
	sum := exact + f64(o)
	if sum - exact != f64(o) || sum - f64(o) != exact {
		return none
	}
	twice := f32(scaled + o)
	if f32(sum) != twice {
		return none
	}
	return twice
}

// int_bits: the bits of an unsigned value an integer field of type `typ` holds; 0 for any other type.
fn int_bits(typ string) int {
	return match typ {
		'u8' { 8 }
		'u16' { 16 }
		'u32' { 32 }
		'u64' { 64 }
		'i8' { 7 }
		'i16' { 15 }
		'i32', 'int' { 31 }
		'i64' { 63 }
		else { 0 }
	}
}

// same_field: whether a field of type `typ` gets one value from both. An integer field truncates, and
// a value outside it answers false: what the conversion gives there is the core's own.
fn same_field(typ string, wide f64, narrow f32) bool {
	if typ == 'bool' {
		return (wide != 0.0) == (narrow != 0)
	}
	if typ == 'f32' {
		return f32(wide) == narrow
	}
	bits := int_bits(typ)
	if bits == 0 {
		return wide == f64(narrow)
	}
	lo := if typ.starts_with('u') { 0.0 } else { -f64(u64(1) << bits) }
	hi := if bits == 64 { 18446744073709551616.0 } else { f64(u64(1) << bits) }
	if wide <= lo - 1.0 || wide >= hi {
		return false
	}
	return math.trunc(wide) == math.trunc(f64(narrow))
}

// set_raw writes `raw` into `data` at the signal's bit position. Mirrors
// raw_value for both Intel (little-endian) and Motorola (big-endian) ordering.
pub fn (s Signal) set_raw(mut data []u8, raw u64) {
	if s.byte_order == .little_endian {
		for i in 0 .. s.length {
			g := s.start_bit + i
			byte_idx := g / 8
			bit_idx := g % 8
			if byte_idx >= data.len {
				continue
			}
			mask := u8(1) << bit_idx
			bit := u8((raw >> i) & 1)
			data[byte_idx] = (data[byte_idx] & ~mask) | (bit << bit_idx)
		}
	} else {
		// Motorola: write MSB-first along the same sawtooth as raw_value.
		mut pos := s.start_bit
		for i in 0 .. s.length {
			byte_idx := pos / 8
			bit_idx := pos % 8
			bit := u8((raw >> (s.length - 1 - i)) & 1)
			if byte_idx < data.len {
				mask := u8(1) << bit_idx
				data[byte_idx] = (data[byte_idx] & ~mask) | (bit << bit_idx)
			}
			pos = if bit_idx == 0 { pos + 15 } else { pos - 1 }
		}
	}
}

// encode converts a physical value to raw and writes it into `data`.
pub fn (s Signal) encode(mut data []u8, phys f64) {
	// round half away from zero; a bare `+ 0.5` truncates negatives wrongly.
	mut raw := i64(math.round((phys - s.offset) / s.factor))
	if raw < 0 {
		raw += i64(u64(1) << s.length)
	}
	mask := if s.length >= 64 { ~u64(0) } else { (u64(1) << s.length) - 1 }
	s.set_raw(mut data, u64(raw) & mask)
}

// owns reports whether global bit index `g` (LSB-0 numbering) belongs to this
// signal. Little-endian signals occupy a contiguous range; big-endian (Motorola)
// signals zig-zag across bytes, so we walk the sawtooth to test membership.
pub fn (s Signal) owns(g int) bool {
	if s.byte_order == .little_endian {
		return g >= s.start_bit && g < s.start_bit + s.length
	}
	mut pos := s.start_bit
	for _ in 0 .. s.length {
		if pos == g {
			return true
		}
		pos = if pos % 8 == 0 { pos + 15 } else { pos - 1 }
	}
	return false
}

// signal_at returns the index of the signal owning global bit `g`, or -1.
pub fn (m Message) signal_at(g int) int {
	for i, s in m.signals {
		if s.owns(g) {
			return i
		}
	}
	return -1
}

// multiplexor_index returns the index of the message's multiplexor switch
// signal ('M'), or -1 if the message is not multiplexed.
pub fn (m Message) multiplexor_index() int {
	for i, s in m.signals {
		if s.is_multiplexor {
			return i
		}
	}
	return -1
}

// active_signals returns the signals actually present in `data`: every
// non-multiplexed signal, plus the multiplexed signals whose selector matches
// the current value of the multiplexor switch. For a non-multiplexed message it
// returns all signals unchanged.
pub fn (m Message) active_signals(data []u8) []Signal {
	mux_idx := m.multiplexor_index()
	if mux_idx < 0 {
		return m.signals
	}
	mux_val := m.signals[mux_idx].raw_value(data)
	mut out := []Signal{}
	for s in m.signals {
		if !s.is_multiplexed || u64(s.multiplexor_value) == mux_val {
			out << s
		}
	}
	return out
}

// RawRange is what a sent value may become on the wire, in raw steps: the signal's declared
// [min|max] intersected with what its width holds. `lo` / `hi` are its ends as f64 whole numbers and
// `lo_raw` / `hi_raw` their exact bit patterns (past 2^53 an f64 cannot hold every integer: a 64-bit
// width's top, 2^64 - 1, is the f64 2^64, and comm/com `encode_raw` answers that end with its bits).
// `nan_raw` is raw 0 brought into the range. `named` are the VAL_ entries outside the range — a
// value the database names (0xFF "not available" on a [0|250] signal) is sent as is, never held to
// the range. `note` says why the declared range is not used, where it cannot be ('' = it is).
pub struct RawRange {
pub:
	lo      f64
	hi      f64
	lo_raw  u64
	hi_raw  u64
	nan_raw u64
	mask    u64
	named   []NamedRaw
	note    string
}

// NamedRaw is a VAL_ entry outside the range: its value in raw steps and its bits.
pub struct NamedRaw {
pub:
	steps f64
	raw   u64
	label string
}

// encode_lines: generated V that encodes the f64 expression `phys` into `raw` (u64 bits, masked to the
// width) and `sat` (whether it was held to the range) through comm/com `encode_raw` — THE one send
// encode (docs/communication.md "Sent values outside the signal range"), shared by dbc2cfg's `_set`
// and loom2v's target producers so both put the same bits on the wire. `raw` also names the scratch
// value in raw steps (`<raw>_x`). A VAL_ entry outside the range is let through as itself.
pub fn (s Signal) encode_lines(phys string, raw string, sat string, ind string) ![]string {
	r := s.raw_range()!
	x := '${raw}_x'
	// a negative literal in brackets (-0.0 included): V3 does not parse `x - -40.0`
	off_lit := f64lit(s.offset)
	off := if off_lit.starts_with('-') { '(${off_lit})' } else { off_lit }
	mut g := ['${ind}${x} := (${phys} - ${off}) / ${f64lit(s.factor)}']
	call := 'com.encode_raw(${x}, ${int_f64lit(r.lo)}, ${int_f64lit(r.hi)}, u64(${r.lo_raw}), u64(${r.hi_raw}), u64(${r.nan_raw}), u64(0x${r.mask.hex()}))'
	if r.named.len == 0 {
		g << '${ind}${raw}, ${sat} := ${call}'
		return g
	}
	g << '${ind}mut ${raw}, mut ${sat} := ${call}'
	for n in r.named {
		g << '${ind}if ${sat} && com.round_steps(${x}) == ${int_f64lit(n.steps)} { // VAL_ "${n.label}": outside the range, sent as named'
		g << '${ind}\t${raw} = u64(${n.raw})'
		g << '${ind}\t${sat} = false'
		g << '${ind}}'
	}
	return g
}

// f64lit renders an f64 as a valid V float literal (always with a decimal point).
fn f64lit(x f64) string {
	t := x.str()
	if t.contains('.') || t.contains('e') || t.contains('E') {
		return t
	}
	return t + '.0'
}

// int_f64lit: a whole-number f64 as the V literal of exactly that integer (a shortest decimal
// spelling of a large one could read back as a neighbour).
fn int_f64lit(x f64) string {
	if x >= 18446744073709551616.0 {
		return '18446744073709551616.0' // 2^64: the f64 a 64-bit width's top rounds to
	}
	return if x < 0 { '${i64(x)}.0' } else { '${u64(x)}.0' }
}

// raw_range: a signal's sendable raw values — what comm/com `encode_raw` holds a sent value to
// (docs/communication.md "Sent values outside the signal range"). A DBC range of [0|0] declares none
// (the width is the range); a declared range is converted to raw steps — ceil of the minimum, floor of
// the maximum, so an end that is not on the raw grid is never passed. The conversion is EXACT, on the
// decimals the DBC wrote (raw_steps): in f64, 0.3 / 0.1 is 2.9999999999999996 where the author meant
// 3, while 2^48 + 0.75 is a fraction f64 holds exactly and is meant — no tolerance can tell those apart,
// a decimal can (a no-tolerance rule: nothing is snapped, nothing is rounded away). A declared
// range that cannot be used — factor 0, minimum above maximum, no raw value inside the width — leaves
// the width, said in `note` (loom2v refuses it on a signal a node sends; dbc2cfg warns).
pub fn (s Signal) raw_range() !RawRange {
	n := s.length
	if n < 1 || n > 64 {
		return error('${n} bits — a signal is 1..64 bits')
	}
	mask := if n == 64 { ~u64(0) } else { (u64(1) << n) - 1 }
	mut wlo := 0.0
	mut wlo_raw := u64(0)
	mut whi_raw := mask
	if s.is_signed {
		top := u64(1) << (n - 1)
		wlo = -f64(top) // a power of two: exact
		wlo_raw = top // -2^(n-1), masked to the width
		whi_raw = top - 1
	}
	whi := f64(whi_raw) // exact below 2^53; above, the nearest f64 (encode_raw answers it with whi_raw)
	mut lo := wlo
	mut hi := whi
	mut note := ''
	mut lo_set, mut hi_set := false, false
	mut lo_raw_b, mut hi_raw_b := u64(0), u64(0)
	if s.factor == 0.0 {
		note = 'factor 0: no physical value maps back to a raw one'
	} else if s.minimum > s.maximum {
		note = 'range [${s.minimum}|${s.maximum}] has its minimum above its maximum'
	} else if s.minimum != 0.0 || s.maximum != 0.0 {
		// a negative factor turns the range over: the minimum becomes the top
		a := raw_steps(if s.factor < 0 { s.maximum } else { s.minimum }, s.offset, s.factor)
		z := raw_steps(if s.factor < 0 { s.minimum } else { s.maximum }, s.offset, s.factor)
		wlo_b := if s.is_signed { big.integer_from_i64(i64(wlo)) } else { big.zero_int }
		whi_b := big.integer_from_u64(whi_raw)
		mut rl := a.ceil()
		mut rh := z.floor()
		if rl < wlo_b {
			rl = wlo_b
		}
		if whi_b < rh {
			rh = whi_b
		}
		if rh < rl {
			note = 'range [${s.minimum}|${s.maximum}] holds no raw value the ${n}-bit width carries'
		} else {
			if rl != wlo_b {
				lo_raw_b = big_raw(rl, mask)
				lo = big_f64(rl)
				lo_set = true
			}
			if rh != whi_b {
				hi_raw_b = big_raw(rh, mask)
				hi = big_f64(rh)
				hi_set = true
			}
		}
	}
	lo_raw := if lo_set { lo_raw_b } else { wlo_raw }
	hi_raw := if hi_set { hi_raw_b } else { whi_raw }
	nan_raw := if lo > 0 {
		lo_raw
	} else if hi < 0 {
		hi_raw
	} else {
		u64(0)
	}
	mut named := []NamedRaw{}
	mut keys := s.values.keys()
	keys.sort()
	mut seen := map[u64]bool{}
	for key in keys {
		// a negative key of a signed signal is parsed as the 64-bit two's complement (-128 is
		// 0xFF..80): sign-extended from the width, it is that width's pattern (0x80)
		k := if key > mask && s.is_signed && n < 64 && key | mask == ~u64(0)
			&& key & (u64(1) << (n - 1)) != 0 {
			key & mask
		} else {
			key
		}
		if k > mask || k in seen {
			continue // not a value of this width, or one already listed
		}
		seen[k] = true
		steps := if s.is_signed && n < 64 && k & (u64(1) << (n - 1)) != 0 {
			f64(i64(k | ~mask)) // sign-extended
		} else if s.is_signed {
			f64(i64(k))
		} else {
			f64(k)
		}
		if steps < lo || steps > hi {
			named << NamedRaw{
				steps: steps
				raw:   k
				label: s.values[key] or { '' }
			}
		}
	}
	return RawRange{
		lo:      lo
		hi:      hi
		lo_raw:  lo_raw
		hi_raw:  hi_raw
		nan_raw: nan_raw
		mask:    mask
		named:   named
		note:    note
	}
}

// init_raw: the raw bits a signal holds before anything has been sent for it — what every emitter
// starts the signal's PDU with, so a field nobody has published yet goes out in range rather than as
// raw 0 (docs/communication.md "Initial values"). The DBC's GenSigStartValue where the signal declares
// one: a RAW value, which must be a whole number inside the signal's raw range (raw_range) or a VAL_
// entry the send rule lets through as named — anything else is refused. Otherwise the physical value
// nearest 0 inside [min|max], through comm/com encode_raw, the one send encode (a start value inside
// the range is what encode_raw sends for it, so its bits are taken exactly). An initial value is
// never a saturation.
pub fn (s Signal) init_raw() !u64 {
	r := s.raw_range() or { return error('signal "${s.name}": ${err}') }
	if r.note != '' {
		return error('signal "${s.name}": ${r.note} — a signal of a sent PDU starts at a value inside its range, so the range must hold one')
	}
	if s.start_value == '' {
		// physical 0 in raw steps, rounded and held to the range: the in-range value nearest 0
		raw, _ := com.encode_raw((0.0 - s.offset) / s.factor, r.lo, r.hi, r.lo_raw, r.hi_raw,
			r.nan_raw, r.mask)
		return raw
	}
	v := whole_literal(s.start_value) or {
		return error('signal "${s.name}": GenSigStartValue "${s.start_value}" is not a whole raw value')
	}
	n := s.length
	if !(v < steps_of(r.lo_raw, s.is_signed, n)) && !(steps_of(r.hi_raw, s.is_signed, n) < v) {
		return big_raw(v, r.mask) // inside the range: what encode_raw sends for it, the value itself
	}
	for nr in r.named {
		if steps_of(nr.raw, s.is_signed, n) == v {
			return nr.raw // a VAL_ entry outside the range: sent as named, as encode_lines sends it
		}
	}
	return error('signal "${s.name}": GenSigStartValue ${s.start_value} is outside its raw range ${int_f64lit(r.lo)}..${int_f64lit(r.hi)} — the initial value must be one the signal can be sent with')
}

// init_payload: the message's payload before anything has been sent — every signal at its init_raw
// (only the multiplexed signals its multiplexor's initial value selects), `dlc` bytes. loom2v emits
// it as the starting bytes of every frame of this message a node sends (pdu_init_lines).
pub fn (m Message) init_payload() ![]u8 {
	if m.dlc < 0 || m.dlc > 64 {
		return error('message "${m.name}": a DLC of ${m.dlc} bytes is no CAN payload')
	}
	mut data := []u8{len: m.dlc}
	// every signal's initial value is judged, a multiplexed page not selected at start included
	mut raws := []u64{cap: m.signals.len}
	for s in m.signals {
		raws << s.init_raw() or { return error('message "${m.name}": ${err}') }
		for g in 0 .. 64 * 8 {
			if g >= m.dlc * 8 && s.owns(g) {
				return error('message "${m.name}": signal "${s.name}" reaches past its ${m.dlc}-byte payload, so its initial value would be cut')
			}
		}
	}
	mux := m.multiplexor_index()
	sel := if mux >= 0 { raws[mux] } else { u64(0) }
	for i, s in m.signals {
		if s.is_multiplexed && u64(s.multiplexor_value) != sel {
			continue
		}
		s.set_raw(mut data, raws[i])
	}
	return data
}

// whole_literal: an integer written in decimal, optionally signed, with an all-zero fraction allowed
// ("12", "-3", "12.0"); none for anything else.
fn whole_literal(t string) ?big.Integer {
	mut d := t.trim_space()
	if dot := d.index('.') {
		if !d[dot + 1..].bytes().all(it == `0`) {
			return none
		}
		d = d[..dot]
	}
	neg := d.starts_with('-')
	if neg || d.starts_with('+') {
		d = d[1..]
	}
	if d.len == 0 || !d.bytes().all(it.is_digit()) {
		return none
	}
	v := big.integer_from_string(d) or { return none }
	return if neg { v.neg() } else { v }
}

// steps_of: a raw bit pattern of an `n`-bit signal as the integer it means (sign-extended if signed).
pub fn steps_of(raw u64, signed bool, n int) big.Integer {
	if signed && raw & (u64(1) << (n - 1)) != 0 {
		ext := if n == 64 { raw } else { raw | ~((u64(1) << n) - 1) }
		return big.integer_from_i64(i64(ext))
	}
	return big.integer_from_u64(raw)
}

// Ratio is an exact rational num / den (den > 0).
pub struct Ratio {
pub:
	num big.Integer
	den big.Integer
}

pub fn (r Ratio) floor() big.Integer {
	if !(r.num < big.zero_int) {
		return r.num / r.den
	}
	return ((r.num.neg() + r.den - big.one_int) / r.den).neg()
}

pub fn (r Ratio) ceil() big.Integer {
	return Ratio{r.num.neg(), r.den}.floor().neg()
}

// whole: whether the ratio is an integer
pub fn (r Ratio) whole() bool {
	return r.floor() * r.den == r.num
}

// below / above: whether the ratio is less / greater than the integer v
pub fn (r Ratio) below(v big.Integer) bool {
	return r.num < v * r.den
}

pub fn (r Ratio) above(v big.Integer) bool {
	return v * r.den < r.num
}

// phys_steps: raw step k as a physical value, k * factor + offset, EXACTLY — each operand taken as
// the shortest decimal that is that f64, as raw_steps takes them (its inverse).
pub fn phys_steps(k big.Integer, offset f64, factor f64) Ratio {
	mo, eo := dec_of(offset)
	mf, ef := dec_of(factor)
	e := if ef < eo { ef } else { eo }
	num := k * mf * pow10(ef - e) + mo * pow10(eo - e) // k * factor + offset = num * 10^e
	if e >= 0 {
		return Ratio{num * pow10(e), big.one_int}
	}
	return Ratio{num, pow10(-e)}
}

// raw_steps: (phys - offset) / factor EXACTLY, each operand taken as the shortest decimal that is
// that f64 — the number the DBC wrote (655.35, 0.01), not its binary neighbour.
pub fn raw_steps(phys f64, offset f64, factor f64) Ratio {
	mv, ev := dec_of(phys)
	mo, eo := dec_of(offset)
	mf, ef := dec_of(factor)
	e := if ev < eo { ev } else { eo }
	num := mv * pow10(ev - e) - mo * pow10(eo - e) // (phys - offset) = num * 10^e
	mut n := num
	mut d := mf
	if e >= ef {
		n = num * pow10(e - ef)
	} else {
		d = mf * pow10(ef - e)
	}
	if d < big.zero_int {
		return Ratio{n.neg(), d.neg()}
	}
	return Ratio{n, d}
}

fn pow10(k int) big.Integer {
	return big.integer_from_int(10).pow(u32(k))
}

// dec_of: x as m * 10^e, from its shortest round-trip spelling (V's f64 str: "655.35", "1e+300").
fn dec_of(x f64) (big.Integer, int) {
	t := x.str()
	mut mant := t
	mut e := 0
	if i := t.index('e') {
		mant = t[..i]
		e = t[i + 1..].int()
	}
	neg := mant.starts_with('-')
	if neg {
		mant = mant[1..]
	}
	mut digits := mant
	if dot := mant.index('.') {
		digits = mant[..dot] + mant[dot + 1..]
		e -= mant.len - dot - 1
	}
	mut m := big.integer_from_string(digits) or { big.zero_int }
	if neg {
		m = m.neg()
	}
	return m, e
}

// big_raw / big_f64: a raw step inside the width as its bits (two's complement when negative) and
// as the nearest f64 (exact below 2^53; encode_raw answers a rounded end with its exact bits).
fn big_raw(v big.Integer, mask u64) u64 {
	t := v.str()
	return if t.starts_with('-') { u64(t.i64()) & mask } else { t.u64() & mask }
}

fn big_f64(v big.Integer) f64 {
	t := v.str()
	return if t.starts_with('-') { f64(t.i64()) } else { f64(t.u64()) }
}
