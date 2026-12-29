module main

// The wake under a service's loop, on the host (osal.service_wake / osal.service_wait); a ThreadX
// image has the same calls over a semaphore (boards/common/service.c).
// @verifies REQ-SVC-001 REQ-SVC-002
import osal

const cell = 7 // the last one: the node under test in e2e_test.v is another process, with its own

fn waited(us u64) u64 {
	t0 := osal.now_us()
	osal.service_wait(cell, us)
	return osal.now_us() - t0
}

fn test_a_wait_ends_by_itself() {
	us := waited(20_000)
	assert us >= 20_000, '${us}'
}

fn test_a_wake_before_the_wait_is_kept_and_several_are_one() {
	for _ in 0 .. 3 {
		osal.service_wake(cell)
	}
	assert waited(5_000_000) < 2_000_000
	// all three were one wake: the next wait is a whole one
	assert waited(20_000) >= 20_000
}

fn test_a_wake_ends_a_wait() {
	t := spawn fn () {
		osal.sleep_us(20_000)
		osal.service_wake(cell)
	}()
	us := waited(5_000_000)
	t.wait()
	assert us >= 10_000 && us < 2_000_000, '${us}'
}

// an index no node can have is ignored, never memory past the cells
fn test_an_index_out_of_range_does_nothing() {
	for i in [-1, 8] {
		osal.service_wake(i)
		osal.service_wait(i, 5_000_000)
	}
}
