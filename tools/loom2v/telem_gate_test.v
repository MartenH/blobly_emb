module main

import os
import tools.sysmodel

// No @verifies: this proves a property of the GENERATOR's output, not a requirement — the
// telemetry requirements (REQ-TELEM-002) are verified by the target tests that read the frame.
//
// Every generated telemetry send is tx_ready-gated (emb#252 defect 3). The trace drain and the
// COM bridge on the same loop can leave the Tx FIFO full for a whole burst; an ungated send()
// there returns false and the CpuLoad/LoadDetail frame is gone with nothing said. The gate is
// part of the CONDITION, not the body, so last_telem stays un-updated and the frame is still due
// on the next pass. This reads the checked-in generated glue rather than the emitter: what ships
// on the target is the artifact, and a run-model added later gets caught here without being
// wired into a test by hand.
fn test_every_generated_telemetry_send_is_tx_ready_gated() {
	root := os.dir(os.dir(os.dir(@FILE)))
	mut checked := 0
	for d in os.ls(os.join_path(root, 'examples')) or { [] } {
		f := os.join_path(root, 'examples', d, 'gen', 'loom_gen.v')
		if !os.exists(f) {
			continue
		}
		for i, line in os.read_lines(f) or { [] } {
			if !line.contains('last_telem >=') {
				continue
			}
			checked++
			assert line.contains('tx_ready()'), '${d}/gen/loom_gen.v:${i + 1} sends telemetry ' +
				'without a tx_ready() gate — a full FIFO drops it silently:\n${line}'
		}
	}
	assert checked > 0, 'found no generated telemetry sends to check — did the gen/ layout move?'
}

// The period gate is not enough on its own: CpuLoad and LoadDetail are two frames behind one
// gate, so a FIFO with exactly one free slot lets the first through and fails the second. The
// overrun counter is a DELTA — advancing last_overruns for a frame that never left deducts those
// overruns from a report nobody received, and no later frame can recover them. So the counter may
// only move on an accepted send (emb#259 r1).
fn test_the_overrun_delta_advances_only_on_an_accepted_send() {
	root := os.dir(os.dir(os.dir(@FILE)))
	mut checked := 0
	for d in os.ls(os.join_path(root, 'examples')) or { [] } {
		f := os.join_path(root, 'examples', d, 'gen', 'loom_gen.v')
		if !os.exists(f) {
			continue
		}
		lines := os.read_lines(f) or { [] }
		for i, line in lines {
			if line.trim_space() != 'last_overruns = ovr' {
				continue
			}
			checked++
			prev := if i > 0 { lines[i - 1].trim_space() } else { '' }
			assert prev.starts_with('if ch.send('), '${d}/gen/loom_gen.v:${i + 1} advances the ' +
				'overrun delta without knowing the frame went out — the lost overruns are ' +
				'unrecoverable:\n\t${prev}\n\t${line.trim_space()}'
		}
	}
	assert checked > 0, 'found no generated overrun bookkeeping to check — did LoadDetail move?'
}

// The CpuLoad frame has a byte for each of the cores 0..7. On the PC the io thread runs on any core, whatever
// core reads its points, so a node with telemetry keeps it on one of those.
fn test_the_io_threads_core_has_a_place_in_the_load_frame() {
	for c in [LoadCore{7, true, ''}, LoadCore{8, true, 'core 8 (a partition'}, LoadCore{8, false, ''}] {
		code, out := gen_io_on(c.core, c.telemetry)
		if c.refused == '' {
			assert code == 0, '${c}: ${out}'
		} else {
			assert code != 0 && out.contains(c.refused) && out.contains('does not fit the CpuLoad frame'), '${c}: ${out}'
		}
	}
}

struct LoadCore {
	core      int
	telemetry bool
	refused   string // '' = generated
}

// gen_io_on: overspeed's node with a button on the io thread's core `core`, read on core 1
fn gen_io_on(core int, telemetry bool) (int, string) {
	ex := os.join_path(@VMODROOT, 'examples', 'overspeed')
	tmp := os.join_path(os.vtmp_dir(), 'telem_core_${core}_${telemetry}_${os.getpid()}')
	os.mkdir_all(tmp) or { panic(err) }
	defer {
		os.rmdir_all(tmp) or {}
	}
	src := os.read_file(os.join_path(ex, 'ecu.toml')) or { panic(err) }
	ecu := os.join_path(tmp, 'ecu.toml')
	os.write_file(ecu, src + '
[telemetry]
enabled   = ${telemetry}
bus       = "can0"
id        = 0x7E0
period_ms = 500

[io]
core = ${core}
[[io.gpio]]
name      = "Btn"
pin       = "PB1"
period_ms = 10

[[signal]]
name   = "Btn"
fields = { on = "bool" }
from   = "io"
to     = "ctrl"

[[fb]]
name   = "BtnReader"
thread = "ctrl_main"
  [[fb.handler]]
  name      = "on_10ms"
  period_ms = 10
  reads     = ["Btn"]
') or { panic(err) }
	dbc := os.join_path(tmp, 'bus.dbc')
	os.cp(os.join_path(ex, 'bus.dbc'), dbc) or { panic(err) }
	r := os.exec([sysmodel.tool_binary('loom2v') or { panic(err) }, ecu, dbc, os.join_path(tmp, 'sig.v'),
		os.join_path(tmp, 'ports.v'), os.join_path(tmp, 'gen.v'), os.join_path(tmp, 'manifest.csv')])
	return r.exit_code, r.output
}
