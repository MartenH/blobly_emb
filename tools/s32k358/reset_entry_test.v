module main

import os

// boards/s32k358frdm/reset.S, the S32K358's first instructions, read as each of its images builds it. The
// chip's own start-up code stops starting the application after more than eight resets in one power cycle,
// unless DCMRWP1's bits 22 and 23 say not to (issue 570; the board's docs, "Recovery mode"). What is held
// here: every image of CM7_0 sets both, first thing after the watchdog, and leaves the register's other bits
// alone. That the start-up code then does as its manual says is the bench's to show.

const root = @VMODROOT
const reset_s = os.join_path(root, 'boards', 's32k358frdm', 'reset.S')
const gpr_h = os.join_path(root, 'third_party', 'hal_nxp', 's32', 'drivers', 's32k3', 'BaseNXP',
	'header', 'S32K358_DCM_GPR.h')
const no_recovery = u32(1) << 22 | u32(1) << 23

// entry: the reset entry's instructions as the image with these defines gets them, one a line, its
// comments gone
fn entry(defines []string) []string {
	mut args := ['cc', '-E', '-P', '-x', 'assembler-with-cpp']
	args << defines
	args << reset_s
	r := os.exec(args)
	assert r.exit_code == 0, r.output
	all := r.output.split_into_lines().map(it.trim_space()).filter(it != '')
	first := all.index('board_reset_entry:')
	assert first >= 0, 'reset.S has no board_reset_entry'
	last := all.index('b Reset_Handler')
	assert last > first, 'board_reset_entry does not end in Reset_Handler'
	return all[first + 1..last]
}

// equ: the value reset.S gives a name
fn equ(name string) u32 {
	text := os.read_file(reset_s) or { panic(err) }
	for line in text.split_into_lines() {
		l := line.trim_space()
		if l.starts_with('.equ ${name},') {
			return u32(l.all_after(',').all_before('/*').trim_space().parse_uint(0, 32) or {
				panic('${l}: ${err}')
			})
		}
	}
	panic('reset.S has no .equ ${name}')
}

// @verifies REQ-ECU-034
fn test_every_image_of_cm7_0_asks_to_be_started_after_any_reset() {
	set := ['ldr r0, =DCMRWP1', 'ldr r1, [r0]', 'orr r1, r1, #DCMRWP1_NO_RECOVERY', 'str r1, [r0]']
	for defines in [[]string{}, ['-DBOARD_BOOT_IMAGE'], ['-DBOARD_BEHIND_BOOT']] {
		code := entry(defines)
		at := code.index(set[0])
		assert at >= 0, 'an image built with ${defines} never sets DCMRWP1'
		assert code[at..at + set.len] == set, 'an image built with ${defines}'
		// nothing before it but the clock gates and the watchdog: no RAM, no reset cause, no other
		// image's word, and no call
		for line in code[..at] {
			assert !line.starts_with('bl ') && !line.contains('ITCMCR') && !line.contains('MC_RGM')
				&& !line.contains('board_boot_cause'), 'an image built with ${defines} does "${line}" first'
		}
		// and nothing jumps over it but a core that is not CM7_0
		over := code[at + set.len]
		assert over == '3:', over
		assert code.filter(it.ends_with(' 3f')) == ['bne 3f'], 'more than one way past DCMRWP1'
		skip := code.index('bne 3f')
		assert code[skip - 1] == 'cmp r1, #CPXNUM_CM7_0'
	}
}

// CM7_2 is started by CM7_0, whose register it is
fn test_cm7_2_leaves_it_to_cm7_0() {
	assert entry(['-DBOARD_SATELLITE']).filter(it.contains('DCMRWP1')).len == 0
}

fn test_the_register_and_its_bits() {
	assert equ('DCMRWP1_NO_RECOVERY') == no_recovery
	header := os.read_file(gpr_h) or { panic('hal_nxp headers missing: run `make deps-cmsis`') }
	base := header.all_after('#define IP_DCM_GPR_BASE ').all_before('\n').trim_space().trim('()u')
	offset := header.all_after(' DCMRWP1; ').all_before('*/').all_after('offset: ').trim_space()
	assert equ('DCMRWP1') == u32(base.parse_uint(0, 32)! + offset.parse_uint(0, 32)!)
}
