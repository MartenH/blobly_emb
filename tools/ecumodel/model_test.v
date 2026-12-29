module ecumodel

import toml

fn errs_of(text string) []string {
	doc := toml.parse_text(text) or { panic('bad test toml: ${err}') }
	return validate(doc)
}

// The structurally valid tail most fixtures append after their bare tables — a single
// partition/thread + fb, the shape every example uses.
const app = '
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "app_main"

[[fb]]
name = "Work"
thread = "app_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
'

fn test_good_config_has_no_errors() {
	assert errs_of(app) == []
}

// A bare [table] after an array-of-tables block is a new top-level table, wherever it sits —
// straight after a dotted [[partition.thread]] or after the [[fb.handler]] tail. The order in
// an ecu.toml is the author's choice, not a parser constraint.
fn test_bare_table_after_array_of_tables_reads_the_same() {
	bare := '
[bus.can0]
interface = "vcan0"

[trace]
bus = "can0"
level = "thread+fb"
mode = "ring"
pre_pct = 50
buffer_records = 64
'
	thread_then_bare := app.replace('  name = "app_main"\n', '  name = "app_main"\n\n[bus.can1]\ninterface = "vcan1"\n')
	assert thread_then_bare != app
	for text in [bare + app, app + bare, thread_then_bare + bare] {
		doc := toml.parse_text(text) or { panic('bad test toml: ${err}') }
		assert doc.value('bus.can0.interface').string() == 'vcan0'
		assert doc.value('trace.bus').string() == 'can0'
		assert doc.value('partition[0].thread[0]').as_map().keys() == ['name']
		assert doc.value('fb[0].handler[0]').as_map().keys() == ['name', 'period_ms']
		assert validate(doc) == []
	}
	doc := toml.parse_text(thread_then_bare) or { panic('bad test toml: ${err}') }
	assert doc.value('bus.can1.interface').string() == 'vcan1'
}

