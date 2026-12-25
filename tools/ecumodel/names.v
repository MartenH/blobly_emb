module ecumodel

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

// signal_max: the most bytes one signal may take in memory, on any path — one CAN-FD frame's
// payload, and the slot every latest-value transport has (osal_native.c, boards/common/ioc.h IOC_MAX;
// xioc.h XIOC_MAX_WORDS). Anything larger is a [[bulk]] block, not a signal (REQ-INV-006).
pub const signal_max = 64

// signal_struct_size: the bytes of the struct generated for a signal whose fields have these types,
// in declaration order — each aligned to its own size, the whole to the largest, as C lays it out.
pub fn signal_struct_size(types []string) int {
	mut off := 0
	mut align := 1
	for t in types {
		n := match scalar_width(t) {
			0 {
				if t == 'RxStatus' { 1 } else { 8 }
			} // an enum of u8; else unknown, so the widest
			else { scalar_width(t) }
		}
		off = (off + n - 1) / n * n + n
		if n > align {
			align = n
		}
	}
	return (off + align - 1) / align * align
}

// validate_signal_sizes: every signal fits signal_max, wherever its ends sit today. The transports
// drop a larger payload without a word, and one between two FBs of one thread would stop working
// the day an FB moved. Padding counts: a signal can fit the wire and still overflow the slot.
fn validate_signal_sizes(doc toml.Doc) []string {
	mut errs := []string{}
	for sg in toml_arr(doc, 'signal') {
		sm := sg.as_map()
		fields := (sm['fields'] or { continue }).as_map()
		size := signal_struct_size(fields.values().map(it.string().trim_space()))
		if size > signal_max {
			errs << 'signal "${str_of(sm, 'name')}" in-memory struct is ${size} bytes after alignment — a signal carries at most ${signal_max} (one CAN-FD frame; IOC_MAX): reorder or shrink its fields, split it, or send the data as a [[bulk]] block'
		}
	}
	return errs
}

// validate_signal_field_types: a signal is the same bytes on every image that carries it. `int`,
// `uint`, `isize` and `usize` are the word of whatever builds it — 32 bits on a core, 64 on the
// host under V3 — so a payload inside the IOC's 64 bytes on target can be over them on the host,
// where it is dropped. An array field makes V3 move each port snapshot holding it to the heap,
// since the snapshot's address goes to C: a leak per handler run on the host, a halt on target.
fn validate_signal_field_types(doc toml.Doc) []string {
	mut errs := []string{}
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
				errs << 'signal "${name}" field "${fname}" is an array (`${typ}`), which V3 moves to the heap in every port holding it: use scalar fields'
			}
		}
	}
	return errs
}
