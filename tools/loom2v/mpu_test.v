module main

import os

// The generated threads' stacks are larger by what the guard under each takes
// (boards/common/mpu.h): the number is stated on both sides, and is one number.
// @verifies REQ-MPU-006
fn test_a_generated_stack_has_the_guards_room() {
	h := os.read_file(os.join_path(@VMODROOT, 'boards/common/mpu.h')) or { panic(err) }
	guard := h.all_after('#define MPU_GUARD ').all_before('u').int()
	assert guard == 128
	assert h.contains('#define MPU_GUARD_ROOM (2u * MPU_GUARD)')
	assert stack_guard_room == 2 * guard
	assert stack_global('front', 4096) == '\tg_front_stack [${4096 + 2 * guard}]u8'
}
