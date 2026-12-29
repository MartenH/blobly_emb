module main

import os
import tools.sysmodel

// What a point's configuration comes to in the glue of a host node (examples/io) and of a target
// (examples/h755_io_analog).

// io_glue: the lines of example `ex`'s glue, its ecu.toml edited
fn io_glue(ex string, edit fn (string) string) []string {
	dir := os.join_path(@VMODROOT, 'examples', ex)
	tmp := os.join_path(os.vtmp_dir(), 'io_glue_${ex}_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(tmp) or { panic(err) }
	ecu := os.join_path(tmp, 'ecu.toml')
	os.write_file(ecu, edit(os.read_file(os.join_path(dir, 'ecu.toml')) or { panic(err) })) or {
		panic(err)
	}
	dbc := os.join_path(dir, 'bus.dbc')
	r := os.exec([sysmodel.tool_binary('loom2v') or { panic(err) }, ecu,
		if os.exists(dbc) { dbc } else { '-' }, os.join_path(tmp, 'sig.v'),
		os.join_path(tmp, 'ports.v'), os.join_path(tmp, 'gen.v'), os.join_path(tmp, 'manifest.csv')])
	assert r.exit_code == 0, r.output
	return os.read_lines(os.join_path(tmp, 'gen.v')) or { panic(err) }
}

fn asis(s string) string {
	return s
}

// cfg_of: what the driver is told of point `name`: its pin, whether it is an output, its init level and its polarity
fn cfg_of(glue []string, name string) string {
	of := glue.filter(it.contains('io.cfg(') && it.contains("'${name}'"))
	assert of.len == 1, '${name}: ${of}'
	return of[0].all_after("'${name}', ").split(', ')[..4].join(', ')
}

// @verifies REQ-IO-020
fn test_a_points_direction_is_its_signals() {
	host := io_glue('io', asis)
	target := io_glue('h755_io_analog', asis)
	assert cfg_of(host, 'UserButton') == "'PC13', false, 0, 0"
	assert cfg_of(host, 'LedGreen') == "'PB0', true, 1, 0"
	assert cfg_of(host, 'PotVolt') == "'PA3', false, 0, 0"
	assert cfg_of(target, 'LedHi') == "'PB0', true, 0, 0"
	assert cfg_of(target, 'Pot') == "'PA3', false, 0, 0"
}

// An active-low pad changes what the driver is told of its point, and nothing else: the signals, the handlers and
// the io thread are those of an active-high one.
// @verifies REQ-IO-017
fn test_a_pads_polarity_is_the_drivers_alone() {
	for ex, points in {
		'io':             {
			'UserButton': 'PC13'
			'LedGreen':   'PB0'
		}
		'h755_io_analog': {
			'LedHi': 'PB0'
		}
	} {
		high := io_glue(ex, asis)
		low := io_glue(ex, fn [points] (s string) string {
			mut t := s
			for _, pin in points {
				at := 'pin       = "${pin}"\n'
				assert t.count(at) == 1, pin
				t = t.replace(at, at + 'active_low = true\n')
			}
			return t
		})
		for name, _ in points {
			assert cfg_of(high, name).ends_with(', 0')
			assert cfg_of(low, name) == cfg_of(high, name).trim_string_right('0') + '1'
		}
		assert low.len == high.len
		assert high.filter(it !in low).len == points.len, ex
	}
}
