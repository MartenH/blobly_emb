module ecumodel

import toml

// Queued signals and the received trigger: every rule a document alone settles, each by the message
// a person reads. The base is accepted; every case edits it one way.
// @verifies REQ-EVQ-006 REQ-EVQ-007
const q_base = '
[bus.can0]
interface = "vcan0"

[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "fast"
  [[partition.thread]]
  name = "slow"

[[signal]]
name = "Key"
fields = { code = "u16" }
from = "can0"
to = "app"
queue = 8

[[signal]]
name = "Step"
fields = { n = "u32" }
from = "app"
to = "app"
queue = 16

[[signal]]
name = "Level"
fields = { v = "u32" }
from = "app"
to = "app"

[[fb]]
name = "Pad"
thread = "fast"
  [[fb.handler]]
  name = "on_key_received"
  on = "Key"
  reads = ["Key"]
  writes = ["Step"]

[[fb]]
name = "Count"
thread = "slow"
  [[fb.handler]]
  name = "on_step_received"
  on = "Step"
  reads = ["Step"]
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  writes = ["Level"]
'

fn errs_of(text string) []string {
	doc := toml.parse_text(text) or { panic('bad test toml: ${err}') }
	return validate(doc)
}

// q_errs applies `from` -> `to`, which must change the text
fn q_errs(from string, to string) []string {
	text := q_base.replace_once(from, to)
	assert text != q_base, 'the edit "${from}" matched nothing'
	return errs_of(text)
}

fn q_refused(from string, to string, want string) {
	errs := q_errs(from, to)
	assert errs.any(it.contains(want)), '"${to}" must be refused with "${want}", got ${errs}'
}

fn test_events_from_a_bus_and_from_an_fb_are_accepted() {
	assert errs_of(q_base) == []
	for depth in [1, 64] {
		assert q_errs('queue = 16', 'queue = ${depth}') == [], '${depth}'
	}
}

fn test_a_handler_has_one_trigger() {
	q_refused('  on = "Step"\n', '  on = "Step"\n  period_ms = 10\n', 'has two triggers')
	q_refused('  period_ms = 10\n', '', 'needs a trigger')
	q_refused('  on = "Step"\n', '  on = ""\n', 'names no signal')
}

fn test_the_trigger_names_a_queued_signal_it_reads() {
	q_refused('on = "Step"', 'on = "Stop"', 'is no [[signal]]')
	q_refused('from = "app"\nto = "app"\nqueue = 16', 'from = "app"\nto = "app"', 'carries its latest value')
	q_refused('  on = "Step"\n  reads = ["Step"]', '  on = "Step"', 'does not list it in `reads`')
}

fn test_a_queue_has_one_reader_and_one_sending_thread() {
	q_refused('  period_ms = 10\n', '  period_ms = 10\n  reads = ["Step"]\n', 'is taken by the one handler it runs')
	q_refused('  period_ms = 10\n', '  on = "Step"\n  reads = ["Step"]\n', 'runs 2 handlers')
	q_refused('  on = "Step"\n  reads = ["Step"]\n', '  period_ms = 5\n', 'runs no handler')
	q_refused('writes = ["Level"]', 'writes = ["Level", "Step"]', 'is sent from 2 threads (fast, slow)')
	q_refused('writes = ["Level"]', 'writes = ["Level", "Key"]', 'a queue has one producer')
	q_refused('  writes = ["Step"]\n', '', 'is sent by no fb')
}

fn test_the_depth_and_the_size_are_bounded() {
	for bad in ['0', '65', '"8"', '-1', '2.5'] {
		q_refused('queue = 16', 'queue = ${bad}', 'queue must be an integer 1..64')
	}
	q_refused('fields = { n = "u32" }', 'fields = { a = "u64", b = "u64", c = "u64" }', 'holds 384 bytes of events in its Out port (Step 16 x 24)')
	assert q_errs('fields = { n = "u32" }', 'fields = { a = "u64", b = "u64" }') == [] // 256, the bound
	// nine u64 are 72 bytes: past what one event carries, from a bus too
	wide := 'fields = { ' + []string{len: 9, init: 'f${index} = "u64"'}.join(', ') + ' }'
	q_refused('fields = { code = "u16" }', wide, 'is 72 bytes')
	q_refused('fields = { n = "u32" }', 'fields = { n = "u32", status = "RxStatus" }', 'has the field `status`')
	q_refused('fields = { code = "u16" }', 'fields = { code = "u16", lost = "u16" }', 'has the field `lost`')
}

// two queues that each fit are one Out port that does not
fn test_a_handlers_queues_are_bounded_together() {
	more := '
[[signal]]
name = "Note"
fields = { a = "u64" }
from = "app"
to = "app"
queue = 32

[[fb]]
name = "Log"
thread = "slow"
  [[fb.handler]]
  name = "on_note_received"
  on = "Note"
  reads = ["Note"]
'
	assert errs_of(q_base.replace_once('writes = ["Step"]', 'writes = ["Step", "Note"]') + more).any(it.contains('holds 320 bytes of events in its Out port (Step 16 x 4, Note 32 x 8)'))
}

// the size is C's layout: a u8 before a u32 costs four
fn test_an_event_is_as_large_as_c_lays_it_out() {
	q_refused('fields = { n = "u32" }', 'fields = { a = "u8", b = "u64", c = "u8" }', 'Step 16 x 24')
}

fn test_a_latest_value_key_on_an_event_is_refused() {
	for key in ['persist = "now"', 'transport = "double"', 'nvm_id = 3'] {
		q_refused('queue = 16', 'queue = 16\n${key}', 'describes a latest value')
	}
}

fn test_where_a_queue_may_not_reach() {
	q_refused('to = "app"\nqueue = 16', 'to = "can0"\nqueue = 16', 'goes to bus "can0"')
	eth := '[bus.can0]\ninterface = "127.0.0.1"\nkind = "eth"'
	q_refused('[bus.can0]\ninterface = "vcan0"', eth, 'names eth bus "can0"')
	sat := '[[partition]]\nname = "far"\ncore = 1\nimage = "../far"\n  [[partition.thread]]\n  name = "far_main"\n\n[[signal]]\nname = "Key"'
	text := q_base.replace_once('[[signal]]\nname = "Key"', sat).replace_once('from = "app"\nto = "app"\nqueue = 16',
		'from = "app"\nto = "far"\nqueue = 16').replace_once('thread = "slow"', 'thread = "far_main"')
	assert errs_of(text).any(it.contains("another core's image")), errs_of(text).str()
}

fn test_the_port_names_are_unique() {
	// Pad's received handler has PadKeyIn; an fb named PadKey has it for its periodic one
	text := q_base + '
[[fb]]
name = "PadKey"
thread = "fast"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
'
	assert errs_of(text).any(it.contains('takes the port names PadKeyIn')), errs_of(text).str()
	lost := q_base.replace_once('name = "Level"', 'name = "KeyLost"').replace_once('writes = ["Level"]',
		'writes = ["KeyLost"]').replace_once('reads = ["Key"]', 'reads = ["Key", "KeyLost"]')
	assert errs_of(lost).any(it.contains('is the count of "Key" events lost')), errs_of(lost).str()
}

fn test_what_is_stepped_or_judged_on_a_period_is_not_an_event_handlers() {
	fault := '
[[fault]]
name = "F"
dtc = 0x010000
from = "Count.on_step_received"
'
	assert errs_of(q_base + fault).any(it.contains('a fault is tested on a period'))
	kept := q_base.replace_once('fields = { v = "u32" }', 'fields = { v = "u32" }\npersist = "now"').replace_once('  reads = ["Step"]\n',
		'  reads = ["Step"]\n  writes = ["Level"]\n')
	assert errs_of(kept).any(it.contains('writes persistent signal "Level"')), errs_of(kept).str()
}

// a table that reads a latest value may not name an event: a live DID here, whichever table comes next
fn test_no_other_table_names_an_event() {
	did := '
[[did]]
id = 0x0110
signal = "Step"
'
	assert errs_of(q_base + did).any(it.contains('did.signal names queued signal "Step"')), errs_of(q_base + did).str()
	assert !errs_of(q_base + did.replace('"Step"', '"Level"')).any(it.contains('queued'))
}

// a fault names the handler that tests it, whose fb may share a queued signal's name
fn test_a_faults_fb_is_not_a_signal() {
	text := q_base.replace_once('name = "Count"', 'name = "Step"') + '
[[fault]]
name = "F"
dtc = 0x010000
from = "Step.on_10ms"
'
	assert !errs_of(text).any(it.contains('names queued signal')), errs_of(text).str()
}
