module power

import comm.nm

// the waker word's flags are comm/nm's, which publishes it
fn test_the_waker_flags_are_the_nm_ones() {
	assert waker_own == nm.waker_own
	assert waker_named == nm.waker_named
}
