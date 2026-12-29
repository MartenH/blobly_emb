module main

import os

// The boards' IO driver on the host, with its registers in plain memory (ioregs_host.c): the polarity of a pad,
// and which PWM carriers it refuses.
// @verifies REQ-IO-017, REQ-IO-022

const root = @VMODROOT

fn run(name string, flags []string) {
	device := os.join_path(root, 'third_party', 'cmsis_device_h7', 'Include')
	core := os.join_path(root, 'third_party', 'cmsis_core', 'CMSIS', 'Core', 'Include')
	assert os.is_file(os.join_path(device, 'stm32h755xx.h')), '${device} missing: run `make deps-cmsis`'
	exe := os.join_path(os.vtmp_dir(), 'ioregs_${name}_${os.getpid()}')
	defer {
		os.rm(exe) or {}
	}
	// the Arm core's header read as empty, since only an Arm compiler can read it; and the DMA's addresses are
	// 32 bits, a PC's pointers 64
	mut cmd := ['cc', '-Wall', '-Wextra', '-Werror', '-Wno-pointer-to-int-cast', '-O1', '-DSTM32H755xx',
		'-DCORE_CM7', '-D__CORE_CM7_H_GENERIC', '-D__CORE_CM7_H_DEPENDANT', '-D__IO=volatile',
		'-D__I=volatile const', '-D__O=volatile', '-I${device}', '-I${core}',
		'-I' + os.join_path(root, 'driver', 'io'), '-I' + os.join_path(root, 'boards', 'common')]
	cmd << flags
	cmd << ['-o', exe, os.join_path(root, 'tools', 'ioregs', 'ioregs_host.c'),
		os.join_path(root, 'driver', 'io', 'io_stm32.c')]
	b := os.exec(cmd)
	assert b.exit_code == 0, b.output
	r := os.exec([exe])
	assert r.exit_code == 0, r.output
	assert r.output.contains('ioregs_host: ok'), r.output
}

fn test_a_board_with_a_pwm_map() {
	run('map', [])
}

fn test_a_board_without_one() {
	run('no_map', ['-DNO_PWM_MAP'])
}
