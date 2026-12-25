module evq

import osal

// at is the queue whose storage starts `off` words into the host's shared IOC region
@[inline]
fn at(off u32) &u32 {
	return osal.evq_at(off)
}