fn test_partition_needs_core_and_thread() {
	e := errs_of('
[[partition]]
name = "app"
')
	assert e.any(it.contains('missing `core`'))
	assert e.any(it.contains('no [[partition.thread]]'))
}

fn test_thread_names_globally_unique() {
	e := errs_of('
[[partition]]
name = "a"
core = 0
  [[partition.thread]]
  name = "main"
[[partition]]
name = "b"
core = 1
  [[partition.thread]]
  name = "main"
')
	assert e.any(it.contains('duplicate thread name "main"'))
}

fn test_fb_thread_must_resolve_and_needs_handler() {
	e := errs_of('
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "app_main"
[[fb]]
name = "Work"
thread = "ghost"
')
	assert e.any(it.contains('unknown thread "ghost"'))
	assert e.any(it.contains('no [[fb.handler]]'))
}

fn test_irq_handler_is_reserved() {
	e := errs_of('
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "app_main"
[[fb]]
name = "Work"
thread = "app_main"
  [[fb.handler]]
  name = "on_irq"
  irq = 42
')
	assert e.any(it.contains('irq-triggered handlers are not generated yet'))
}

// --- [trace] block validation ---

fn test_trace_valid_block_ok() {
	assert errs_of('
[bus.can0]
interface = "vcan0"

[trace]
bus = "can0"
level = "thread+fb"
mode = "ring"
pre_pct = 50
buffer_records = 64
' +
		app) == []
}

fn test_trace_unknown_bus_flagged() {
	e := errs_of('
[bus.can0]
interface = "vcan0"

[trace]
bus = "can9"
' + app)
	assert e.any(it.contains('[trace] bus "can9"') && it.contains('not a declared'))
}

// when trace omits `bus`, the default [telemetry].bus is validated too (must be declared).
fn test_trace_default_telemetry_bus_flagged() {
	e := errs_of('
[bus.can0]
interface = "vcan0"

[telemetry]
enabled = true
bus = "can9"

[trace]
level = "thread"
' +
		app)
	assert e.any(it.contains('[trace] bus "can9"') && it.contains('[telemetry].bus'))
}

// with neither trace.bus nor a telemetry bus there is no channel to bind to.
fn test_trace_no_bus_at_all_flagged() {
	e := errs_of('
[trace]
level = "thread"
' + app)
	assert e.any(it.contains('[trace] has no bus'))
}

fn test_trace_bad_level_and_mode_flagged() {
	e := errs_of('
[bus.can0]
interface = "vcan0"

[trace]
bus = "can0"
level = "everything"
mode = "circular"
' +
		app)
	assert e.any(it.contains('level "everything" is invalid'))
	assert e.any(it.contains('mode "circular" is invalid'))
}

fn test_trace_pre_pct_and_buffer_range_flagged() {
	e := errs_of('
[bus.can0]
interface = "vcan0"

[trace]
bus = "can0"
pre_pct = 150
buffer_records = 70000
' +
		app)
	assert e.any(it.contains('pre_pct 150 out of range'))
	assert e.any(it.contains('buffer_records 70000 out of range'))
}

// absent [trace] must not synthesize errors (it's optional).
fn test_no_trace_block_is_fine() {
	assert errs_of(app) == []
}

// enabled = false turns tracing off without deleting the block — no bus/ids validated.
fn test_trace_disabled_skips_validation() {
	assert errs_of('
[trace]
enabled = false
level = "bogus"
' + app) == []
}

// buffer_records lower bound.
fn test_trace_buffer_records_zero_flagged() {
	e := errs_of('
[bus.can0]
interface = "vcan0"

[trace]
bus = "can0"
buffer_records = 0
' + app)
	assert e.any(it.contains('buffer_records 0 out of range'))
}

// buffer_records above 2^32 must be rejected — .int() would truncate 0x100000001 back to 1.
fn test_trace_buffer_records_above_u32_flagged() {
	e := errs_of('
[bus.can0]
interface = "vcan0"

[trace]
bus = "can0"
buffer_records = 0x100000001
' + app)
	assert e.any(it.contains('buffer_records') && it.contains('out of range'))
}

// an "overrun" trigger with no positive budget_us never freezes the ring -> reject it.
fn test_trace_overrun_trigger_needs_budget() {
	no_budget := errs_of('
[bus.can0]
interface = "vcan0"

[trace]
bus = "can0"
trigger = { source = "overrun" }
' +
		app)
	assert no_budget.any(it.contains('positive budget_us'))

	zero_budget := errs_of('
[bus.can0]
interface = "vcan0"

[trace]
bus = "can0"
trigger = { source = "overrun", budget_us = 0 }
' +
		app)
	assert zero_budget.any(it.contains('positive budget_us'))

	ok := errs_of('
[bus.can0]
interface = "vcan0"

[trace]
bus = "can0"
trigger = { source = "overrun", budget_us = 500 }
' +
		app)
	assert ok.filter(it.contains('budget_us')).len == 0
}

// an unsupported/misspelled trigger source is rejected (only "overrun" is generated).
fn test_trace_unsupported_trigger_source() {
	e := errs_of('
[bus.can0]
interface = "vcan0"

[trace]
bus = "can0"
trigger = { source = "signal" }
' +
		app)
	assert e.any(it.contains('trigger source "signal" is not supported'))
}

// a trigger table present but with no source is rejected (omit it entirely for no trigger).
fn test_trace_trigger_without_source() {
	e := errs_of('
[bus.can0]
interface = "vcan0"

[trace]
bus = "can0"
trigger = { budget_us = 500 }
' + app)
	assert e.any(it.contains('trigger table has no source'))
}

// negative push_ms would wrap to a huge u64 interval -> reject it.
fn test_trace_negative_push_ms() {
	e := errs_of('
[bus.can0]
interface = "vcan0"

[trace]
bus = "can0"
push_ms = -1
' + app)
	assert e.any(it.contains('push_ms') && it.contains('must be >= 0'))
}

// ---- [io] rules (docs/io.md P1) ----

// a valid single-point io config: button input read by the app handler
const io_ok = '
[io]
core = 0
[[io.gpio]]
name      = "UserButton"
pin       = "PC13"
period_ms = 10

[[signal]]
name = "UserButton"
fields = { pressed = "bool" }
from = "io"
to   = "app"

[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "app_main"

[[fb]]
name = "Work"
thread = "app_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  reads = ["UserButton"]
'

fn test_io_good_config_passes() {
	assert errs_of(io_ok) == []
}

// io_app_side: the application behind one point's signal, `endpoints` its from and to, `ports` what the handler
// reads or writes
fn io_app_side(name string, typ string, endpoints string, ports string) string {
	return '
[[signal]]
name = "${name}"
fields = { v = "${typ}" }
${endpoints}

[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "app_main"

[[fb]]
name = "Work"
thread = "app_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  ${ports}
'
}

const io_into_app = 'from = "io"\nto = "app"'
const io_out_of_app = 'from = "app"\nto = "io"'

// An analog input flows out of io and nowhere else; the direction is the signal's, as a gpio's is.
// @verifies REQ-IO-020
fn test_an_analog_point_is_an_input() {
	adc := '[[io.adc]]\nname = "Pot"\npin = "PA3"\nperiod_ms = 10\n'
	gpio := '[[io.gpio]]\nname = "Pot"\npin = "PA3"\nperiod_ms = 10\n'
	assert errs_of(adc + io_app_side('Pot', 'u16', io_into_app, 'reads = ["Pot"]')) == []
	assert errs_of(gpio + io_app_side('Pot', 'bool', io_into_app, 'reads = ["Pot"]')) == []
	assert errs_of(gpio + 'init = false\n' + io_app_side('Pot', 'bool', io_out_of_app,
		'writes = ["Pot"]')) == []
	// with an init, as every output has: the direction is the one thing wrong with it
	for init in ['', 'init = 0\n'] {
		e := errs_of(adc + init + io_app_side('Pot', 'u16', io_out_of_app, 'writes = ["Pot"]'))
		assert e.any(it.contains('io.adc "Pot" is an analog INPUT')), '${e}'
	}
}

// The carrier's range is the configuration's to check; what a pin's timer can make of it is the driver's
// (tools/ioregs).
// @verifies REQ-IO-022
fn test_a_pwm_carrier_is_a_positive_number_the_code_can_hold() {
	fan := fn (freq string) []string {
		return errs_of('[[io.pwm]]\nname = "Fan"\npin = "PE9"\nperiod_ms = 10\ninit = 0\n${freq}\n' +
			io_app_side('Fan', 'u16', io_out_of_app, 'writes = ["Fan"]'))
	}
	for ok in ['1', '20000', '10000000'] {
		assert fan('freq_hz = ${ok}') == [], ok
	}
	for bad in ['', 'freq_hz = 0', 'freq_hz = -1', 'freq_hz = 10000001', 'freq_hz = 4294967296',
		'freq_hz = 20000.5', 'freq_hz = "20000"'] {
		e := fan(bad)
		assert e.any(it.contains('io.pwm "Fan" needs a freq_hz in 1..10000000')), '${bad}: ${e}'
	}
}

fn test_io_reserved_endpoint_name() {
	e := errs_of('
[[partition]]
name = "io"
core = 0
  [[partition.thread]]
  name = "t"
')
	assert e.any(it.contains('reserved endpoint name'))
}

fn test_io_point_without_signal_rejected() {
	e := errs_of('
[io]
[[io.gpio]]
name      = "Ghost"
pin       = "PA0"
period_ms = 10
' + app)
	assert e.any(it.contains('no [[signal]] of that name'))
}

fn test_io_signal_without_point_rejected() {
	e := errs_of('
[io]
[[io.gpio]]
name      = "UserButton"
pin       = "PC13"
period_ms = 10

[[signal]]
name = "UserButton"
fields = { pressed = "bool" }
from = "io"
to   = "app"

[[signal]]
name = "Orphan"
fields = { on = "bool" }
from = "io"
to   = "app"
' +
		app)
	assert e.any(it.contains('phantom endpoint'))
}

// an io-bound signal with NO [io] table at all is still a phantom endpoint —
// the reverse one-to-one check must not be skipped by the missing table
fn test_io_signal_without_io_table_rejected() {
	e := errs_of('
[[signal]]
name = "Orphan"
fields = { on = "bool" }
from = "io"
to   = "app"
' +
		app)
	assert e.any(it.contains('phantom endpoint'))
}

// the driver backend holds at most 32 points (BLOB_IO_MAX)
fn test_io_too_many_points_rejected() {
	mut cfg := '[io]\n'
	mut sigs := ''
	for i in 0 .. 33 {
		cfg += '[[io.gpio]]\nname = "P${i}"\npin = "PA${i}"\nperiod_ms = 10\n\n'
		sigs += '[[signal]]\nname = "P${i}"\nfields = { on = "bool" }\nfrom = "io"\nto   = "app"\n\n'
	}
	e := errs_of(cfg + sigs + app)
	assert e.any(it.contains('at most 32'))
}

// the driver name buffer is 64 bytes — a longer name would silently truncate
// (two prefix-sharing names would collide on one mirror file)
fn test_io_overlong_name_rejected() {
	long := 'P' + 'x'.repeat(63)
	e := errs_of('
[io]
[[io.gpio]]
name      = "${long}"
pin       = "PC13"
period_ms = 10

[[signal]]
name = "${long}"
fields = { pressed = "bool" }
from = "io"
to   = "app"
' +
		app)
	assert e.any(it.contains('at most 63'))
}

fn test_io_output_needs_init_and_one_writer() {
	e := errs_of('
[io]
[[io.gpio]]
name      = "Led"
pin       = "PB0"
period_ms = 10

[[signal]]
name = "Led"
fields = { on = "bool" }
from = "app"
to   = "io"
' +
		app)
	assert e.any(it.contains('must declare init'))
	assert e.any(it.contains('exactly one writing handler'))
}

// default is the INPUT pre-first-sample port value — an output has init instead
fn test_io_output_rejects_default() {
	e := errs_of('
[io]
[[io.gpio]]
name      = "Led"
pin       = "PB0"
period_ms = 10
init      = false
default   = false

[[signal]]
name = "Led"
fields = { on = "bool" }
from = "app"
to   = "io"
' +
		app)
	assert e.any(it.contains('default is an input'))
}

fn test_io_rejects_bus_to_pin() {
	e := errs_of('
[bus.can0]
interface = "vcan0"

[io]
[[io.gpio]]
name      = "Led"
pin       = "PB0"
period_ms = 10
init      = false

[[signal]]
name = "Led"
fields = { on = "bool" }
from = "can0"
to   = "io"
' +
		app)
	assert e.any(it.contains('never bus-to-pin'))
}

fn test_io_pin_exclusive_and_harmonic_periods() {
	e := errs_of('
[io]
[[io.gpio]]
name      = "A"
pin       = "PB0"
period_ms = 7

[[io.gpio]]
name      = "B"
pin       = "PB0"
period_ms = 10

[[signal]]
name = "A"
fields = { on = "bool" }
from = "io"
to   = "app"

[[signal]]
name = "B"
fields = { on = "bool" }
from = "io"
to   = "app"
' +
		app)
	assert e.any(it.contains('one physical pad'))
	assert e.any(it.contains('not a multiple of the fastest'))
}

// pin exclusivity is keyed on the PARSED pad, and non-canonical spellings are
// rejected outright — "PB00" may not slip past raw-string uniqueness as a second
// spelling of "PB0" (the driver parses port letter + int)
fn test_io_pin_exclusivity_is_backend_neutral() {
	// pin GRAMMAR lives below the driver boundary (io_stm32.c rejects "PB00" at
	// cfg, so one pad has one spelling); the model checks only string-level
	// exclusivity — backend-neutral, per AGENTS.md (codex on emb#150 r4).
	e := errs_of('
[io]
[[io.gpio]]
name      = "A"
pin       = "PB0"
period_ms = 10

[[io.gpio]]
name      = "B"
pin       = "PB0"
period_ms = 10
')
	assert e.any(it.contains('reuses pad "PB0"'))
}

fn test_io_shape_must_be_single_bool() {
	e := errs_of('
[io]
[[io.gpio]]
name      = "Btn"
pin       = "PC13"
period_ms = 10

[[signal]]
name = "Btn"
fields = { level = "u16" }
from = "io"
to   = "app"
' +
		app)
	assert e.any(it.contains('carries a bool field'))
}

fn test_io_direction_mirror_rules() {
	// an FB writing an INPUT (double producer) and reading an OUTPUT
	// (double consumer of a single-reader channel) are both rejected
	e := errs_of('
[io]
[[io.gpio]]
name      = "Btn"
pin       = "PC13"
period_ms = 10

[[io.gpio]]
name      = "Led"
pin       = "PB0"
period_ms = 10
init      = false

[[signal]]
name = "Btn"
fields = { on = "bool" }
from = "io"
to   = "app"

[[signal]]
name = "Led"
fields = { on = "bool" }
from = "app"
to   = "io"

[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "app_main"

[[fb]]
name = "Work"
thread = "app_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  reads = ["Btn", "Led"]
  writes = ["Led", "Btn"]
')
	assert e.any(it.contains('io thread is its only producer'))
	assert e.any(it.contains('io thread owns that channel side'))
}

// a [[did]] bound to an io signal would generate a second ioc_acquire on the
// single-reader channel — samples stolen from the app consumer
fn test_io_did_on_io_signal_rejected() {
	e := errs_of(io_ok + '
[[did]]
id     = 0xF101
signal = "UserButton"
')
	assert e.any(it.contains('second reader on a single-reader channel'))
	// a did on a NON-io signal stays legal
	ok := errs_of(io_ok +
		'
[[signal]]
name = "Speed"
fields = { kmh = "u16" }
from = "app"
to   = "app"

[[did]]
id     = 0xF102
signal = "Speed"
')
	assert ok.filter(it.contains('single-reader channel')).len == 0
}

fn test_io_accessor_partition_must_match_endpoint() {
	// the writer lives in "worker" but the signal declares "app"
	e := errs_of('
[io]
[[io.gpio]]
name      = "Led"
pin       = "PB0"
period_ms = 10
init      = false

[[signal]]
name = "Led"
fields = { on = "bool" }
from = "app"
to   = "io"

[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "app_main"

[[partition]]
name = "worker"
core = 0
  [[partition.thread]]
  name = "w_main"

[[fb]]
name = "Work"
thread = "w_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  writes = ["Led"]
')
	assert e.any(it.contains('must live in the declared partition'))
}

fn test_io_rejects_input_init_and_takes_an_fb_on_another_core() {
	e := errs_of('
[io]
core = 0
[[io.gpio]]
name      = "Btn"
pin       = "PC13"
period_ms = 10
init      = true

[[signal]]
name = "Btn"
fields = { on = "bool" }
from = "io"
to   = "far"

[[partition]]
name = "far"
core = 1
  [[partition.thread]]
  name = "far_main"

[[fb]]
name = "W"
thread = "far_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  reads = ["Btn"]
')
	assert e.any(it.contains('init belongs to outputs'))
	assert !e.any(it.contains('core')), e.str()
}

// io_two_images: a ThreadX node whose second core reads an input and writes an output, its
// partition's own line and the [io] core as given
fn io_two_images(io_core int, far string) []string {
	return errs_of('
[target]
kind = "threadx"

[io]
core = ${io_core}
[[io.adc]]
name      = "Pot"
pin       = "PA0"
period_ms = 10
[[io.gpio]]
name      = "Beep"
pin       = "PB0"
period_ms = 10
init      = false

[[signal]]
name = "Pot"
fields = { count = "u16" }
from = "io"
to   = "far"
[[signal]]
name = "Beep"
fields = { on = "bool" }
from = "far"
to   = "io"

[[partition]]
name = "near"
core = 0
  [[partition.thread]]
  name = "near_main"

[[partition]]
name = "far"
core = 1
${far}
  [[partition.thread]]
  name = "far_main"

[[fb]]
name = "W"
thread = "far_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  reads = ["Pot"]
  writes = ["Beep"]
')
}

fn test_an_io_point_is_read_and_written_from_a_satellite_image() {
	e := io_two_images(0, 'image = "../far"')
	assert !e.any(it.contains('io') || it.contains('Pot') || it.contains('Beep')), e.str()
	// the pins are the owner image's, and a hand-written satellite has no channel generated
	on_far := io_two_images(1, 'image = "../far"')
	assert on_far.any(it.contains('[io].core = 1 is not the owner image\'s core (0, partition "near")')), on_far.str()
	by_hand := io_two_images(0, 'external = true')
	assert by_hand.filter(it.contains('is a hand-written satellite (external = true)')).len == 2, by_hand.str()
}

// ---- [someip] / eth bus rules (docs/someip.md) ------------------------------
// Groundwork for REQ-NET-017, deliberately left untagged for trace: the
// requirement also demands enforcement on RECEPTION (the source filter), which
// arrives with the rx rung; config-time fixing alone does not verify it.

const eth_head = '
[bus.eth0]
kind      = "eth"
interface = "192.168.0.50"
core      = 0

[someip]
bus     = "eth0"
service = 0x0100
version = 1
port    = 30490
peer    = "192.168.0.10:30490"
'

const eth_tx_frame = '
[[signal]]
name = "CpuLoad"
fields = { load = "u8" }
from = "app"
to   = "eth0"

[[frame]]
name    = "BenchTelem"
bus     = "eth0"
id      = 0x8001
signals = ["CpuLoad"]

[[fb]]
name   = "CpuWriter"
thread = "app_main"
  [[fb.handler]]
  name      = "on_100ms"
  period_ms = 100
  writes    = ["CpuLoad"]
'

fn test_someip_good_config_has_no_errors() {
	assert errs_of(eth_head + eth_tx_frame + app) == []
}

fn test_someip_one_eth_bus_per_image() {
	e := errs_of('
[bus.eth0]
kind      = "eth"
interface = "a"
[bus.eth1]
kind      = "eth"
interface = "b"
' +
		app)
	assert e.any(it.contains('one eth bus per image'))
}

fn test_someip_block_needs_an_eth_bus_and_traffic() {
	e := errs_of('
[someip]
bus     = "eth0"
service = 1
version = 1
port    = 30490
peer    = "10.0.0.1:30490"
' +
		app)
	assert e.any(it.contains('no bus has kind = "eth"'))

	// an eth bus + [someip] but nothing riding the bus
	e2 := errs_of(eth_head + app)
	assert e2.any(it.contains('nothing rides bus "eth0"'))
}

fn test_someip_eth_frames_need_the_someip_block() {
	e := errs_of('
[bus.eth0]
kind      = "eth"
interface = "192.168.0.50"
' + eth_tx_frame + app)
	assert e.any(it.contains('no [someip] block'))
}

fn test_someip_signal_frame_id_must_be_an_event() {
	e := errs_of(eth_head +
		'
[[signal]]
name = "CpuLoad"
fields = { load = "u8" }
from = "app"
to   = "eth0"

[[frame]]
name    = "BenchTelem"
bus     = "eth0"
id      = 0x0001
signals = ["CpuLoad"]
' +
		app)
	assert e.any(it.contains('not an event id'))
}

fn test_someip_event_ids_unique_and_one_frame_per_signal() {
	e := errs_of(eth_head + eth_tx_frame +
		'
[[frame]]
name    = "Twin"
bus     = "eth0"
id      = 0x8001
signals = ["CpuLoad"]
' + app)
	assert e.any(it.contains('reuses event id'))
	assert e.any(it.contains('rides two eth frames'))
}

fn test_someip_frame_direction_and_shape() {
	e := errs_of(eth_head +
		'
[[signal]]
name = "OutSig"
fields = { v = "u8" }
from = "app"
to   = "eth0"

[[signal]]
name = "InSig"
fields = { v = "u8" }
from = "eth0"
to   = "app"

[[signal]]
name = "BadField"
fields = { name = "string" }
from = "app"
to   = "eth0"

[[frame]]
name    = "Mixed"
bus     = "eth0"
id      = 0x8001
signals = ["OutSig", "InSig", "BadField"]

[[frame]]
name    = "Empty"
bus     = "eth0"
id      = 0x8002
signals = []
' +
		app)
	assert e.any(it.contains('mixes tx and rx'))
	assert e.any(it.contains('not a fixed-width scalar'))
	assert e.any(it.contains('non-empty `signals` list'))
}

fn test_someip_payload_may_pass_a_can_frame() {
	e := errs_of(eth_head +
		'
[[signal]]
name = "Big"
fields = { a = "u64", b = "u64", c = "u64", d = "u64", e = "u64", f = "u64", g = "u64", h = "u64", i = "u64" }
from = "app"
to   = "eth0"

[[frame]]
name    = "TooWide"
bus     = "eth0"
id      = 0x8001
signals = ["Big"]
' +
		app)
	assert !e.any(it.contains('derived payload')), 'an event is not bounded by a CAN frame: ${e}'
}

fn test_someip_identity_ranges_and_peer() {
	e := errs_of('
[bus.eth0]
kind      = "eth"
interface = "192.168.0.50"

[someip]
bus     = "eth0"
service = 0x10100
version = 300
port    = 0
peer    = "192.168.0.10"
' +
		eth_tx_frame + app)
	assert e.any(it.contains('service must fit 16 bits'))
	assert e.any(it.contains('version must fit 8 bits'))
	assert e.any(it.contains('port must be 1..65535'))
	assert e.any(it.contains('address:port'))
}

fn test_someip_e2e_trailer_counts_toward_the_bound() {
	// 8 u64 fields = exactly 64 bytes of layout; the 2-byte E2E trailer tips it.
	// Positions 0/1 are also wrong: the trailer appends at 64/65.
	e := errs_of(eth_head +
		'
[[signal]]
name = "Full"
fields = { a = "u64", b = "u64", c = "u64", d = "u64", e = "u64", f = "u64", g = "u64", h = "u64" }
from = "app"
to   = "eth0"

[[frame]]
name    = "Full64"
bus     = "eth0"
id      = 0x8001
signals = ["Full"]
e2e     = { data_id = 1, crc_pos = 0, counter_pos = 1 }
' +
		app)
	assert e.any(it.contains('is 66 bytes with its E2E trailer — Profile 1 protects at most 64')), e.str()
	assert e.any(it.contains('counter_pos must equal the derived layout size (64)'))
}

fn test_someip_e2e_trailer_at_derived_offsets_ok() {
	// 6-byte layout: counter at 6, crc at 7 — valid, and within the bound
	e := errs_of(eth_head +
		'
[[signal]]
name = "Speed"
fields = { kph = "u32", flags = "u16" }
from = "app"
to   = "eth0"

[[frame]]
name    = "SpeedEvt"
bus     = "eth0"
id      = 0x8001
signals = ["Speed"]
e2e     = { data_id = 1, counter_pos = 6, crc_pos = 7 }

[[fb]]
name   = "SpeedWriter"
thread = "app_main"
  [[fb.handler]]
  name      = "on_100ms"
  period_ms = 100
  writes    = ["Speed"]
' +
		app)
	assert e == []
}

fn test_someip_secoc_on_eth_rejected() {
	e := errs_of(eth_head +
		'
[[signal]]
name = "S"
fields = { v = "u8" }
from = "app"
to   = "eth0"

[[frame]]
name    = "F"
bus     = "eth0"
id      = 0x8001
signals = ["S"]
secoc   = { key = "k1", data_id = 1, fresh_pos = 1, mac_pos = 2, mac_len = 4 }
' +
		app)
	assert e.any(it.contains('SecOC on eth is not defined'))
}

fn test_someip_signal_with_eth_on_both_sides_rejected() {
	e := errs_of(eth_head +
		'
[[signal]]
name = "Loop"
fields = { v = "u8" }
from = "eth0"
to   = "eth0"

[[frame]]
name    = "F"
bus     = "eth0"
id      = 0x8001
signals = ["Loop"]
' +
		app)
	assert e.any(it.contains('names eth bus "eth0" on BOTH sides'))
}

fn test_someip_shell_on_eth_rpc_rules() {
	// the RPC form (P3): [shell] on eth needs threadx + a method id
	e := errs_of(eth_head + '
[shell]
bus = "eth0"
' +
		eth_tx_frame + app)
	assert e.any(it.contains('needs [target] kind = "threadx"')), '${e}'
	assert e.any(it.contains('missing `method`')), '${e}'
	// an event-class id is not a method id
	e2 := errs_of(eth_head + '
[target]
kind = "threadx"

[shell]
bus    = "eth0"
method = 0x8005
' +
		eth_tx_frame + app)
	assert e2.any(it.contains('bit 15 CLEAR')), '${e2}'
	// the valid form passes
	e3 := errs_of(eth_head + '
[target]
kind = "threadx"

[shell]
bus    = "eth0"
method = 0x0001
' +
		eth_tx_frame + app)
	assert !e3.any(it.contains('[shell]')), '${e3}'
}

fn test_someip_trace_inherits_telemetry_bus() {
	// [trace] omits bus -> inherits [telemetry].bus (the generators do); its
	// bad id must be caught even though telemetry itself is default-disabled
	e := errs_of(eth_head + '
[telemetry]
bus = "eth0"

[trace]
cmd = 0x0010
' + eth_tx_frame + app)
	assert e.any(it.contains('[trace] cmd id 0x10 on the eth bus is not an event id'))
}

fn test_someip_module_without_endpoints_is_not_traffic() {
	e := errs_of(eth_head + '
[trace]
bus = "eth0"
' + app)
	assert e.any(it.contains('[trace] is bound to eth bus "eth0" but binds no valid endpoint id'))
	assert e.any(it.contains('nothing rides bus "eth0"'))
}

fn test_someip_module_ids_join_the_event_space() {
	// trace enabled by default, bound to eth0: record collides with the frame,
	// cmd is a method-range id, rsp is a DBC-name string (no DBC on eth)
	e := errs_of(eth_head +
		'
[trace]
bus    = "eth0"
cmd    = 0x0010
rsp    = "TraceRsp"
record = 0x8001
' +
		eth_tx_frame + app)
	assert e.any(it.contains('[trace] record reuses event id'))
	assert e.any(it.contains('eth trace egress arrives with its own rung'))
	assert e.any(it.contains('[trace] cmd id 0x10 on the eth bus is not an event id'))
	assert e.any(it.contains('[trace] rsp on the eth bus must be a literal event id'))
}

fn test_someip_disabled_module_is_not_traffic() {
	// telemetry defaults DISABLED (loom2v): naming the eth bus is not traffic
	e := errs_of(eth_head + '
[telemetry]
bus = "eth0"
id  = 0x8002
' + app)
	assert e.any(it.contains('nothing rides bus "eth0"'))
}

fn test_someip_nm_on_eth_rejected() {
	e := errs_of(eth_head + '
[nm]
bus   = "eth0"
node  = 1
alive = 0x8003
' + eth_tx_frame + app)
	assert e.any(it.contains('NM over eth'))
}

fn test_someip_eth_bound_signal_must_ride_a_frame() {
	e := errs_of(eth_head + eth_tx_frame +
		'
[[signal]]
name = "Orphan"
fields = { v = "u8" }
from = "app"
to   = "eth0"
' + app)
	assert e.any(it.contains('signal "Orphan" is bound to eth bus "eth0" but rides no eth frame'))
}

fn test_someip_eth_keys_rejected_on_can_frames() {
	e := errs_of('
[bus.can0]
interface = "vcan0"

[[frame]]
name    = "Legacy"
bus     = "can0"
id      = 0x123
signals = ["X"]
' +
		app)
	assert e.any(it.contains('declares eth-frame keys'))
}

fn test_someip_peer_address_must_be_ipv4() {
	e := errs_of('
[bus.eth0]
kind      = "eth"
interface = "192.168.0.50"

[someip]
bus     = "eth0"
service = 1
version = 1
port    = 30490
peer    = "not-an-address:30490"
' +
		eth_tx_frame + app)
	assert e.any(it.contains('address:port'))

	e2 := errs_of('
[bus.eth0]
kind      = "eth"
interface = "192.168.0.50"

[someip]
bus     = "eth0"
service = 1
version = 1
port    = 30490
peer    = "192.168.0.999:30490"
' +
		eth_tx_frame + app)
	assert e2.any(it.contains('address:port'))
}

// an eth [[frame]] may name its OWN peer (a member of a segment of more than two exchanges
// different events with different members) — held to the [someip].peer spelling rule
fn test_someip_frame_peer() {
	ok := eth_tx_frame.replace('signals = ["CpuLoad"]', 'signals = ["CpuLoad"]\npeer    = "192.168.0.11:30491"')
	assert errs_of(eth_head + ok + app) == []
	bad := eth_tx_frame.replace('signals = ["CpuLoad"]', 'signals = ["CpuLoad"]\npeer    = "192.168.0.11"')
	assert errs_of(eth_head + bad + app).any(it.contains('eth frame "BenchTelem" peer') && it.contains('address:port'))
}

// an event's multicast group: where a tx event goes in place of a peer, what a node joins for an rx
// one — which still names the one node it is accepted from (docs/someip.md)
fn test_someip_frame_group() {
	with_group := fn (group string, more string) string {
		return eth_tx_frame.replace('signals = ["CpuLoad"]', 'signals = ["CpuLoad"]\ngroup   = "${group}"${more}')
	}
	assert errs_of(eth_head + with_group('239.77.0.1:30490', '') + app) == []
	for bad, why in {
		'239.77.0.1':         'address:port'
		'239.77.0.1:0':       'address:port'
		'192.168.0.11:30490': 'is not a multicast address'
		'240.0.0.1:30490':    'is not a multicast address'
		'224.0.0.1:30490':    'reserved for routing protocols'
		'224.0.0.251:30490':  'reserved for routing protocols'
		'239.77.0.01:30490':  'leading zero'
		'239.77.0.1:030490':  'leading zero'
	} {
		e := errs_of(eth_head + with_group(bad, '') + app)
		assert e.any(it.contains('eth frame "BenchTelem" group "${bad}"') && it.contains(why)), '${bad}: ${e}'
	}
	assert errs_of(eth_head + with_group('224.0.1.1:30490', '') + app) == []
	// one destination: the group, or a peer
	e := errs_of(eth_head + with_group('239.77.0.1:30490', '\npeer    = "192.168.0.11:30491"') + app)
	assert e.any(it.contains('is sent to its `group`, so it has no `peer`')), e.str()
}

// n events received, the i-th on group 239.77.0.<i % groups>:<port>
fn rx_group_frames(n int, groups int, port int) string {
	mut out := ''
	for i in 0 .. n {
		out += '
[[signal]]
name   = "Mode${i}"
fields = { v = "u8" }
from   = "eth0"
to     = "app"

[[frame]]
name    = "ModeEvt${i}"
bus     = "eth0"
id      = ${0x8100 + i}
signals = ["Mode${i}"]
group   = "239.77.0.${1 + i % groups}:${port}"
peer    = "192.168.0.11:30490"
'
	}
	return out
}

fn mode_readers(n int) string {
	return app + '
[[fb]]
name   = "Reader"
type   = "Reader"
thread = "app"
[[fb.handler]]
name      = "on_10ms"
period_ms = 10
reads     = [${[]string{len: n, init: '"Mode${index}"'}.join(', ')}]
'
}

// A board has one socket, on [someip].port, and a table of seven groups; the PC keeps to the table
// and may take a group on a port of its own.
fn test_someip_received_groups() {
	target := '
[target]
kind  = "threadx"
board = "h723"
'
	group_errs := fn (cfg string) []string {
		return errs_of(cfg).filter(it.contains('group'))
	}
	assert group_errs(eth_head + rx_group_frames(1, 1, 30490) + mode_readers(1)) == []
	assert group_errs(eth_head + rx_group_frames(1, 1, 30499) + mode_readers(1)) == []
	assert group_errs(eth_head + target + rx_group_frames(1, 1, 30490) + mode_readers(1)) == []
	e := group_errs(eth_head + target + rx_group_frames(1, 1, 30499) + mode_readers(1))
	assert e.len == 1 && e[0].contains('a board receives on one port, [someip].port = 30490'), e.str()
	// nine events on seven groups fit; on eight they do not
	assert group_errs(eth_head + rx_group_frames(9, 7, 30490) + mode_readers(9)) == []
	e8 := group_errs(eth_head + rx_group_frames(9, 8, 30490) + mode_readers(9))
	assert e8.len == 1 && e8[0].contains('arrive on 8 multicast groups'), e8.str()
}

fn test_a_can_frame_has_no_group() {
	e := errs_of('
[bus.can0]

[[frame]]
name  = "Legacy"
bus   = "can0"
group = "239.77.0.1:30490"
' +
		app)
	assert e.any(it.contains('declares eth-frame keys')), e.str()
}

fn test_someip_round3_gates() {
	// telemetry without explicit id; trace dump_fc; route touching eth;
	// e2e data_id over 16 bits — each must fail loud
	e := errs_of(eth_head +
		'
[telemetry]
enabled   = true
bus       = "eth0"
detail_id = 0x8005

[trace]
bus     = "eth0"
record  = 0x8002
dump_fc = 0x8003

[[signal]]
name = "Speed"
fields = { kph = "u32", flags = "u16" }
from = "app"
to   = "eth0"

[[frame]]
name    = "SpeedEvt"
bus     = "eth0"
id      = 0x8001
signals = ["Speed"]
e2e     = { data_id = 0x10000, counter_pos = 6, crc_pos = 7 }

[[route]]
from = { bus = "eth0", frame = "SpeedEvt" }
to   = { bus = "can0" }
' +
		app)
	assert e.any(it.contains('[telemetry] on eth bus "eth0" needs an explicit `id`'))
	assert e.any(it.contains('[trace] dump_fc is bound on the eth bus'))
	assert e.any(it.contains('E2E data_id must be an integer fitting 16 bits'))
	assert e.any(it.contains('a [[route]] touches eth bus "eth0"'))
}

fn test_someip_round4_gates() {
	// isotp on eth; a tx block on an rx frame; a string e2e data_id
	e := errs_of(eth_head +
		'
[isotp]
bus   = "eth0"
rx_id = 0x8100
tx_id = 0x8101

[[signal]]
name = "Cmd"
fields = { v = "u8" }
from = "eth0"
to   = "app"

[[frame]]
name    = "CmdEvt"
bus     = "eth0"
id      = 0x8001
signals = ["Cmd"]
tx      = { mode = "cyclic", cycle_ms = 100 }

[[signal]]
name = "Out"
fields = { v = "u16" }
from = "app"
to   = "eth0"

[[frame]]
name    = "OutEvt"
bus     = "eth0"
id      = 0x8002
signals = ["Out"]
rx      = { timeout_ms = 200 }
e2e     = { data_id = "nope", counter_pos = 2, crc_pos = 3 }
' +
		app)
	assert e.any(it.contains('[isotp] is bound to eth bus "eth0"'))
	assert e.any(it.contains('"CmdEvt" is rx (signals from the bus) but declares a tx block'))
	assert e.any(it.contains('"OutEvt" is tx (signals to the bus) but declares an rx block'))
	assert e.any(it.contains('E2E data_id must be an integer'))
}

fn test_someip_eth_frame_name_must_be_identifier() {
	e := errs_of(eth_head +
		'
[[signal]]
name = "S"
fields = { v = "u8" }
from = "app"
to   = "eth0"

[[frame]]
name    = "Bench,Telem"
bus     = "eth0"
id      = 0x8001
signals = ["S"]
' +
		app)
	assert e.any(it.contains('eth frame name "Bench,Telem" is not PascalCase'))
}

fn test_someip_ioc_slot_bound_counts_padding() {
	// 5x u8 + 4x u64 alternating: wire = 37 bytes (fits), but the in-memory
	// struct is 72 after natural alignment — over the 64-byte IOC slot
	e := errs_of(eth_head +
		'
[[signal]]
name = "Padded"
fields = { a = "u8", b = "u64", c = "u8", d = "u64", e = "u8", f = "u64", g = "u8", h = "u64", i = "u8" }
from = "app"
to   = "eth0"

[[frame]]
name    = "PaddedEvt"
bus     = "eth0"
id      = 0x8001
signals = ["Padded"]
' +
		app)
	assert !e.any(it.contains('in-memory struct')), e.str()
}

fn test_someip_eth_ownership_spsc() {
	// two writers on a tx signal; a read of the same tx signal; and a writer
	// living outside the declared endpoint partition
	e := errs_of(eth_head +
		'
[[signal]]
name = "Dual"
fields = { v = "u8" }
from = "app"
to   = "eth0"

[[signal]]
name = "Stray"
fields = { v = "u8" }
from = "far"
to   = "eth0"

[[frame]]
name    = "Evt"
bus     = "eth0"
id      = 0x8001
signals = ["Dual", "Stray"]

[[partition]]
name = "far"
core = 0
  [[partition.thread]]
  name = "far_main"

[[fb]]
name   = "W1"
thread = "app_main"
  [[fb.handler]]
  name      = "on_10ms"
  period_ms = 10
  writes    = ["Dual", "Stray"]
  reads     = ["Dual"]

[[fb]]
name   = "W2"
thread = "far_main"
  [[fb.handler]]
  name      = "on_10ms"
  period_ms = 10
  writes    = ["Dual"]
' +
		app)
	assert e.any(it.contains('eth tx signal "Dual" is written from 2 execution contexts'))
	assert e.any(it.contains('eth tx signal "Dual" appears in a handler\'s reads'))
	assert e.any(it.contains('eth tx signal "Stray" is written from partition "app" but declares endpoint "far"'))
}

fn test_someip_round5_gates() {
	// snake-colliding frame names; a DID reading an eth signal
	e := errs_of(eth_head +
		'
[[signal]]
name = "A"
fields = { v = "u8" }
from = "app"
to   = "eth0"

[[signal]]
name = "B"
fields = { v = "u8" }
from = "app"
to   = "eth0"

[[frame]]
name    = "FooBar"
bus     = "eth0"
id      = 0x8001
signals = ["A"]

[[frame]]
name    = "FOOBar"
bus     = "eth0"
id      = 0x8002
signals = ["B"]

[[did]]
id     = 0xF1A0
signal = "A"
' +
		app)
	assert e.any(it.contains('eth frame "FOOBar" collides with "FooBar": both generate `foo_bar`'))
	assert e.any(it.contains('diagnostic DID reads eth signal "A"'))
}

fn test_someip_target_eth_telemetry_rejected() {
	e := errs_of(eth_head +
		'
[target]
kind = "threadx"

[telemetry]
enabled = true
bus     = "eth0"
id      = 0x8005
' +
		eth_tx_frame + app)
	assert e.any(it.contains('eth telemetry producer arrives'))
}

fn test_someip_rx_frames_accepted_plain_and_e2e() {
	// P2: a plain rx frame is a valid config...
	ok := errs_of(eth_head +
		'
[[signal]]
name = "Cmd"
fields = { v = "u8" }
from = "eth0"
to   = "app"

[[frame]]
name    = "CmdEvt"
bus     = "eth0"
id      = 0x8001
signals = ["Cmd"]

[[fb]]
name = "Reader"
thread = "app_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  reads = ["Cmd"]
' +
		app)
	assert ok == [], '${ok}'
	// ...and so is rx + e2e (the generated bridge checks the trailer before
	// unpack); the trailer must still sit AT the appended positions
	ok2 := errs_of(eth_head +
		'
[[signal]]
name = "Cmd2"
fields = { v = "u8" }
from = "eth0"
to   = "app"

[[frame]]
name    = "CmdEvt2"
bus     = "eth0"
id      = 0x8001
signals = ["Cmd2"]
e2e     = { data_id = 1, counter_pos = 1, crc_pos = 2 }

[[fb]]
name = "Reader"
thread = "app_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  reads = ["Cmd2"]
' +
		app)
	assert ok2 == [], '${ok2}'
}

fn test_someip_rx_zero_reader_and_rx_deadline_gated() {
	// a received signal nothing reads is dead config — the bridge would
	// receive, decode and publish into a channel nothing consumes
	e := errs_of(eth_head +
		'
[[signal]]
name = "Cmd"
fields = { v = "u8" }
from = "eth0"
to   = "app"

[[frame]]
name    = "CmdEvt"
bus     = "eth0"
id      = 0x8001
signals = ["Cmd"]
' +
		app)
	assert e.any(it.contains('no reading handler')), '${e}'
	// the rx deadline is not generated on eth yet — reject, don't ignore
	e2 := errs_of(eth_head +
		'
[[signal]]
name = "Cmd2"
fields = { v = "u8" }
from = "eth0"
to   = "app"

[[frame]]
name    = "CmdEvt2"
bus     = "eth0"
id      = 0x8001
signals = ["Cmd2"]
rx      = { timeout_ms = 100 }

[[fb]]
name = "Reader"
thread = "app_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  reads = ["Cmd2"]
' +
		app)
	assert e2.any(it.contains('not generated yet')), '${e2}'
}

fn test_someip_same_thread_double_write_is_single_context() {
	// two handlers of one FB (one Loom thread) publish serially — legal SPSC
	e := errs_of(eth_head +
		'
[[signal]]
name = "Twice"
fields = { v = "u8" }
from = "app"
to   = "eth0"

[[frame]]
name    = "TwiceEvt"
bus     = "eth0"
id      = 0x8001
signals = ["Twice"]

[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "app_main"

[[fb]]
name   = "W"
thread = "app_main"
  [[fb.handler]]
  name      = "on_10ms"
  period_ms = 10
  writes    = ["Twice"]
  [[fb.handler]]
  name      = "on_100ms"
  period_ms = 100
  writes    = ["Twice"]
')
	assert e == []
}

fn test_someip_round7_gates() {
	// a bad tx mode; eth frames on a ThreadX [target] image are ACCEPTED as of
	// the target rung (the generated eth thread over the NetX seam) — only the
	// bare-metal superloop, which has no thread to run it on, still rejects
	e := errs_of(eth_head +
		'
[target]
kind = "threadx"

[[signal]]
name = "S"
fields = { v = "u8" }
from = "app"
to   = "eth0"

[[frame]]
name    = "Evt"
bus     = "eth0"
id      = 0x8001
signals = ["S"]
tx      = { mode = "cylic", cycle_ms = 100 }
' +
		app)
	assert e.any(it.contains('tx mode "cylic" is invalid'))
	assert !e.any(it.contains('threadx')), '${e}'
	e2 := errs_of(eth_head +
		'
[target]
kind = "baremetal"

[[signal]]
name = "S"
fields = { v = "u8" }
from = "app"
to   = "eth0"

[[frame]]
name    = "Evt"
bus     = "eth0"
id      = 0x8001
signals = ["S"]
tx      = { mode = "cyclic", cycle_ms = 100 }
' +
		app)
	assert e2.any(it.contains('kind = "threadx"')), '${e2}'
}

fn test_someip_target_takes_many_signals_on_either_core() {
	// the byte cells are sized to the node (gen/ioc_cells.h): no count of eth signals is too many
	mut sigs := ''
	mut names := []string{}
	for i in 0 .. 40 {
		sigs += '
[[signal]]
name = "S${i}"
fields = { v = "u8" }
from = "app"
to   = "eth0"

[[frame]]
name    = "Evt${i}"
bus     = "eth0"
id      = ${0x8001 + i}
signals = ["S${i}"]
tx      = { mode = "cyclic", cycle_ms = 100 }
'
		names << 'S${i}'
	}
	e := errs_of(eth_head + '
[target]
kind = "threadx"
' + sigs +
		'
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name = "app_main"

[[fb]]
name = "W"
thread = "app_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  writes = ["${names.join('", "')}"]
')
	assert e.len == 0, '${e}'
	// nor does it matter which core an FB at an eth signal's end is on (REQ-PLACE-011)
	e2 := errs_of(eth_head + '
[target]
kind = "threadx"

[[signal]]
name = "S"
fields = { v = "u8" }
from = "sat"
to   = "eth0"

[[frame]]
name    = "Evt"
bus     = "eth0"
id      = 0x8001
signals = ["S"]
tx      = { mode = "cyclic", cycle_ms = 100 }
' +
		app +
		'
[[partition]]
name  = "sat"
core  = 1
image = "sat_img"
  [[partition.thread]]
  name = "sat_main"

[[fb]]
name = "W"
thread = "sat_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  writes = ["S"]
')
	assert e2.len == 0, '${e2}'
	// a non-numeric interface would park the target eth thread forever at
	// boot (blob_eth_open -1) — fail the build
	e3 := errs_of(eth_head.replace('192.168.0.50', '192.168.0.x') + '
[target]
kind = "threadx"

[[signal]]
name = "S"
fields = { v = "u8" }
from = "app"
to   = "eth0"

[[frame]]
name    = "Evt"
bus     = "eth0"
id      = 0x8001
signals = ["S"]
tx      = { mode = "cyclic", cycle_ms = 100 }

[[fb]]
name = "W"
thread = "app_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  writes = ["S"]
' +
		app)
	assert e3.any(it.contains('dotted-quad')), '${e3}'
	// out-of-range octets and 0.0.0.0 fail the same gate (the NetX backend
	// refuses both at runtime — refuse at build time instead)
	e4 := errs_of(eth_head.replace('192.168.0.50', '256.1.1.1') + target_eth_body + app)
	assert e4.any(it.contains('dotted-quad')), '${e4}'
	e5 := errs_of(eth_head.replace('192.168.0.50', '0.0.0.0') + target_eth_body + app)
	assert e5.any(it.contains('dotted-quad')), '${e5}'
	// an eth bus core differing from the local partition's core claims an
	// affinity nothing implements
	e6 := errs_of(eth_head.replace('core      = 0', 'core      = 1') + target_eth_body + app)
	assert e6.any(it.contains('no cross-core eth handoff')), '${e6}'
	// [trace] + eth on one target image: the NetX-internal threads would take
	// first-sight trace ids the manifest does not model — rejected
	e7 := errs_of(eth_head + '
[trace]
bus  = "can0"
size = 256
' + target_eth_body +
		app)
	assert e7.any(it.contains('first-sight trace ids')), '${e7}'
}

// the shared body for the interface/core gate variants above
const target_eth_body = '
[target]
kind = "threadx"

[[signal]]
name = "S"
fields = { v = "u8" }
from = "app"
to   = "eth0"

[[frame]]
name    = "Evt"
bus     = "eth0"
id      = 0x8001
signals = ["S"]
tx      = { mode = "cyclic", cycle_ms = 100 }

[[fb]]
name = "W"
thread = "app_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
  writes = ["S"]
'

fn test_someip_round8_timing_bounds() {
	e := errs_of(eth_head +
		'
[[signal]]
name = "S"
fields = { v = "u8" }
from = "app"
to   = "eth0"

[[frame]]
name    = "Evt"
bus     = "eth0"
id      = 0x8001
signals = ["S"]
tx      = { mode = "event", min_delay_ms = -1 }
' +
		app)
	assert e.any(it.contains('min_delay_ms must be 0..1000000'))
}

fn test_someip_round9_cycle_bounds_any_mode() {
	e := errs_of(eth_head +
		'
[[signal]]
name = "S"
fields = { v = "u8" }
from = "app"
to   = "eth0"

[[frame]]
name    = "Evt"
bus     = "eth0"
id      = 0x8001
signals = ["S"]
tx      = { mode = "event", cycle_ms = -1 }
' +
		app)
	assert e.any(it.contains('tx cycle_ms must be 1..1000000'))
}

// ---- [bulk] validation tests ----

fn test_bulk_good_config_has_no_errors() {
	assert errs_of('
[[bulk]]
name     = "trace_dump"
producer = "app"
consumer = "app"
bufsz    = 64
nbuf     = 4
' + app) == []
}

fn test_bulk_missing_fields_and_bad_alignment_flagged() {
	e := errs_of('
[[bulk]]
name     = "bad_bulk"
producer = "ghost_producer"
consumer = "ghost_consumer"
bufsz    = 50
nbuf     = 0
' + app)
	assert e.any(it.contains('producer "ghost_producer" is not a declared'))
	assert e.any(it.contains('consumer "ghost_consumer" is not a declared'))
	assert e.any(it.contains('bufsz 50 must be a multiple of 32'))
	assert e.any(it.contains('nbuf 0 must be > 0'))
}

fn test_bulk_cross_core_allowed() {
	// CROSS-CORE (app core 0 -> part_b core 1) on the ThreadX target: transported through the
	// H755 shared window, so it is NO LONGER rejected — both images address the same bytes of it.
	e := errs_of('
[target]
kind = "threadx"

[[partition]]
name = "part_b"
core = 1
[[partition.thread]]
name = "thread_b"

[[bulk]]
name     = "cross_bulk"
producer = "app"
consumer = "thread_b"
bufsz    = 64
nbuf     = 4
' + app)
	assert !e.any(it.contains('cross partition'))
	assert !e.any(it.contains('cross-core bulk needs'))
}

fn test_bulk_cross_core_needs_threadx_backend() {
	// CROSS-CORE on a NON-ThreadX (host/sim) target: there is no xcore_bulk_own() shared-window
	// backend to link, so the pool must be rejected up front.
	e := errs_of('
[[partition]]
name = "part_b"
core = 1
[[partition.thread]]
name = "thread_b"

[[bulk]]
name     = "cross_bulk"
producer = "app"
consumer = "thread_b"
bufsz    = 64
nbuf     = 4
' + app)
	assert e.any(it.contains('cross-core bulk needs the shared-window backend'))
}

fn test_bulk_oversize_dimensions_rejected() {
	// nbuf * bufsz must stay well inside 32-bit range so the footprint arithmetic can't overflow
	// and silently pass the shared-window budget check.
	e := errs_of('
[[bulk]]
name     = "huge"
producer = "app"
consumer = "app"
bufsz    = 33554432
nbuf     = 67108864
' + app)
	assert e.any(it.contains('bufsz') && it.contains('exceeds'))
	assert e.any(it.contains('nbuf') && it.contains('exceeds'))
}

fn test_bulk_same_core_cross_partition_rejected() {
	// SAME-core cross-partition (both core 0): no intra-image shared region is built, so it
	// stays rejected — the shared window only bridges DIFFERENT cores.
	e := errs_of('
[[partition]]
name = "part_c"
core = 0
[[partition.thread]]
name = "thread_c"

[[bulk]]
name     = "same_core_bulk"
producer = "app"
consumer = "thread_c"
bufsz    = 64
nbuf     = 4
' + app)
	assert e.any(it.contains('cross partitions on the SAME core'))
}

// The rule applied to a config: our names take the one spelling; a bus signal keeps its DBC name
// but still shares the signal scope.
fn test_validate_applies_the_naming_rule() {
	e := errs_of('
[bus.can0]
dbc = "bus.dbc"

[[signal]]
name   = "ABS_Active"
from   = "can0"
to     = "app"
fields = { on = "bool" }

[[signal]]
name   = "AbsActive"
from   = "app"
to     = "app"
fields = { on = "bool" }

[[signal]]
name   = "abs_on"
from   = "app"
to     = "app"
fields = { on = "bool" }

[[fb]]
name   = "Brake_Monitor"
thread = "app_main"
  [[fb.handler]]
  name = "on_10ms"
  period_ms = 10
' +
		app)
	assert !e.any(it.contains('"ABS_Active" is not')), 'a DBC-named bus signal was held to PascalCase'
	assert e.any(it.contains('signal "AbsActive" collides with "ABS_Active": both generate `abs_active`'))
	assert e.any(it.contains('signal name "abs_on" is not PascalCase'))
	assert e.any(it.contains('fb name "Brake_Monitor" is not PascalCase'))
}

// The pre-[uds] diagnostic layout is refused with the move it needs, never translated: the shared
// gate (ecucheck and loom2v both run validate) says it once.
fn test_the_old_diagnostic_layout_names_its_migration() {
	arr := errs_of('
[[isotp]]
name  = "diag"
bus   = "can0"
rx_id = 0x101
tx_id = 0x102
s3_ms = 2000
security_delay_ms = 1000
' + app)
	assert arr.any(it.contains('[[isotp]] is now the [isotp] table')
		&& it.contains('move s3_ms / security_delay_ms to [uds]')), arr.str()
	keys := errs_of('
[isotp]
name  = "diag"
bus   = "can0"
rx_id = 0x101
tx_id = 0x102
security_key = "reference"
' + app)
	assert keys.any(it.contains("[isotp] `security_key` is the ISO 14229 server's setting")), keys.str()
	assert keys.any(it.contains('[isotp] `name` is gone')), keys.str()
	ok := errs_of('
[uds]
s3_ms = 2000

[isotp]
bus   = "can0"
rx_id = 0x101
tx_id = 0x102
' + app)
	assert !ok.any(it.contains('isotp') || it.contains('[uds]')), ok.str()
}

// a signal field has one width everywhere and is not an array
fn test_signal_field_types_are_sized_scalars() {
	sig := fn (fields string) string {
		return '[[signal]]\nname = "Wide"\nfields = { ${fields} }\nfrom = "app"\nto   = "app"\n'
	}
	for typ in ['int', 'uint', 'isize', 'usize'] {
		e := errs_of(sig('a = "${typ}"') + app)
		assert e.any(it.contains('field "a" is `${typ}`')), e.str()
	}
	e := errs_of(sig('words = "[16]u32"') + app)
	assert e.any(it.contains('field "words" is an array')), e.str()
	for typ in ['bool', 'u8', 'i32', 'u64', 'f32', 'f64'] {
		f := errs_of(sig('a = "${typ}"') + app)
		assert !f.any(it.contains('field "a"')), f.str()
	}
}

// @verifies REQ-NET-023
// a signal of a SOME/IP event may hold arrays, and the event one Ethernet packet (1,400 bytes)
fn test_someip_event_carries_arrays_up_to_one_packet() {
	event := fn (fields string, e2e string) []string {
		return errs_of(eth_head +
			'\n[[signal]]\nname = "Samples"\nfields = { ${fields} }\nfrom = "app"\nto   = "eth0"\n\n[[frame]]\nname    = "Wave"\nbus     = "eth0"\nid      = 0x8001\nsignals = ["Samples"]\n${e2e}\n' +
			app).filter(!it.contains('has no writing handler'))
	}
	assert event('seq = "u32", samples = "[50]f32"', '') == []
	assert event('samples = "[350]f32"', '') == []
	over := event('samples = "[350]f32", seq = "u8"', '')
	assert over.any(it.contains('1401 bytes') && it.contains('1400')), over.str()
	trailer := event('samples = "[16]f32"', 'e2e = { data_id = 1, counter_pos = 64, crc_pos = 65 }')
	assert trailer.any(it.contains('Profile 1 protects at most 64')), trailer.str()
	for bad in ['[0]u8', '[]f32', '[4]string', '[4][4]u8', '[x]u8', '[-1]u8'] {
		e := event('samples = "${bad}"', '')
		assert e.any(it.contains('samples')), '${bad}: ${e}'
	}
}

// [bus.*] fd is read in one place for every generator: true only where the bus says so
fn test_bus_fd_reads_the_bus_table_and_defaults_false() {
	doc := toml.parse_text('[bus.edge]\nfd = true\n[bus.compute]\nbitrate = 500000\n') or {
		panic('bad test toml: ${err}')
	}
	assert bus_fd(doc, 'edge')
	assert !bus_fd(doc, 'compute') // key absent
	assert !bus_fd(doc, 'body') // bus absent
	none_doc := toml.parse_text('[isotp]\nrx_id = 0x7E0\n') or { panic('bad test toml: ${err}') }
	assert !bus_fd(none_doc, 'edge') // no [bus] at all
}

// #305: Profile 5 is implemented on CAN frames; a SOME/IP trailer is Profile 1's counter-then-CRC
fn test_someip_e2e_is_profile_1() {
	trailer := eth_tx_frame.replace('signals = ["CpuLoad"]', 'signals = ["CpuLoad"]\ne2e     = { PROFILE data_id = 1, counter_pos = 1, crc_pos = 2 }')
	assert errs_of(eth_head + trailer.replace('PROFILE ', '') + app) == []
	assert errs_of(eth_head + trailer.replace('PROFILE ', 'profile = "PROFILE_01", ') + app) == []
	e := errs_of(eth_head + trailer.replace('PROFILE ', 'profile = "P05", ') + app)
	assert e.any(it.contains('eth frame "BenchTelem" e2e.profile = "P05": the SOME/IP trailer is Profile 1')), e.str()
}
