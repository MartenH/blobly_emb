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

// two partitions and a CAN bus: Speed goes from the bus to `p`, whose fb reads it
const host_node = '
[bus.can0]
interface = "vcan0"
[[partition]]
name = "p"
core = 0
  [[partition.thread]]
  name = "p_main"
  priority = 10
[[partition]]
name = "q"
core = 1
  [[partition.thread]]
  name = "q_main"
  priority = 10
[[signal]]
name = "Speed"
fields = { kph = "u16" }
from = "can0"
to = "p"
[[signal]]
name = "Lamp"
fields = { on = "bool" }
from = "p"
to = "can0"
[[fb]]
name = "A"
thread = "p_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  reads = ["Speed"]
  writes = ["Lamp"]
'

const speed_did = '
[isotp]
bus = "can0"
rx_id = 0x7E0
tx_id = 0x7E8
[[did]]
id = 0xF1A0
signal = "Speed"
[[did]]
id = 0xF1A1
signal = "Lamp"
'

fn second_reader(sig string) string {
	return '
[[fb]]
name = "B"
thread = "q_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  reads = ["${sig}"]
'
}

fn transports(src string) map[string]string {
	return signal_transports(toml.parse_text(src) or { panic(err) })
}

fn test_a_signal_several_host_threads_read_is_not_triple_by_default() {
	one := transports(host_node)
	assert one['Speed'] == 'triple' && one['Lamp'] == 'triple'
	// a live DID is read by the bus's bridge: a second reader of a received signal, and the same
	// one of a signal that bridge already sends
	did := transports(host_node + speed_did)
	assert did['Speed'] == 'seqlock' && did['Lamp'] == 'triple'
	// served on another bus than the one the signal goes to, it is a second reader there too
	two_buses := '[bus.can1]\ninterface = "vcan1"\n' + host_node +
		speed_did.replace('bus = "can0"', 'bus = "can1"')
	assert transports(two_buses)['Lamp'] == 'seqlock'
	assert transports(host_node + second_reader('Speed'))['Speed'] == 'seqlock'
	assert transports(host_node + second_reader('Lamp'))['Lamp'] == 'seqlock'
	// a second fb on the same thread is the same reader
	same := second_reader('Speed').replace('q_main', 'p_main')
	assert transports(host_node + same)['Speed'] == 'triple'
	// on a board each reader has a cell of its own, and the key means nothing
	assert transports('[target]\nkind = "threadx"\n' + host_node + second_reader('Speed'))['Speed'] == 'triple'
}

fn test_a_stated_triple_with_two_readers_is_refused() {
	stated := fn (tr string) string {
		return host_node.replace('to = "p"\n', 'to = "p"\ntransport = "${tr}"\n')
	}
	errs := fn (src string) []string {
		return validate(toml.parse_text(src) or { panic(err) })
	}
	assert errs(stated('triple')) == []
	two := errs(stated('triple') + second_reader('Speed'))
	assert two.len == 1, two.str()
	assert two[0].contains('signal "Speed"') && two[0].contains('partition "p" and partition "q"')
	assert errs(stated('triple') + speed_did).len == 1
	// the two whose readers write nothing stay what the author stated
	for tr in ['double', 'seqlock'] {
		src := stated(tr) + second_reader('Speed')
		assert errs(src) == []
		assert transports(src)['Speed'] == tr
	}
}
