module main

import os

// boards/s32k358frdm/xrdc.c, CM7_0's part of the chip's protection between the cores, against a model of the
// domain controller, on the host: xrdc_host.c holds the model and the checks. It is built with -DXRDC_HOST,
// which swaps the register blocks and the core's own instructions for the model's; everything else is the code
// the board runs, the crash record's writer beside it (crash.c, its Linux board's form). The table itself is
// held against the linker scripts by tools/mpumap.

// @verifies REQ-MPU-022
// @verifies REQ-MPU-023
fn test_the_domain_controller_against_its_model() {
	root := @VMODROOT
	hal := os.join_path(root, 'third_party', 'hal_nxp', 's32', 'drivers', 's32k3', 'BaseNXP')
	assert os.is_file(os.join_path(hal, 'header', 'S32K358_XRDC.h')), 'hal_nxp headers missing: run `make deps-cmsis`'
	board := os.join_path(root, 'boards', 's32k358frdm')
	exe := os.join_path(os.vtmp_dir(), 'xrdc_host_${os.getpid()}')
	defer {
		os.rm(exe) or {}
	}
	b := os.exec(['cc', '-Wall', '-Wextra', '-Werror', '-O1', '-fno-strict-aliasing',
		'-Wno-int-to-pointer-cast', '-DXRDC_HOST', '-DBLOB_LINUX', '-DBOARD_PROTECT_CORES=1',
		'-DBOARD_SAT_CANS=2', '-I${hal}/header', '-I${hal}/include', '-I${board}',
		'-I' + os.join_path(root, 'boards', 'common'), '-I' + os.join_path(root, 'tools', 'xrdc'),
		'-o', exe, os.join_path(board, 'xrdc.c'), os.join_path(root, 'boards', 'common', 'crash.c'),
		os.join_path(root, 'tools', 'xrdc', 'xrdc_host.c')])
	assert b.exit_code == 0, b.output
	r := os.exec([exe])
	assert r.exit_code == 0, r.output
	assert r.output.contains('xrdc_host: ok'), r.output
}
