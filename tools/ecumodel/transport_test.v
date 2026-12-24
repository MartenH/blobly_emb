module ecumodel

import toml
import tools.cfgschema

// transport_of: signal A's transport in a config that states `extra` on it
fn transport_of(extra string) string {
	doc := toml.parse_text('[[signal]]\nname = "A"\n${extra}\n') or { panic(err) }
	return signal_transports(doc)['A']
}

const p_to_q = 'from = "p"\nto = "q"\n'

fn test_the_transport_is_the_stated_one_else_the_schema_default() {
	for tr in ['double', 'triple', 'seqlock'] {
		assert transport_of(p_to_q + 'transport = "${tr}"') == tr
	}
	def := cfgschema.ecu.key('signal', 'transport').def.trim('"')
	assert transport_of(p_to_q) == def
	assert def in cfgschema.ecu.key('signal', 'transport').choices
}

fn test_an_io_signal_is_triple_whatever_the_default() {
	assert transport_of('from = "io"\nto = "p"') == 'triple'
	assert transport_of('from = "p"\nto = "io"') == 'triple'
}

fn test_a_transport_with_no_backend_is_not_offered() {
	row := cfgschema.ecu.key('signal', 'transport')
	assert row.choices == ['double', 'triple', 'seqlock']
}

fn warnings(src string) []string {
	return unused_transports(toml.parse_text(src) or { panic(err) })
}

fn test_a_target_that_states_a_transport_is_told_it_has_no_effect() {
	stated := '[[signal]]\nname = "A"\ntransport = "seqlock"\n[[signal]]\nname = "B"\n[[signal]]\nname = "C"\ntransport = "triple"\n'
	for kind in ['threadx', 'baremetal'] {
		w := warnings('[target]\nkind = "${kind}"\n' + stated)
		assert w.len == 1
		assert w[0].contains('"A", "C"') && !w[0].contains('"B"'), w[0]
	}
	assert warnings(stated) == [], 'on the host the key is used'
	assert warnings('[target]\nkind = "threadx"\n[[signal]]\nname = "B"\n') == []
}
