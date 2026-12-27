module ecumodel

// @verifies REQ-WDG-005
// What a document says of its threads' limits (docs/watchdog.md), and what it may not say.
import toml
import tools.cfgschema

const watch_base = '
[target]
kind = "threadx"

[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "fast"
  priority = 11
  [[partition.thread]]
  name = "slow"
  priority = 12
  [[partition.thread]]
  name = "events"
  priority = 13
  [[partition.thread]]
  name = "work"
  priority = 20

[[signal]]
name = "Start"
fields = { n = "u32" }
from = "app"
to = "app"
queue = 4

[[fb]]
name = "Pad"
thread = "fast"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  writes = ["Start"]

[[fb]]
name = "Slow"
thread = "slow"
  [[fb.handler]]
  name = "on_500ms"
  period_ms = 500
  [[fb.handler]]
  name = "on_200ms"
  period_ms = 200

[[fb]]
name = "Events"
thread = "events"
  [[fb.handler]]
  name = "on_start_received"
  on = "Start"
  reads = ["Start"]

[[service]]
name = "Packer"
thread = "work"
wait_ms = 50
deadline_ms = 3000
'

fn watch_doc(edits map[string]string, extra string) toml.Doc {
	mut text := watch_base + extra
	for from, to in edits {
		assert text.count(from) == 1, from
		text = text.replace(from, to)
	}
	return toml.parse_text(text) or { panic('bad test toml: ${err}') }
}

fn watch_refused(edits map[string]string, extra string, want string) {
	errs := validate(watch_doc(edits, extra))
	assert errs.any(it.contains(want)), 'must be refused with "${want}", got ${errs}'
}

fn test_a_threads_limit_is_two_periods_of_its_fastest_handler() {
	doc := watch_doc(map[string]string{}, '')
	assert validate(doc) == []
	assert watch_limits(doc) == {
		'fast':   100 // at least that
		'slow':   400
		'events': 100 // it looks at its queue at every tick
		'work':   3000 // a service: what it states
	}
	stated := watch_doc({
		'  name = "slow"\n': '  name = "slow"\n  deadline_ms = 1500\n'
		'  name = "fast"\n': '  name = "fast"\n  deadline_ms = 20\n'
	}, '')
	assert validate(stated) == []
	assert watch_limits(stated)['slow'] == 1500 && watch_limits(stated)['fast'] == 20
}

fn test_a_node_with_a_kernel_has_it_unless_it_says_otherwise() {
	w := watchdog_of(watch_doc(map[string]string{}, ''))
	assert w == Watchdog{
		on:         true
		timeout_ms: cfgschema.ecu.key('watchdog', 'timeout_ms').default_int()
		comm_ms:    cfgschema.ecu.key('watchdog', 'comm_ms').default_int()
	}
	assert w.timeout_ms == 5000 && w.comm_ms == 1000
	stated := watchdog_of(watch_doc(map[string]string{}, '[watchdog]\ntimeout_ms = 9000\ncomm_ms = 1500\n'))
	assert stated == Watchdog{true, 9000, 1500}
	assert !watchdog_of(watch_doc(map[string]string{}, '[watchdog]\nenabled = false\n')).on
	for kind in ['"baremetal"', '"posix"'] {
		assert !watchdog_of(watch_doc({
			'"threadx"': kind
		}, '')).on
	}
}

fn test_a_service_says_how_long_its_work_takes() {
	no := {
		'deadline_ms = 3000\n': ''
	}
	watch_refused(no, '', 'service "Packer" needs deadline_ms')
	assert validate(watch_doc(no, '[watchdog]\nenabled = false\n')) == []
	watch_refused({
		'deadline_ms = 3000\n': 'deadline_ms = 199\n'
	}, '', 'is shorter than ${watch_service_min_ms}')
	for ok in ['0', '200'] {
		assert validate(watch_doc({
			'deadline_ms = 3000\n': 'deadline_ms = ${ok}\n'
		}, '')) == []
	}
	watch_refused({
		'  name = "work"\n': '  name = "work"\n  deadline_ms = 500\n'
	}, '', 'state deadline_ms on the [[service]]')
}

fn test_a_limit_is_no_shorter_than_two_periods() {
	watch_refused({
		'  name = "slow"\n': '  name = "slow"\n  deadline_ms = 399\n'
	}, '', 'is shorter than two periods of its fastest handler (200 ms)')
}

// Between two turns of its loop a thread sleeps a scheduler tick, whatever its handlers' periods say.
fn test_a_limit_covers_a_slow_tick() {
	slow_tick := {
		'kind = "threadx"\n': 'kind = "threadx"\ntick_ms = 250\n'
	}
	assert watch_limits(watch_doc(slow_tick, '')) == {
		'fast':   500
		'slow':   500 // its 200 ms handler runs once a tick
		'events': 500
		'work':   3000
	}
	for ms, refused in {
		1: true
		2: false
	} {
		doc := watch_doc({
			'  name = "events"\n': '  name = "events"\n  deadline_ms = ${ms}\n'
		}, '')
		errs := validate(doc)
		assert errs.any(it.contains('is shorter than two ticks ([target] tick_ms = 1)')) == refused, '${errs}'
		assert refused || errs == []
	}
	watch_refused({
		'kind = "threadx"\n': 'kind = "threadx"\ntick_ms = 250\n'
		'  name = "slow"\n':  '  name = "slow"\n  deadline_ms = 499\n'
	}, '', 'is shorter than two ticks ([target] tick_ms = 250)')
}

fn test_every_number_is_in_its_range() {
	for bad in ['3999', '30001', '"5000"', '1.5'] {
		watch_refused(map[string]string{}, '[watchdog]\ntimeout_ms = ${bad}\n', '[watchdog] timeout_ms must be an integer')
	}
	watch_refused(map[string]string{}, '[watchdog]\ncomm_ms = 0\n', '[watchdog] comm_ms must be an integer')
	watch_refused(map[string]string{}, '[watchdog]\nenabled = 1\n', '[watchdog] enabled must be true or false')
	watch_refused({
		'  name = "slow"\n': '  name = "slow"\n  deadline_ms = -1\n'
	}, '', 'thread "slow" deadline_ms must be an integer')
	watch_refused({
		'deadline_ms = 3000\n': 'deadline_ms = "long"\n'
	}, '', 'service "Packer" deadline_ms must be an integer')
}

fn test_it_needs_a_kernel() {
	watch_refused({
		'"threadx"': '"baremetal"'
	}, '[watchdog]\nenabled = true\n', '[watchdog] needs [target] kind = "threadx"')
}

const watch_second = '
[[partition]]
name = "far"
core = 1
image = "../far"
  [[partition.thread]]
  name = "far_main"
  priority = 11

[[fb]]
name = "Far"
thread = "far_main"
  [[fb.handler]]
  name = "on_80ms"
  period_ms = 80
'

const watch_by_hand = '
[[partition]]
name = "far"
core = 1
external = true
  [[partition.thread]]
  name = "far_main"
  priority = 11
'

// @verifies REQ-WDG-010
fn test_a_second_cores_threads_have_limits_too() {
	doc := watch_doc(map[string]string{}, watch_second)
	assert validate(doc) == []
	assert watched_core(doc) == 'far'
	assert watch_limits(doc)['far_main'] == 160
	stated := watch_doc(map[string]string{}, watch_second.replace('  name = "far_main"\n', '  name = "far_main"\n  deadline_ms = 700\n'))
	assert validate(stated) == []
	assert watch_limits(stated)['far_main'] == 700
	assert watched_core(watch_doc(map[string]string{}, '')) == ''
}

// @verifies REQ-WDG-010
// Nobody can tell from here whether an image written by hand shows that it is alive: the node says.
fn test_an_image_written_by_hand_says_whether_it_is_watched() {
	watch_refused(map[string]string{}, watch_by_hand, 'partition "far" is an image written by hand (external = true) and needs `watched`')
	for stated, core in {
		'true':  'far'
		'false': ''
	} {
		doc := watch_doc(map[string]string{}, watch_by_hand.replace('external = true\n',
			'external = true\nwatched = ${stated}\n'))
		assert validate(doc) == []
		assert watched_core(doc) == core
	}
	watch_refused(map[string]string{}, watch_by_hand.replace('external = true\n', 'external = true\nwatched = 1\n'),
		'watched must be true or false')
	watch_refused(map[string]string{}, watch_by_hand + '  deadline_ms = 300\n', 'thread "far_main" is in an image written by hand')
	assert validate(watch_doc(map[string]string{}, watch_by_hand + '\n[watchdog]\nenabled = false\n')) == []
	watch_refused(map[string]string{}, watch_second.replace('image =', 'watched = false\nimage ='),
		'watched is for an image written by hand')
	watch_refused({
		'name = "app"\ncore = 0\n': 'name = "app"\ncore = 0\nwatched = true\n'
	}, '', 'partition "app" watched is for an image written by hand')
}

fn test_one_second_core_is_watched() {
	other := watch_by_hand.replace_each(['"far"', '"other"', 'core = 1', 'core = 2\nwatched = true',
		'far_main', 'other_main'])
	watch_refused(map[string]string{}, watch_second + other, '[watchdog] watches one second core, and partitions "far", "other" are images on cores of their own')
}
