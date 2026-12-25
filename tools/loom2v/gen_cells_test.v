module main

import os
import tools.sysmodel

// @verifies REQ-IO-009 REQ-TOPO-010
// The host's glue carries a signal between two threads in the boards' cells (gen_cells.v). What a
// cell does under two threads is tools/xioc/ioc_test.v's; which cells there are, tools/ecumodel's.

const gc_bin = sysmodel.tool_binary('loom2v') or { panic(err) }

// host_glue: the glue of example `ex`, its ecu.toml edited
fn host_glue(ex string, edit fn (string) string) string {
	dir := os.join_path(@VMODROOT, 'examples', ex)
	tmp := os.join_path(os.temp_dir(), 'gen_cells_${ex}_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(tmp) or { panic(err) }
	ecu := os.join_path(tmp, 'ecu.toml')
	src := os.read_file(os.join_path(dir, 'ecu.toml')) or { panic(err) }
	os.write_file(ecu, edit(src)) or { panic(err) }
	dbc := os.join_path(dir, 'bus.dbc')
	glue := os.join_path(tmp, 'gen.v')
	r := os.exec([gc_bin, ecu, if os.exists(dbc) { dbc } else { '-' }, os.join_path(tmp, 'sig.v'),
		os.join_path(tmp, 'ports.v'), glue, os.join_path(tmp, 'manifest.csv')])
	assert r.exit_code == 0, r.output
	return os.read_file(glue) or { panic(err) }
}

fn body_of(glue string, name string) string {
	return glue.all_after('fn ${name}(').all_before('\n}\n')
}

fn asis(src string) string {
	return src
}

// a wide signal two threads read: the bridge fills a cell for each, and each reads its own
fn test_a_wide_signal_with_two_reading_threads_has_two_cells() {
	g := host_glue('overspeed', fn (src string) string {
		return src.replace('fields = { kph = "u16", status = "RxStatus" }',
			'fields = { kph = "u16", status = "RxStatus", raw = "u32" }')
	})
	cells := ['vehicle_speed_to_partition_sense_ch', 'vehicle_speed_to_bus_can0_ch']
	for c in cells {
		assert g.count('C.iocb_cfg(${c}, u16(sizeof(sig.VehicleSpeed)))') == 1, c
		assert g.count('C.iocb_pub(${c}, &v_vehicle_speed)') == 2, c
	}
	assert g.count('C.iocb_get(${cells[0]}, ') == 1
	assert g.count('C.iocb_get_ever(${cells[1]}, ') == 1
	assert !g.contains('vehicle_speed_ch')
}

// every cell has its storage before the first thread starts
fn test_the_cells_are_set_up_before_a_thread_runs() {
	run := body_of(host_glue('overspeed', asis), 'run')
	assert run.contains('C.iocb_cfg(vehicle_speed_ch, ')
	assert run.index('spawn ') or { panic('no thread') } > run.last_index('C.iocb_cfg(') or { -1 }
}

// a pin's input holds the port's default until its first good sample, as on a board
fn test_an_io_input_is_taken_only_once_sampled() {
	g := host_glue('io_gpio', asis)
	assert g.contains('\tif C.iocb_get_ever(user_button_ch, &user_button_v) != 0 {\n\t\tinp.user_button = user_button_v\n\t}'), g
	assert !g.contains('C.iocb_get(user_button_ch')
}

// a route between two cores' bridges: the cell gives the last value again, so the source counts what
// it sends and only a new count feeds the staleness deadline
fn test_a_route_between_cores_counts_its_values() {
	g := host_glue('gateway', asis)
	assert g.contains('C.iocb_cfg(xr_can2_remote_speed_speed_ch, u16(sizeof(Crossing)))')
	assert g.contains('\t\t\tst.xr_rt_can2_remote_speed_speed.n++\n\t\t\tC.iocb_pub(xr_can2_remote_speed_speed_ch, &st.xr_rt_can2_remote_speed_speed)')
	assert g.contains('if xr_in_rt_can2_remote_speed_speed.n != st.rt_can2_remote_speed_speed_n {')
}
