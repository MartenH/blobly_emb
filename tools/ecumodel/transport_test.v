module ecumodel

import os
import toml
import tools.cfgschema

// transport_of: signal A's transport in a config that states `extra` on it
fn transport_of(extra string) string {
	doc := toml.parse_text('[[signal]]\nname = "A"\n${extra}\n') or { panic(err) }
	return signal_transports(doc)['A']
}

const p_to_q = 'from = "p"\nto = "q"\n'

fn test_the_transport_is_the_stated_one_else_the_schema_default() {
	for tr in ['triple', 'seqlock'] {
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
	assert row.choices == ['triple', 'seqlock']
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
	// with no [isotp] nothing serves the DID on a bus, so there is no second reader
	unserved := speed_did.all_after('tx_id = 0x7E8\n')
	assert transports(host_node + unserved)['Speed'] == 'triple'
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
	// seqlock's readers write nothing, so it stays what the author stated
	src := stated('seqlock') + second_reader('Speed')
	assert errs(src) == []
	assert transports(src)['Speed'] == 'seqlock'
}

// n u32 fields between the two ends
fn wide_signal(n int, from string, to string) string {
	mut fields := []string{}
	for i in 0 .. n {
		fields << 'f${i} = "u32"'
	}
	return host_node +
		'[[signal]]\nname = "Wide"\nfields = { ${fields.join(', ')} }\nfrom = "${from}"\nto = "${to}"\n'
}

// The transports drop a payload over 64 bytes without a word, so the build refuses it: between
// partitions, and inside one too, where it would break the day an FB moved (REQ-INV-006).
fn test_a_signal_over_64_bytes_is_refused_on_every_path() {
	for ends in [['p', 'q'], ['p', 'p'], ['p', 'can0'], ['can0', 'p']] {
		errs := fn [ends] (n int) []string {
			doc := toml.parse_text(wide_signal(n, ends[0], ends[1])) or { panic(err) }
			return validate(doc).filter(it.contains('in-memory struct'))
		}
		assert errs(16) == [], ends.str()
		over := errs(17)
		assert over.len == 1 && over[0].contains('"Wide"') && over[0].contains('is 68 bytes'), over.str()
	}
}

fn test_a_signal_struct_is_sized_as_c_lays_it_out() {
	assert signal_struct_size([]) == 0
	assert signal_struct_size(['u8', 'u64', 'u8']) == 24
	assert signal_struct_size(['u16', 'RxStatus', 'u32']) == 8
}

// the bound is the one the transports have
fn test_the_signal_bound_is_the_transports() {
	host := os.read_file(os.join_path(@VMODROOT, 'osal', 'osal_native.c')) or { panic(err) }
	assert host.contains('#define IOC_MAX   ${signal_max}\n')
	board := os.read_file(os.join_path(@VMODROOT, 'boards', 'common', 'ioc.h')) or { panic(err) }
	assert board.contains('#define IOC_MAX ${signal_max}\n')
	cross := os.read_file(os.join_path(@VMODROOT, 'boards', 'common', 'xioc.h')) or { panic(err) }
	assert cross.contains('XIOC_MAX_WORDS ${signal_max / 4}')
}
