module main

import os
import tools.sysmodel

// What a point's configuration comes to in the glue of a host node (examples/io) and of a target
// (examples/h755_io_analog).

// io_glue: the lines of example `ex`'s glue, its ecu.toml edited
fn io_glue(ex string, edit fn (string) string) []string {
	glue, _ := io_gen(ex, edit)
	return glue
}

// io_gen: the lines of example `ex`'s glue and of its handlers' ports, its ecu.toml edited
fn io_gen(ex string, edit fn (string) string) ([]string, []string) {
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
	return os.read_lines(os.join_path(tmp, 'gen.v')) or { panic(err) }, os.read_lines(os.join_path(tmp,
		'ports.v')) or { panic(err) }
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

// Another pad for a point of any kind changes the one line that tells the driver its pin. A point that is added takes a
// line there and a field in the ports of its handler. All else the handlers are given stays as it was.
// @verifies REQ-IO-004
fn test_a_point_is_moved_or_added_by_configuration_alone() {
	for ex, points in {
		'io':             {
			'UserButton': ['PC13', 'PC12']
			'LedGreen':   ['PB0', 'PB7']
			'PotVolt':    ['PA3', 'PC0']
			'FanDuty':    ['PE9', 'PE11']
		}
		'h755_io_analog': {
			'Pot':     ['PA3', 'PC0']
			'FanDuty': ['PE9', 'PE11']
			'LedHi':   ['PB0', 'PB7']
		}
	} {
		was, ports := io_gen(ex, asis)
		for name, pads in points {
			now, same := io_gen(ex, fn [pads] (s string) string {
				assert s.count('"${pads[0]}"') == 1, pads[0]
				return s.replace('"${pads[0]}"', '"${pads[1]}"')
			})
			assert same == ports, name
			assert now.len == was.len
			assert was.filter(it !in now).len == 1, name
			assert cfg_of(now, name) == cfg_of(was, name).replace(pads[0], pads[1])
		}
	}
	was, ports := io_gen('io', asis)
	now, more := io_gen('io', fn (s string) string {
		handler := '  writes    = ["FanDuty", "LedHi"'
		assert s.count(handler) == 1
		return s.replace(handler, handler + ', "Horn"') +
			'\n[[io.gpio]]\nname = "Horn"\npin = "PE2"\nperiod_ms = 10\ninit = false\n' +
			'\n[[signal]]\nname = "Horn"\nfields = { on = "bool" }\nfrom = "app"\nto = "io"\n'
	})
	assert cfg_of(now, 'Horn') == "'PE2', true, 0, 0"
	for name in ['UserButton', 'LedGreen', 'LedHi', 'PotVolt', 'FanDuty'] {
		assert cfg_of(now, name) == cfg_of(was, name)
	}
	assert ports.filter(it !in more).len == 0
	assert more.filter(it !in ports && !it.contains('//')) == ['\thorn sig.Horn']
}
