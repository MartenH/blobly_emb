module main

import os

// boards/s32k358frdm/flash_c40.c against a model of the C40 array, on the host: c40_host.c holds
// the model and the checks. The driver is built with -DC40_HOST, which swaps its two register
// blocks and its fault-tolerant read for the model's; everything else is the code the board runs.
fn test_the_c40_driver_against_the_array_model() {
	root := @VMODROOT
	hal := os.join_path(root, 'third_party', 'hal_nxp', 's32', 'drivers', 's32k3', 'BaseNXP')
	assert os.is_file(os.join_path(hal, 'header', 'S32K358_FLASH.h')), 'hal_nxp headers missing: run `make deps-cmsis`'
	// an application's driver (data flash alone), then the boot manager's (the application slot too)
	for variant in [[]string{}, ['-DC40_HOST_SLOT']] {
		exe := os.join_path(os.vtmp_dir(), 'c40_host_${os.getpid()}_${variant.len}')
		defer {
			os.rm(exe) or {}
		}
		mut cmd := ['cc', '-Wall', '-Wextra', '-Werror', '-O1', '-DC40_HOST', '-I${hal}/header',
			'-I${hal}/include', '-I' + os.join_path(root, 'boards', 's32k358frdm'),
			'-I' + os.join_path(root, 'boards', 'common')]
		cmd << variant
		cmd << ['-o', exe, os.join_path(root, 'boards', 's32k358frdm', 'flash_c40.c'),
			os.join_path(root, 'tools', 'c40', 'c40_host.c')]
		b := os.exec(cmd)
		assert b.exit_code == 0, b.output
		r := os.exec([exe])
		assert r.exit_code == 0, r.output
		assert r.output.contains('c40_host: ok'), r.output
	}
}
