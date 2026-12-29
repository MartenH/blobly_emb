module ecumodel

import os
import toml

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

const target = '[target]\nkind = "threadx"\n'

// cells: each cell of a config as `<signal> <reader>`
fn cells(src string) []string {
	return host_cells(toml.parse_text(src) or { panic(err) }).map('${it.sig} ${it.reader}'.trim_space())
}

// wide: the same node with a Speed that does not fit a word
fn wide(src string) string {
	return src.replace('fields = { kph = "u16" }', 'fields = { kph = "f32", raw = "u16" }')
}

fn test_one_reading_thread_is_one_cell() {
	assert cells(host_node) == ['Speed', 'Lamp']
	assert cells(wide(host_node)) == ['Speed', 'Lamp']
	// a second fb on the same thread is the same reader
	same := second_reader('Speed').replace('q_main', 'p_main')
	assert cells(wide(host_node + same)) == ['Speed', 'Lamp']
	// with no [isotp] nothing serves the DID on a bus, so there is no second reader
	unserved := speed_did.all_after('tx_id = 0x7E8\n')
	assert cells(wide(host_node + unserved)) == ['Speed', 'Lamp']
}

fn test_a_wide_signal_has_a_cell_for_each_reading_thread() {
	assert cells(wide(host_node + second_reader('Speed'))) == ['Speed partition:p', 'Speed partition:q',
		'Lamp']
	// a live DID is read by the bus's bridge
	assert cells(wide(host_node + speed_did)) == ['Speed partition:p', 'Speed bus:can0', 'Lamp']
	// a partition and a bus of one name are two threads
	doc := toml.parse_text(wide(host_node + second_reader('Speed'))) or { panic(err) }
	assert host_cells(doc).map(it.name) == ['speed_to_partition_p_ch', 'speed_to_partition_q_ch',
		'lamp_ch']
}

// a partition and a bus may share a name: the constant says which of the two reads the cell
fn test_readers_of_one_name_have_cells_of_their_own() {
	node := wide(host_node + second_reader('Speed') + speed_did).replace('"p"', '"can0"').replace('from = "can0"\nto = "can0"',
		'from = "q"\nto = "can0"')
	names := host_cells(toml.parse_text(node) or { panic(err) }).filter(it.sig == 'Speed').map(it.name)
	assert 'speed_to_bus_can0_ch' in names, names.str()
	assert 'speed_to_partition_can0_ch' in names, names.str()
}

fn test_a_signal_of_one_word_is_one_cell_whoever_reads_it() {
	assert cells(host_node + second_reader('Speed') + speed_did) == ['Speed', 'Lamp']
}

fn test_a_board_node_or_a_signal_on_one_thread_has_none() {
	assert cells(target + host_node) == []
	assert cells(host_node.replace('to = "p"', 'to = "can0"')) == ['Lamp']
}

fn test_a_stated_transport_is_refused_by_signal() {
	src := host_node.replace('to = "p"\n', 'to = "p"\ntransport = "triple"\n')
	for s in [src, target + src] {
		errs := transport_errors(toml.parse_text(s) or { panic(err) })
		assert errs.len == 1 && errs[0].contains('"Speed"') && !errs[0].contains('"Lamp"')
	}
	assert validate(toml.parse_text(src) or { panic(err) }).any(it.contains('`transport` is gone'))
	assert transport_errors(toml.parse_text(host_node) or { panic(err) }) == []
}

// The pool's size is stated twice, once to the C compiler and once to the generator that refuses a
// node past it; the word's size too.
fn test_the_pool_is_the_one_the_host_compiles() {
	c := os.read_file(os.join_path(@VMODROOT, 'osal', 'osal_cells.c')) or { panic(err) }
	assert c.contains('#define IOCB_N ${host_pool_cells}\n')
	assert c.contains('#define IOCB_MEM_BYTES ${host_pool_bytes}\n')
	h := os.read_file(os.join_path(@VMODROOT, 'boards', 'common', 'ioc.h')) or { panic(err) }
	assert h.contains('IOC_WORD'), 'ioc.h names the word cell'
}
