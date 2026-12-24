module ecumodel

import toml
import tools.cfgschema

// A signal's IOC transport — the ONE place `[[signal]] transport` is read, so the channel table
// (cfg2v), the glue's calls (loom2v) and the signal map (sigmap) name the same algorithm. Its
// values and its default are the schema row's (tools/cfgschema).

// signal_transports: each signal's host IOC algorithm, by name. An io signal's is derived
// (docs/io.md), never configured. A signal that states none takes the schema's default, triple:
// what a board uses between two threads. A triple buffer has ONE reader, though (acquiring swaps
// a buffer out from under any other), so a signal that several host threads read takes seqlock,
// whose readers write nothing. A value with no backend stops the generator: ecucheck has
// already refused it, and building it as something else is the one answer that is never right.
pub fn signal_transports(doc toml.Doc) map[string]string {
	row := cfgschema.ecu.key('signal', 'transport')
	ends, _ := signal_endpoints(doc)
	readers := host_readers(doc, ends)
	mut out := map[string]string{}
	for sg in toml_arr(doc, 'signal') {
		sm := sg.as_map()
		name := str_of(sm, 'name')
		e := ends[name] or { SigEnds{} }
		if e.from == 'io' || e.to == 'io' {
			out[name] = 'triple'
			continue
		}
		tr := if v := sm['transport'] {
			v.string()
		} else if (readers[name] or { []string{} }).len > 1 {
			'seqlock'
		} else {
			row.def.trim('"')
		}
		if tr !in row.choices {
			panic('ecu.toml: signal "${name}" transport = "${tr}" is not one of ${row.choices.join(', ')}')
		}
		out[name] = tr
	}
	return out
}

// host_readers: the threads of a HOST node that read each signal's channel — one per partition,
// whose FBs share it, and one per bus: the bridge of the bus the signal goes to, and the bridge
// that serves [isotp], for a signal a [[did]] reads. Empty for a [target] node, whose cells are
// the board glue's, and without the io and eth signals, which validate_io and validate_someip
// hold to one reader whatever the transport, and the local ones, which have no channel.
fn host_readers(doc toml.Doc, ends map[string]SigEnds) map[string][]string {
	mut out := map[string][]string{}
	if _ := doc.value_opt('target') {
		return out
	}
	buses := if bv := doc.value_opt('bus') { bv.as_map() } else { map[string]toml.Any{} }
	eth := eth_bus_of(doc)
	fbs := fb_places(doc)
	diag_bus := if iv := doc.value_opt('isotp') { str_of(iv.as_map(), 'bus') } else { '' }
	dids := toml_arr(doc, 'did').map(str_of(it.as_map(), 'signal'))
	for name, e in ends {
		if e.from == e.to || 'io' in [e.from, e.to] || (eth != '' && eth in [e.from, e.to]) {
			continue
		}
		mut who := []string{}
		for fb in fbs {
			ctx := 'partition "${fb.part}"'
			if name in fb.reads && ctx !in who {
				who << ctx
			}
		}
		mut bridges := []string{}
		if e.to in buses {
			bridges << e.to
		}
		if name in dids && diag_bus !in bridges {
			bridges << diag_bus
		}
		for b in bridges {
			who << 'the bridge of bus "${b}"'
		}
		out[name] = who
	}
	return out
}

// shared_triple_errors: a signal that states `transport = "triple"` and is read on more than one
// host thread. Two readers would take the buffer from each other and could read a torn value, so
// it is refused rather than changed to what the author did not write.
fn shared_triple_errors(doc toml.Doc, ends map[string]SigEnds) []string {
	readers := host_readers(doc, ends)
	mut errs := []string{}
	for sg in toml_arr(doc, 'signal') {
		sm := sg.as_map()
		name := str_of(sm, 'name')
		who := readers[name] or { continue }
		if who.len > 1 && str_of(sm, 'transport') == 'triple' {
			errs << 'signal "${name}" states transport = "triple", which has one reader, and is read by ${who.join(' and ')} — use "seqlock", or leave `transport` out'
		}
	}
	return errs
}

// unused_transports: a warning for the signals of a TARGET node that state a `transport`. The key
// selects the host's algorithm only: on a board the mechanism follows from where the FBs sit (a
// plain field on one thread, the triple buffer between threads, xioc across cores), so the line
// has no effect there. A warning and not an error, because the image is right without it: the
// board's mechanisms never tear, whichever host algorithm was asked for.
pub fn unused_transports(doc toml.Doc) []string {
	if _ := doc.value_opt('target') {
	} else {
		return []
	}
	mut names := []string{}
	for sg in toml_arr(doc, 'signal') {
		sm := sg.as_map()
		if 'transport' in sm {
			names << str_of(sm, 'name')
		}
	}
	if names.len == 0 {
		return []
	}
	return [
		'`transport` has no effect on a [target] node, where the generator picks the mechanism from where the fbs sit; stated by signal ${names.map('"${it}"').join(', ')} — leave it out',
	]
}
