module bulk

import osal

// at is the pool whose storage starts `off` bytes into the host's pools' arena (osal_native.c)
@[inline]
pub fn at(off u32) &C.bulk_t {
	return unsafe { &C.bulk_t(osal.bulk_at(off)) }
}

@[inline]
fn sys(what u32, off u32, p &u8, n u32) u32 {
	return serve(what, off, p, n)
}

@[inline]
fn copy_in(to &u8, from &u8, n u32) {
	unsafe { vmemcpy(to, from, int(n)) }
}

@[inline]
fn copy_out(to &u8, from &u8, n u32) {
	unsafe { vmemcpy(to, from, int(n)) }
}

@[inline]
fn me() voidptr {
	return osal.this_thread()
}

fn refuse() {
	panic("a pool end that is not this service's")
}
