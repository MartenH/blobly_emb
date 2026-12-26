module main

import os

fn test_results_in_a_log() {
	files := ['comm/a_test.v', 'comm/b_test.v', 'tools/c_test.v', 'tools/d_test.v', 'boot/a_test.v']
	whole := files.map(os.real_path(it))
	log := '---- Testing... ----
OK   [ 1/ 5] C:   101.0 ms, R:     1.234 ms ${whole[0]}
tools/loom2v/x.v:1:2: notice: OK as it is, tools/d_test.v
FAIL [ 2/ 5] C:   101.0 ms, R:     1.234 ms ${whole[1]}
>> assertion in ${whole[1]}
SKIP [ 3/ 5]     0.000 ms tools/c_test.v
Summary for all V _test.v files: 1 failed, 1 passed, 1 skipped, 3 total.
OK     1.234 ms comm/b_test.v
'
	// d has no line of its own, boot/a_test.v is not comm/a_test.v, and b failed once
	assert results_in(log, files) == {
		files[0]: 'pass'
		files[1]: 'fail'
		files[2]: 'pass'
	}
}

fn test_a_file_that_passed_in_the_log_is_not_run() {
	// there is no such file, so a run of it would fail
	f := 'comm/no_such_test.v'
	assert v_test_results([f], 'OK     1.234 ms ${f}') == {
		f: 'pass'
	}
}
