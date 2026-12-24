module ecumodel

import toml
import tools.cfgschema

// A signal's IOC transport — the ONE place `[[signal]] transport` is read, so the channel table
// (cfg2v), the glue's calls (loom2v) and the signal map (sigmap) name the same algorithm. Its
// values and its default are the schema row's (tools/cfgschema).

// signal_transports: each signal's host IOC algorithm, by name. An io signal's is derived
// (docs/io.md), never configured. A value with no backend stops the generator: ecucheck has
// already refused it, and building it as something else is the one answer that is never right.
pub fn signal_transports(doc toml.Doc) map[string]string {
	row := cfgschema.ecu.key('signal', 'transport')
	ends, _ := signal_endpoints(doc)
	mut out := map[string]string{}
	for sg in toml_arr(doc, 'signal') {
		sm := sg.as_map()
		name := str_of(sm, 'name')
		e := ends[name] or { SigEnds{} }
		if e.from == 'io' || e.to == 'io' {
			out[name] = 'triple'
			continue
		}
		tr := if v := sm['transport'] { v.string() } else { row.def.trim('"') }
		if tr !in row.choices {
			panic('ecu.toml: signal "${name}" transport = "${tr}" is not one of ${row.choices.join(', ')}')
		}
		out[name] = tr
	}
	return out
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
