module main

// @verifies REQ-EVQ-004 REQ-EVQ-006 REQ-EVQ-007
import os
import tools.sysmodel

// Queued signals on the ThreadX target (docs/communication.md "Queued signals"): the comm thread
// queues a received frame's event, an FB's events cross to another thread, and each reader is
// registered on its queue and not on a period. Runs the real generator on testdata/threadx_node; the
// host shape runs end to end in examples/service, and a target image is linked by
// scripts/glue_link_check.sh.
const qg_fixture = os.join_path(@DIR, 'testdata', 'threadx_node')

const qg_bin = sysmodel.tool_binary('loom2v') or { panic(err) }

const qg_tables = '
[[signal]]
name   = "KeyEvent"
fields = { key = "u16" }
from   = "can0"
to     = "app"
queue  = 8

[[signal]]
name   = "KeyStep"
fields = { key = "u16", at = "u64" }
from   = "app"
to     = "app"
queue  = 16

[[fb]]
name   = "KeyPad"
thread = "ctrl_slow"
  [[fb.handler]]
  name   = "on_key_event_received"
  on     = "KeyEvent"
  reads  = ["KeyEvent"]
  writes = ["KeyStep"]
  [[fb.handler]]
  name      = "on_100ms"
  period_ms = 100
  writes    = ["KeyStep"]

[[fb]]
name   = "KeyCount"
thread = "load_fast"
  [[fb.handler]]
  name  = "on_key_step_received"
  on    = "KeyStep"
  reads = ["KeyStep"]
'

struct QgOut {
	code     int
	output   string
	glue     string
	ports    string
	manifest string
	build    string
	cells    string
}

fn qg_generate(name string, extra string) QgOut {
	return qg_generate_with(name, qg_tables + extra)
}

