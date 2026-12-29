module main

import os
import tools.sysmodel

// @verifies REQ-MPU-019
// What the helper core of the H755 is refused, one test for the whole list (docs/memory-protection.md
// "The helper core"): in the configuration by loom2v, run here on testdata/two_core with each of them
// given to the second core; in C written by hand by scripts/check_fence.sh, which
// scripts/check_fence_test.sh tries and which every image of that core has to go through.

const root = @VMODROOT

// refusal: what loom2v says to testdata/two_core with `edit` done to its ecu.toml
fn refusal(name string, edit fn (string) string) string {
	tmp := os.join_path(os.vtmp_dir(), 'helper_${name}_${os.getpid()}')
	os.rmdir_all(tmp) or {}
	defer {
		os.rmdir_all(tmp) or {}
	}
	ex := os.join_path(tmp, 'two_core')
	os.mkdir_all(ex) or { panic(err) }
	from := os.join_path(@DIR, 'testdata', 'two_core')
	os.cp(os.join_path(from, 'bus.dbc'), os.join_path(ex, 'bus.dbc')) or { panic(err) }
	src := os.read_file(os.join_path(from, 'ecu.toml')) or { panic(err) }
	os.write_file(os.join_path(ex, 'ecu.toml'), edit(src)) or { panic(err) }
	bin := sysmodel.tool_binary('loom2v') or { panic(err) }
	r := os.exec([bin, os.join_path(ex, 'ecu.toml'), os.join_path(ex, 'bus.dbc'), os.join_path(tmp, 'sig.v'),
		os.join_path(tmp, 'ports.v'), os.join_path(tmp, 'gen.v'), os.join_path(tmp, 'manifest.csv')])
	assert r.exit_code != 0, '${name}: it was generated'
	return r.output
}

fn with_bus(src string, bus string) string {
	at := '[[partition]]\nname    = "app"'
	assert src.count(at) == 1
	return src.replace(at, '${bus}\n${at}')
}

fn test_the_configuration_gives_it_none_of_the_main_cores_work() {
	eth_here := refusal('ethbus', fn (src string) string {
		return with_bus(src, '[bus.eth0]\nkind      = "eth"\ninterface = "eth0"\ncore      = 1\n')
	})
	assert eth_here.contains('only a CAN bus may be there'), eth_here

	event := refusal('event', fn (src string) string {
		return
			with_bus(src, '[bus.eth0]\nkind      = "eth"\ninterface = "eth0"\ncore      = 0\n') +
			'\n[[signal]]\nname   = "Far"\nfields = { v = "u32" }\nfrom   = "m4"\nto     = "eth0"\n' +
			'\n[[frame]]\nname    = "FarEvent"\nbus     = "eth0"\nservice = 0x1234\nevent   = 0x8001\nsignals = ["Far"]\ntx      = { mode = "cyclic", cycle_ms = 100 }\n'
	})
	assert event.contains('eth signal "Far" ends in satellite partition "m4"'), event

	pin := refusal('pin', fn (src string) string {
		return src +
			'\n[io]\ncore = 1\n\n[[io.gpio]]\nname      = "Beeper"\npin       = "PB0"\nperiod_ms = 10\ninit      = false\n' +
			'\n[[signal]]\nname   = "Beeper"\nfields = { on = "bool" }\nfrom   = "m4"\nto     = "io"\n'
	})
	assert pin.contains("[io].core = 1 is not the owner image's core (0"), pin

	service := refusal('service', fn (src string) string {
		at := 'name     = "m4_stress"\npriority = 12\n'
		assert src.count(at) == 1
		return src.replace(at, '${at}\n[[partition.thread]]\nname     = "m4_far"\npriority = 13\n') +
			'\n[[service]]\nname    = "Far"\nthread  = "m4_far"\nwait_ms = 100\ndeadline_ms = 1000\nstack   = 1024\n'
	})
	assert service.contains("services are generated for the owner's image only"), service

	journal := refusal('journal', fn (src string) string {
		at := 'name   = "M4Stress"\n'
		assert src.count(at) == 1
		return src.replace(at, '${at}persist = "now"\n')
	})
	assert journal.contains('persistent signal "M4Stress"'), journal
}

// its FBs share one memory map, so there is no second partition to keep apart from the first
fn test_it_runs_one_partition() {
	two := refusal('two', fn (src string) string {
		return src +
			'\n[[partition]]\nname  = "m4b"\ncore  = 1\nimage = "../two_core_m4b"\n\n[[partition.thread]]\nname     = "m4b_app"\npriority = 13\n' +
			'\n[[fb]]\nname   = "Other"\nthread = "m4b_app"\n\n[[fb.handler]]\nname      = "on_5ms"\nperiod_ms = 5\n'
	})
	assert two.contains('partitions "m4" and "m4b" are both on core 1'), two
	assert two.contains('"The helper core"'), two
}

// whether a second core has a bus, or takes privileges from handlers, is the board's to say, so its
// build refuses both: a CAN bus in the image's gen/loom_build.mk (satcomm_gen_test.v), which this board
// does not allow, and handlers without privileges in the C that calls them
fn test_the_board_refuses_it_a_bus_and_separate_handlers() {
	mk := os.read_file(os.join_path(root, 'boards', 'h755zi', 'board.mk')) or { panic(err) }
	assert !mk.contains('BOARD_SAT_CAN')
	assert mk.contains('\nMCU_MPU_REGIONS_SAT := 8\n')
	call := os.join_path(root, 'boards', 'common', 'app_call.c')
	r := os.exec(['cc', '-E', '-DMCU_MPU_REGIONS=8', '-I${root}/boards/common', call])
	assert r.exit_code != 0
	assert r.output.contains('this core has no region to spare for application memory'), r.output
}

// the hand-written C of every image of a core with a fence is held against the fence
fn test_each_of_its_images_is_checked() {
	mut found := 0
	ex := os.join_path(root, 'examples')
	mut dirs := (os.ls(ex) or { panic(err) }).map(os.join_path(ex, it))
	for d in dirs.clone() {
		dirs << (os.ls(os.join_path(d, 'nodes')) or { []string{} }).map(os.join_path(d, 'nodes', it))
	}
	for mk in dirs.map(os.join_path(it, 'Makefile')) {
		src := os.read_file(mk) or { continue }
		if !src.contains('$(MCU_SAT)') {
			continue
		}
		board := src.all_after('\nBOARD := ').all_before('\n')
		bmk := os.read_file(os.join_path(root, 'boards', board, 'board.mk')) or { panic(err) }
		// a board without the file has no MPU to fence a core with (the Linux board: its page tables do it)
		table := os.read_file(os.join_path(root, 'boards', board, 'mpu_map.h')) or { '' }
		fenced := table.contains('#define MPU_FENCE')
		assert fenced == bmk.contains('\nBOARD_SAT_CLOSED '), '${board}: the list of what the fence closes'
		assert fenced == src.contains('\n\t$(REPO)/scripts/check_fence.sh $@ $(BOARD_SAT_CLOSED)\n'), mk
		if fenced {
			found++
		}
	}
	assert found > 0
}
