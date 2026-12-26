module main

import os

// The cross-core host tests (xcore_down_test.v, xcore_life_test.v, xcore_queue_test.v, xcore_halves_test.v) compile the shared owner and
// satellite halves against ONE board's xcore.h, the H755's unless a define names another. This
// runs them against every other two-core board's, so a board's map is held to the same tests.
const other_boards = {
	's32k358frdm': 'xcore_s32k358'
	'linux':       'xcore_linux'
}

fn test_every_two_core_board_has_its_run() {
	boards := os.join_path(@VMODROOT, 'boards')
	for b in os.ls(boards) or { panic(err) } {
		if b == 'h755zi' || !os.exists(os.join_path(boards, b, 'xcore.h')) {
			continue
		}
		assert b in other_boards, '${b} has an xcore.h and no run of the cross-core host tests'
	}
}

fn test_the_cross_core_tests_pass_on_every_board() {
	for b, define in other_boards {
		for t in ['xcore_down_test.v', 'xcore_life_test.v', 'xcore_queue_test.v',
			'xcore_halves_test.v'] {
			// a test file compiled by name is run
			r := os.exec([@VEXE, '-cc', 'cc', '-enable-globals', '-d', define,
				os.join_path(@VMODROOT, 'tools', 'xioc', t)])
			assert r.exit_code == 0, '${t} against boards/${b}/xcore.h:\n${r.output}'
		}
	}
}
