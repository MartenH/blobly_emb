module main

// @verifies REQ-EVQ-004 REQ-EVQ-006 REQ-EVQ-007
import os
import tools.sysmodel

// Queued signals on the ThreadX target (docs/communication.md "Queued signals"): the comm thread
// queues a received frame's event, an FB's events cross to another thread, and each reader is
// registered on its queue and not on a period. Runs the real generator on testdata/threadx_node; the
// host shape runs end to end in examples/events, and a target image is linked by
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
}

fn qg_generate(name string, extra string) QgOut {
	tmp := os.join_path(os.temp_dir(), 'queue_gen_${name}_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(tmp) or { panic(err) }
	src := os.read_file(os.join_path(qg_fixture, 'ecu.toml')) or { panic(err) }
	ecu := os.join_path(tmp, 'ecu.toml')
	os.write_file(ecu, src + qg_tables + extra) or { panic(err) }
	dbc := os.read_file(os.join_path(qg_fixture, 'bus.dbc')) or { panic(err) }
	dbcp := os.join_path(tmp, 'bus.dbc')
	// a layout the lean whole-frame copy cannot decode, so the event must come through the codec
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
	}
}

fn test_a_threadx_node_queues_events() {
	g := qg_generate('ok', '')
	assert g.code == 0, g.output
	// one array per queue: 4 words, then a stamp and the item per slot
	assert g.glue.contains('__global g_evq_key_event [${4 + 8 * 2}]u32')
	assert g.glue.contains('__global g_evq_key_step [${4 + 16 * 5}]u32')
	// the comm thread is the producer of the received one, and no byte-IOC cell is spent on it
	assert g.glue.contains('evq.push(&g_evq_key_event[0], 8, u32(sizeof(sig.KeyEvent)), &key_event)')
	assert !g.glue.contains('u16(sizeof(sig.KeyEvent))')
	assert g.glue.contains('evq.push(&g_evq_key_step[0], 16, u32(sizeof(sig.KeyStep)), &outp.key_step.items[i])')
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
	assert g.glue.count('evq.push(&g_evq_key_step[0]') == 2
	// no period in the manifest: 0 says it runs on events
	assert g.manifest.contains(',KeyPad,on_key_event_received,0,ctrl_slow')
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
