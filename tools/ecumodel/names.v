module ecumodel

import comm.someip
import toml

// The naming rule, config name -> generated identifier (docs/um/fb-programming-model.md
// "Names"). Every generator that turns a name into an identifier calls snake_name, and every
// scope those identifiers land in is checked with a SnakeScope, so what the validator refuses
// and what a generator emits cannot drift apart.

// snake_name is THE snake-case normalization generated identifiers use. A capital starts a
// word after a lowercase letter or a digit, and an acronym is a word of its own: the last
// capital of a run starts the next word when a lowercase letter follows it, so `ABSActive` ->
// `abs_active` and `LED5State` -> `led5_state`. Any other character becomes `_`.
pub fn snake_name(name string) string {
	mut out := []u8{}
	for i, c in name {
		is_upper := c >= `A` && c <= `Z`
		if is_upper && i > 0 {
			prev := name[i - 1]
			next_lower := i + 1 < name.len && name[i + 1] >= `a` && name[i + 1] <= `z`
			if (prev >= `a` && prev <= `z`) || (prev >= `0` && prev <= `9`)
				|| (prev >= `A` && prev <= `Z` && next_lower) {
				out << `_`
			}
		}
		if (c >= `a` && c <= `z`) || (c >= `0` && c <= `9`) {
			out << c
		} else if is_upper {
			out << c + 32
		} else {
			out << `_`
		}
	}
	return out.bytestr()
}