fn qg_generate_with(name string, tables string) QgOut {
	tmp := os.join_path(os.temp_dir(), 'queue_gen_${name}_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(tmp) or { panic(err) }
	src := os.read_file(os.join_path(qg_fixture, 'ecu.toml')) or { panic(err) }
	ecu := os.join_path(tmp, 'ecu.toml')
	os.write_file(ecu, src + tables) or { panic(err) }
	dbc := os.read_file(os.join_path(qg_fixture, 'bus.dbc')) or { panic(err) }
	dbcp := os.join_path(tmp, 'bus.dbc')
	os.write_file(dbcp, dbc.replace('BO_ 512 WorkloadFrame', 'BO_ 292 EventFrame: 8 Tester\n SG_ KeyEvent : 8|12@1+ (1,0) [0|4095] "" SUT\n\nBO_ 512 WorkloadFrame')) or {
		panic(err)
	}
	out := ['sig.v', 'ports.v', 'gen.v', 'manifest.csv'].map(os.join_path(tmp, it))
	r := os.exec([qg_bin, ecu, dbcp, out[0], out[1], out[2], out[3]])
	return QgOut{
		code:     r.exit_code
		output:   r.output
		glue:     os.read_file(out[2]) or { '' }
		ports:    os.read_file(out[1]) or { '' }
		manifest: os.read_file(out[3]) or { '' }
		build:    os.read_file(os.join_path(tmp, 'loom_build.mk')) or { '' }
		cells:    os.read_file(os.join_path(tmp, 'ioc_cells.h')) or { '' }
	}
}

fn test_a_threadx_node_queues_events() {
	g := qg_generate('ok', '')
	assert g.code == 0, g.output
	// each queue has a place in the platform's arena: 4 words, then a stamp and the item per slot,
	// the next one on a cache line of its own. The generated module holds no queue memory.
	assert g.glue.contains('const evq_off_key_event = u32(0)')
	assert g.glue.contains('const evq_off_key_step = u32(32)') // 4 + 8 * 2 = 20 words
	assert !g.glue.split_into_lines().any(it.contains('__global') && it.contains('evq'))
	assert g.build.contains('-d evq_words=${32 + 96}\n'), g.build // 4 + 16 * 5 = 84 words
	// the comm thread is the producer of the received one
	assert g.glue.contains('evq.push(evq_off_key_event, 8, u32(sizeof(sig.KeyEvent)), &v_key_event)')
	assert g.glue.contains('evq.push(evq_off_key_step, 16, u32(sizeof(sig.KeyStep)), &outp.key_step.items[i])')
	// the readers run on events; the periodic handlers beside them are untouched
	assert g.glue.contains('sched.on_event(evq_pending_key_event, 8, handler_app_key_pad_on_key_event_received, st)'), g.glue
	assert g.glue.contains('sched.on_event(evq_pending_key_step, 16, handler_app_key_count_on_key_step_received, st)')
	assert g.glue.contains('sched.every(10000, handler_app_load_fast_on_10ms, st)')
	// the ports: the event with the count lost before it, and send() on the sender's side
	assert g.ports.contains('pub struct KeyPadKeyEventIn {')
	assert g.ports.contains('\tkey_event_lost u32')
	assert g.ports.contains('pub fn (mut q KeyStepEvents) send(e sig.KeyStep) bool {')
	// two handlers on one thread send it: one port type, and each queues what its run sent
	assert g.ports.count('pub struct KeyStepEvents {') == 1
	assert g.glue.count('evq.push(evq_off_key_step') == 2
	// the 16 events of 16 bytes in ctrl_slow's Out port are application memory, and none of its stack
	assert g.glue.contains(stack_global('ctrl_slow', 4096)), g.glue
	// no period in the manifest: 0 says it runs on events
	assert g.manifest.contains(',KeyPad,on_key_event_received,0,ctrl_slow')
}

// neither the received event nor the one between two threads is a latest value: no cell is theirs
fn test_a_queue_takes_no_cell() {
	with := qg_generate('cells', '')
	without := qg_generate_with('nocells', '')
	assert with.code == 0, with.output
	assert without.code == 0, without.output
	assert with.cells.contains('#define IOCB_N ')
	assert with.cells == without.cells
}

// a receive check's verdict is a status, and an event has no place for one
fn test_an_event_in_a_checked_frame_is_refused() {
	g := qg_generate('deadline', '
[[frame]]
name = "EventFrame"
bus  = "can0"
rx   = { timeout_ms = 200 }
')
	assert g.code != 0
	assert g.output.contains('queued signal "KeyEvent" is received in frame "event_frame", which has a deadline'), g.output
}

// the arena's two fixed sizes are the ones the generator holds a node to
fn test_the_arena_is_the_size_the_generator_counts_on() {
	root := os.join_path(@DIR, '..', '..')
	host := os.read_file(os.join_path(root, 'osal', 'osal_native.c')) or { panic(err) }
	assert host.contains('#define EVQ_ARENA_WORDS ${evq_host_words}\n')
	bare := os.read_file(os.join_path(root, 'comm', 'evq', 'store_d_freestanding.v')) or { panic(err) }
	assert bare.contains('$' + "d('evq_words', ${evq_bare_words})")
}

// a bare-metal image's arena has a fixed size, so a node past it is refused, not linked short
fn test_a_bare_metal_node_past_the_arena_is_refused() {
	tmp := os.join_path(os.temp_dir(), 'queue_gen_bare_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(tmp) or { panic(err) }
	ex := os.join_path(@DIR, '..', '..', 'examples', 'h735_app')
	src := os.read_file(os.join_path(ex, 'ecu.toml')) or { panic(err) }
	ecu := os.join_path(tmp, 'ecu.toml')
	out := ['sig.v', 'ports.v', 'gen.v', 'manifest.csv'].map(os.join_path(tmp, it))
	for n in [7, 8] { // 144 words each: 4 + 64 * 2, on a 16-word line
		mut tables := ''
		for i in 0 .. n {
			tables += '
[[signal]]
name   = "Ev${i}"
fields = { v = "u32" }
from   = "app"
to     = "app"
queue  = 64

[[fb]]
name   = "Snd${i}"
thread = "app_main"
  [[fb.handler]]
  name      = "on_100ms"
  period_ms = 100
  writes    = ["Ev${i}"]

[[fb]]
name   = "Rcv${i}"
thread = "app_main"
  [[fb.handler]]
  name  = "on_ev${i}_received"
  on    = "Ev${i}"
  reads = ["Ev${i}"]
'
		}
		os.write_file(ecu, src + tables) or { panic(err) }
		r := os.exec([qg_bin, ecu, os.join_path(ex, 'bus.dbc'), out[0], out[1], out[2], out[3]])
		if n == 7 {
			assert r.exit_code == 0, r.output
		} else {
			assert r.exit_code != 0
			assert r.output.contains('need 4608 bytes together, and this target holds 4096'), r.output
		}
	}
}

// no two queues overlap, and each starts a cache line
fn test_queue_offsets() {
	mut m := Model{}
	for i, depth in [1, 0, 64, 3] {
		name := 'S${i}'
		m.sig_names << name
		m.sig_of[name] = SigInfo{
			name:  name
			queue: depth
		}
	}
	off, words := queue_offsets(m, '')
	assert off.keys() == ['S0', 'S2', 'S3']
	mut end := 0
	for name, at in off {
		assert at == end && at % 16 == 0
		end = at + queue_words(m.sig_of[name] or { SigInfo{} })
	}
	assert end == words
	assert queue_build_flag(m, '') == ' -d evq_words=${words}'
	assert queue_build_flag(Model{}, '') == ''
}
