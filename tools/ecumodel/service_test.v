module ecumodel

// @verifies REQ-SVC-005
// The rules of docs/service-threads.md that a document settles by itself.
import toml

const svc_base = '
[bus.can0]
interface = "vcan0"
core = 0

[target]
kind = "threadx"

[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "fast"
  priority = 11
  [[partition.thread]]
  name = "work"
  priority = 20
  [[partition.thread]]
  name = "spare"
  priority = 21

[[signal]]
name = "Start"
fields = { n = "u32" }
from = "app"
to = "app"
queue = 4

[[signal]]
name = "State"
fields = { v = "u32" }
from = "app"
to = "app"

[[fb]]
name = "Pad"
thread = "fast"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  reads = ["State"]
  writes = ["Start"]

[[service]]
name = "Packer"
thread = "work"
wait_ms = 50
stack = 4096
reads = ["Start"]
writes = ["State"]
'

const svc_host = '
[[partition]]
name = "front"
core = 0
  [[partition.thread]]
  name = "fast"
  priority = 11

[[partition]]
name = "back"
core = 0
  [[partition.thread]]
  name = "work"
  priority = 20

[[signal]]
name = "State"
fields = { v = "u32" }
from = "back"
to = "front"

[[fb]]
name = "Pad"
thread = "fast"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  reads = ["State"]

[[service]]
name = "Packer"
thread = "work"
wait_ms = 50
writes = ["State"]
'

fn svc_refused(base string, from string, to string, want string) {
	text := base.replace_once(from, to)
	assert text != base, 'the edit "${from}" matched nothing'
	doc := toml.parse_text(text) or { panic('bad test toml: ${err}') }
	errs := validate(doc)
	assert errs.any(it.contains(want)), '"${to}" must be refused with "${want}", got ${errs}'
}

fn test_a_service_is_accepted_on_a_target_and_on_the_host() {
	for text in [svc_base, svc_host] {
		assert validate(toml.parse_text(text) or { panic(err) }) == []
	}
}

fn test_a_service_waits_a_stated_time() {
	svc_refused(svc_base, 'wait_ms = 50\n', '', 'needs wait_ms')
	for bad in ['0', '-1', '"50"', '1.5'] {
		svc_refused(svc_base, 'wait_ms = 50', 'wait_ms = ${bad}', 'needs wait_ms')
	}
	for bad in ['100', '4097', '"4096"'] {
		svc_refused(svc_base, 'stack = 4096', 'stack = ${bad}', 'stack must be')
	}
}

fn test_a_service_has_a_thread_of_its_own() {
	svc_refused(svc_base, 'thread = "work"\n', '', 'is missing `thread`')
	svc_refused(svc_base, 'thread = "work"', 'thread = "nowhere"', 'names unknown thread')
	svc_refused(svc_base, 'thread = "work"', 'thread = "fast"', 'shares thread "fast" with fb "Pad"')
	svc_refused(svc_base, 'writes = ["State"]\n', 'writes = ["State"]\n\n[[service]]\nname = "Other"\nthread = "work"\nwait_ms = 5\n', 'shares thread "work" with service "Packer"')
	svc_refused(svc_host, 'name = "fast"\n  priority = 11\n', 'name = "fast"\n  priority = 11\n  [[partition.thread]]\n  name = "more"\n  priority = 30\n[[service]]\nname = "Other"\nthread = "more"\nwait_ms = 5\n', 'on the host a partition is one thread')
}

fn test_every_fb_on_the_core_preempts_a_service() {
	for prio in ['10', '11'] {
		svc_refused(svc_base, 'priority = 20', 'priority = ${prio}', 'does not preempt')
		svc_refused(svc_host, 'priority = 20', 'priority = ${prio}', 'does not preempt')
	}
}

fn test_a_service_needs_threads() {
	svc_refused(svc_base, 'kind = "threadx"', 'kind = "baremetal"', '[[service]] needs threads')
}

fn test_the_name_is_one_of_the_config_names() {
	svc_refused(svc_base, 'name = "Packer"\n', '', 'is missing `name`')
	svc_refused(svc_base, 'name = "Packer"', 'name = "packer"', 'is not PascalCase')
	svc_refused(svc_base, 'name = "Packer"', 'name = "Pad"', 'Pad')
}

fn test_a_service_owns_no_periodic_duty() {
	svc_refused(svc_base, 'fields = { v = "u32" }', 'fields = { v = "u32" }\npersist = { min_interval_ms = 1000 }', 'a service has none')
	svc_refused(svc_base, '[[fb]]', '[[fault]]\nname = "Stuck"\ndtc = 0x123456\nfrom = "Packer.on_wake"\n\n[[fb]]', 'a fault is tested on a period')
}

fn test_the_ports_beside_a_queued_input_are_its_own() {
	svc_refused(svc_base, 'reads = ["Start"]', 'reads = ["Start", "StartNew"]', 'belongs to queued signal "Start"')
}

fn test_there_are_no_more_than_the_node_has_wake_cells() {
	mut more := ''
	for i in 0 .. service_max {
		more += '\n[[service]]\nname = "S${i}"\nthread = "spare"\nwait_ms = 5\n'
	}
	svc_refused(svc_base, '[[fb]]', '${more}\n[[fb]]', 'a node has at most ${service_max}')
}

// one rule for the channel a signal rides: loom2v's calls and cfg2v's table must agree
fn test_a_services_output_rides_the_triple_buffer() {
	doc := toml.parse_text(svc_host) or { panic(err) }
	sm := toml_arr(doc, 'signal')[0].as_map()
	assert signal_transport(doc, sm) == 'triple'
	svc_refused(svc_host, 'to = "front"', 'to = "front"\ntransport = "double"', 'whose transport is "double"')
	// read in two partitions it has two readers, and the triple buffer has room for one
	third := '\n[[partition]]\nname = "log"\ncore = 1\n  [[partition.thread]]\n  name = "logger"\n\n[[fb]]\nname = "Log"\nthread = "logger"\n  [[fb.handler]]\n  name = "on_10ms"\n  period_ms = 10\n  reads = ["State"]\n'
	two := toml.parse_text(svc_host + third) or { panic(err) }
	assert signal_transport(two, sm) == 'seqlock'
	svc_refused(svc_host + third, 'to = "front"', 'to = "front"\ntransport = "triple"', 'the triple buffer has one reader')
	// a bus's bridge reads the channel too: the bus the signal goes to, and [isotp]'s for a live DID
	bus := '\n[bus.can0]\ninterface = "vcan0"\ncore = 0\n'
	to_bus := svc_host.replace('to = "front"', 'to = "can0"') + bus
	sent := toml.parse_text(to_bus) or { panic(err) }
	sent_sm := toml_arr(sent, 'signal')[0].as_map()
	assert signal_readers(sent, sent_sm) == ['partition "front"', 'the bridge of bus "can0"']
	assert signal_transport(sent, sent_sm) == 'seqlock'
	svc_refused(to_bus, 'to = "can0"', 'to = "can0"\ntransport = "triple"', 'the triple buffer has one reader')
	did := '\n[isotp]\nbus = "can0"\n\n[[did]]\nid = 0x0101\nsignal = "State"\n'
	live := toml.parse_text(svc_host + bus + did) or { panic(err) }
	assert signal_transport(live, sm) == 'seqlock'
	// one bridge that both sends it and serves its DID is one reader
	only_bus := toml.parse_text(to_bus.replace('reads = ["State"]', 'reads = []') + did) or { panic(err) }
	assert signal_transport(only_bus, sent_sm) == 'triple'
	fb := toml.parse_text(svc_host.replace('writes = ["State"]', '')) or { panic(err) }
	assert signal_transport(fb, sm) == 'double'
}

// pools between services -------------------------------------------------------------------------

fn svc_errs_of(text string) []string {
	return validate(toml.parse_text(text) or { panic('bad test toml: ${err}') })
}

const svc_pool = '
[[service]]
name = "Sender"
thread = "spare"
wait_ms = 50

[[bulk]]
name = "log"
producer = "work"
consumer = "spare"
bufsz = 256
nbuf = 4
'

fn test_a_service_holds_an_end_of_a_pool() {
	assert svc_errs_of(svc_base + svc_pool) == []string{}
	// the other end may be platform code of the partition
	assert svc_errs_of(svc_base + svc_pool.replace('consumer = "spare"', 'consumer = "app"')) == []string{}
	// two partitions of one core, and two cores of a host simulation, are one image too
	host := svc_host.replace('[[signal]]', '[[partition]]
name = "third"
core = 1
  [[partition.thread]]
  name = "spare"
  priority = 20

[[signal]]') + svc_pool
	assert svc_errs_of(host) == []string{}
	assert svc_errs_of(host.replace_once('name = "third"\ncore = 1', 'name = "third"\ncore = 0')) == []string{}
}

fn test_only_a_service_holds_an_end_in_application_code() {
	svc_refused(svc_base + svc_pool, 'consumer = "spare"', 'consumer = "fast"', 'an fb does not hold a pool')
	svc_refused(svc_base + svc_pool, 'consumer = "spare"', 'consumer = "work"', 'at both ends')
}

fn test_a_partition_of_one_service_is_named_by_its_thread() {
	svc_refused(svc_host + svc_pool.all_after('wait_ms = 50\n').replace('"spare"', '"front"'),
		'producer = "work"', 'producer = "back"', 'name its thread, "work"')
}

fn test_two_pools_of_a_service_have_two_names() {
	second := '[[bulk]]' + svc_pool.all_after('[[bulk]]')
	svc_refused(svc_base + svc_pool + second, 'name = "log"', 'name = "Log"', 'rename one')
}