// pascal_ok reports whether s is PascalCase — [A-Z][A-Za-z0-9]* — the one spelling a name we
// own may take in config (an FB, an internal signal, a fault). With no `_` allowed, two
// spellings of one name (`EngineOverRev`, `Engine_Over_Rev`) cannot both exist. Names a DBC
// owns (bus signals and frames) are exempt: they are the bus owner's, not ours.
pub fn pascal_ok(s string) bool {
	if s == '' || !(s[0] >= `A` && s[0] <= `Z`) {
		return false
	}
	for c in s {
		if !((c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`)) {
			return false
		}
	}
	return true
}

// SnakeScope is one generated namespace (the signals, the FBs, one FB's faults, one DBC's
// frames, ...). add refuses a name whose identifier is already taken there — an exact repeat,
// or a different spelling that snakes to the same identifier (`AbsActive` / `ABSActive`).
pub struct SnakeScope {
	what string // the kind, for the message: 'signal', 'fb', 'fault of Brake', ...
mut:
	seen map[string]string // identifier -> the name that took it
}

pub fn snake_scope(what string) SnakeScope {
	return SnakeScope{
		what: what
	}
}

// add takes name's identifier, or returns the error when it is already taken (none = free).
pub fn (mut s SnakeScope) add(name string) ?string {
	id := snake_name(name)
	if prev := s.seen[id] {
		if prev == name {
			return 'duplicate ${s.what} "${name}"'
		}
		return '${s.what} "${name}" collides with "${prev}": both generate `${id}`'
	}
	s.seen[id] = name
	return none
}

// validate_signal_names: every [[signal]] has a name that is an identifier, unique in the
// signal scope after snake-casing; a signal no bus carries is ours, so it is also PascalCase. A
// signal a bus carries is named by the DBC (the signal-name contract, docs/ways-of-working.md),
// so it gets the scope check but not the spelling rule.
fn validate_signal_names(doc toml.Doc, bus_names map[string]bool) []string {
	mut errs := []string{}
	mut scope := snake_scope('signal')
	for sg in toml_arr(doc, 'signal') {
		sm := sg.as_map()
		name := str_of(sm, 'name')
		if 'name' !in sm {
			errs << 'a [[signal]] is missing `name`'
			continue
		}
		on_bus := str_of(sm, 'from') in bus_names || str_of(sm, 'to') in bus_names
		if on_bus && !ident_ok(name) {
			errs << 'signal name "${name}" is not a valid identifier ([A-Za-z_][A-Za-z0-9_]*)'
			continue
		}
		if !on_bus && !pascal_ok(name) {
			errs << 'signal name "${name}" is not PascalCase ([A-Z][A-Za-z0-9]*) — a signal no bus carries is named here, in the one spelling'
			continue
		}
		if e := scope.add(name) {
			errs << e
		}
	}
	return errs
}

// signal_max: the most bytes one signal may take in memory on every path but a SOME/IP event's — one
// CAN-FD frame's payload, and the most the channel between two cores carries (xioc.h
// XIOC_MAX_WORDS). Anything larger is a [[bulk]] block, not a signal (REQ-INV-006).
pub const signal_max = 64

// event_max: the most payload one SOME/IP event carries, its E2E trailer included: with the SOME/IP,
// UDP and IP headers it is one Ethernet packet, never two. A signal an event carries may take as much
// in memory (boards/common/ioc.h IOC_MAX).
pub const event_max = someip.max_event

// e2e_event_max: an event's payload under E2E Profile 1.
pub const e2e_event_max = 64

// array_type: `[50]f32` as its element type and count; a type that is no array of a fixed-width scalar
// has none.
pub fn array_type(t string) ?(string, int) {
	if !t.starts_with('[') || !t.contains(']') {
		return none
	}
	digits := t[1..].all_before(']')
	elem := t.all_after(']')
	if scalar_width(elem) == 0 || digits.len == 0 || digits.len > 4 || digits.starts_with('0')
		|| !digits.bytes().all(it.is_digit()) {
		return none
	}
	return elem, digits.int()
}

// field_width: the bytes a field takes on the wire of a SOME/IP event, 0 for a type it cannot carry.
// An array is its elements in order, with nothing between them.
pub fn field_width(t string) int {
	elem, n := array_type(t) or { return scalar_width(t) }
	return n * scalar_width(elem)
}

// signal_struct_size: the bytes of the struct generated for a signal whose fields have these types,
// in declaration order — each aligned to its own size (an array to its element's), the whole to the
// largest, as C lays it out.
pub fn signal_struct_size(types []string) int {
	mut off := 0
	mut align := 1
	for t in types {
		elem, count := array_type(t) or { t, 1 }
		n := match scalar_width(elem) {
			0 {
				if t == 'RxStatus' { 1 } else { 8 }
			} // an enum of u8; else unknown, so the widest
			else { scalar_width(elem) }
		}
		off = (off + n - 1) / n * n + n * count
		if n > align {
			align = n
		}
	}
	return (off + align - 1) / align * align
}

// event_signals: the signals SOME/IP events carry, by the frames of the eth bus.
fn event_signals(doc toml.Doc) map[string]bool {
	mut out := map[string]bool{}
	eth := eth_bus_of(doc)
	if eth == '' {
		return out
	}
	for f in toml_arr(doc, 'frame') {
		fm := f.as_map()
		if str_of(fm, 'bus') == eth {
			for s in arr_of(fm, 'signals') {
				out[s.string()] = true
			}
		}
	}
	return out
}

// validate_signal_sizes: every signal fits signal_max, wherever its ends sit today, or event_max where
// a SOME/IP event carries it. The transports drop a larger payload without a word, and one between two
// FBs of one thread would stop working the day an FB moved. Padding counts: a signal can fit the wire
// and still overflow the slot.
fn validate_signal_sizes(doc toml.Doc) []string {
	mut errs := []string{}
	of_event := event_signals(doc)
	for sg in toml_arr(doc, 'signal') {
		sm := sg.as_map()
		fields := (sm['fields'] or { continue }).as_map()
		name := str_of(sm, 'name')
		size := signal_struct_size(fields.values().map(it.string().trim_space()))
		if name in of_event {
			if size > event_max {
				errs << 'signal "${name}" in-memory struct is ${size} bytes after alignment — a signal of a SOME/IP event carries at most ${event_max} (one Ethernet packet; IOC_MAX): reorder or shrink its fields, or split it'
			}
		} else if size > signal_max {
			errs << 'signal "${name}" in-memory struct is ${size} bytes after alignment — a signal carries at most ${signal_max} (one CAN-FD frame): reorder or shrink its fields, split it, or send the data as a [[bulk]] block'
		}
	}
	return errs
}

// validate_signal_field_types: a signal is the same bytes on every image that carries it. `int`,
// `uint`, `isize` and `usize` are the word of whatever builds it — 32 bits on a core, 64 on the
// host under V3 — so a payload inside its cell's bytes on target can be over them on the host,
// where it is dropped. An array is a field of a SOME/IP event's signal, whose layout says where each
// element lies: the other paths carry a signal field by field, in words (between cores, in the
// journal) or as the DBC packs it.
fn validate_signal_field_types(doc toml.Doc) []string {
	mut errs := []string{}
	of_event := event_signals(doc)
	for sg in toml_arr(doc, 'signal') {
		sm := sg.as_map()
		fields := (sm['fields'] or { continue }).as_map()
		name := str_of(sm, 'name')
		mut fnames := fields.keys()
		fnames.sort()
		for fname in fnames {
			typ := (fields[fname] or { continue }).string().trim_space()
			if typ in ['int', 'uint', 'isize', 'usize'] {
				errs << 'signal "${name}" field "${fname}" is `${typ}`, which is 32 bits on a core and 64 on the host: give it a width (i32, u32, i64, u64)'
			} else if typ.starts_with('[') {
				if _, _ := array_type(typ) {
					if name !in of_event {
						errs << 'signal "${name}" field "${fname}" is an array (`${typ}`), which only a signal of a SOME/IP event carries (an eth [[frame]] naming it): use scalar fields, or send the data as a [[bulk]] block'
					} else if 'persist' in sm {
						errs << 'signal "${name}" field "${fname}" is an array (`${typ}`) and the signal is persistent: the journal keeps scalar fields'
					}
				} else {
					errs << 'signal "${name}" field "${fname}" is `${typ}`: an array is a count and a fixed-width scalar, as `[50]f32`'
				}
			}
		}
	}
	return errs
}
