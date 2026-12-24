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
	fb := toml.parse_text(svc_host.replace('writes = ["State"]', '')) or { panic(err) }
	assert signal_transport(fb, sm) == 'double'
}
