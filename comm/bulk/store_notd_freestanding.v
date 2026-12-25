module bulk

import osal

// at is the pool whose storage starts `off` bytes into the host's shared IOC region
@[inline]
pub fn at(off u32) &C.bulk_t {
	return unsafe { &C.bulk_t(osal.bulk_at(off)) }
}
