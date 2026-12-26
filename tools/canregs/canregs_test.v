module main

import os

// The boards' register-level CAN drivers on the host, each against a model of its controller
// (canregs_host.c): the source a board runs, with its registers in plain memory.
// @verifies REQ-CAN-DRV-005, REQ-CAN-DRV-007, REQ-CAN-DRV-008, REQ-CAN-DRV-009, REQ-CAN-DRV-010

const root = @VMODROOT
const third_party = os.join_path(root, 'third_party')

fn run(name string, header string, flags []string) {
	assert os.is_file(header), '${header} missing: run `make deps-cmsis`'
	exe := os.join_path(os.vtmp_dir(), 'canregs_${name}_${os.getpid()}')
	defer {
		os.rm(exe) or {}
	}
	mut cmd := ['cc', '-Wall', '-Wextra', '-Werror', '-fms-extensions', '-O1',
		'-I' + os.join_path(root, 'driver', 'can')]
	cmd << flags
	cmd << ['-o', exe, os.join_path(root, 'tools', 'canregs', 'canregs_host.c')]
	b := os.exec(cmd)
	assert b.exit_code == 0, b.output
	r := os.exec([exe])
	assert r.exit_code == 0, r.output
	assert r.output.contains('canregs_host: ok'), r.output
}

fn test_the_stm32h7_driver() {
	device := os.join_path(third_party, 'cmsis_device_h7', 'Include')
	core := os.join_path(third_party, 'cmsis_core', 'CMSIS', 'Core', 'Include')
	run('fdcan', os.join_path(device, 'stm32h723xx.h'), ['-DBLOB_CAN_FDCAN', '-DSTM32H723xx',
		'-I${device}', '-I${core}'])
}

fn test_the_s32k358_driver() {
	hal := os.join_path(third_party, 'hal_nxp', 's32', 'drivers', 's32k3', 'BaseNXP')
	core := os.join_path(third_party, 'cmsis_core', 'CMSIS', 'Core', 'Include')
	run('flexcan', os.join_path(hal, 'header', 'S32K358_FLEXCAN.h'), [
		'-DBLOB_CAN_FLEXCAN',
		'-DS32K358',
		'-DBLOB_FLEXCAN_PE_HZ=40000000',
		'-I${hal}/header',
		'-I${hal}/include',
		'-I${core}',
	])
}
