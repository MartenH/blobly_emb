module bulk

// The two ends of a [[bulk]] pool as the platform holds them (docs/service-threads.md). A block too
// large for a signal crosses between two threads in a buffer of the pool; what crosses is which side
// owns the buffer (boards/common/bulk.h), and which side may write is settled by the type: a TxEnd
// fills and publishes, an RxEnd takes and releases, and neither has the other's calls.
//
// A service has an end's number (handles.v) and asks for each of these; the ethernet thread, which is
// platform code, calls them itself. No address leaves an end: every access goes through it and is
// checked against the buffer, so one that was given away cannot be touched. The price is one copy at
// each end. An end holds one buffer at a time, belongs to one thread, and never waits: a service
// returns, and is run again when the other end has moved.

// TxEnd: the producer's end.
pub struct TxEnd {
mut:
	p       C.bulk_t // nowhere until attached (bound)
	buf     &u8 = unsafe { nil } // the loaned buffer; nil when none is held
	idx     int
	nbuf    u32 // the pool as this image was built for it, never as the shared memory says
	bufsz   u32
	most    u32 // the most bytes of one block: bufsz, or less (limit)
	wake    fn (int) = unsafe { nil } // wakes the service at the other end, `peer`; nil when that end is the platform's
	peer    int
	starved bool // the last loan was refused: a buffer coming back is news
}

// RxEnd: the consumer's end.
pub struct RxEnd {
mut:
	p     C.bulk_t // nowhere until attached (bound)
	buf   &u8 = unsafe { nil } // the taken buffer; nil when none is held
	idx   int
	n     u32 // its bytes
	nbuf  u32 // the pool as this image was built for it, never as the shared memory says
	bufsz u32
	wake  fn (int) = unsafe { nil }
	peer  int
	seen  u32  // what had been published when this run began
	moved bool // this run took a buffer or gave one back
}

// bound: this end has been given its pool
@[inline]
fn bound(p C.bulk_t) bool {
	return p.tx != unsafe { nil }
}

// loan gives this end a free buffer to fill, or keeps the one it has. False when every buffer is in
// use: counted (`refused`), and the service is run again when one comes back.
pub fn (mut t TxEnd) loan() bool {
	if t.buf != unsafe { nil } {
		return true
	}
	if !bound(t.p) {
		return false
	}
	i := C.bulk_loan(t.p, t.nbuf)
	t.starved = i < 0
	if i < 0 {
		return false
	}
	t.idx = i
	t.buf = C.bulk_buf(t.p, t.nbuf, t.bufsz, u32(i))
	return true
}

// size is the most one block holds, bytes.
pub fn (t &TxEnd) size() u32 {
	return t.most
}

// write copies n bytes into the loaned buffer at `off`. False, with nothing written, when none is
// held or they do not fit. `src` is read as whoever holds the end may read it (copy_in).
pub fn (mut t TxEnd) write(off u32, src &u8, n u32) bool {
	if t.buf == unsafe { nil } || off > t.most || n > t.most - off {
		return false
	}
	copy_in(unsafe { t.buf + off }, src, n)
	return true
}

// publish gives the loaned buffer to the consumer, its first `len` bytes being the payload. False,
// and the buffer kept, when none is held or it is not that large.
pub fn (mut t TxEnd) publish(len u32) bool {
	if t.buf == unsafe { nil } || len > t.most {
		return false
	}
	t.buf = unsafe { nil }
	C.bulk_publish(t.p, t.nbuf, u32(t.idx), len)
	if t.wake != unsafe { nil } {
		t.wake(t.peer)
	}
	return true
}

// refused is how many loans found no buffer, since start.
pub fn (t &TxEnd) refused() u32 {
	return if !bound(t.p) { u32(0) } else { overflows(t.p) }
}

// rejected is how many entries of the pool named no buffer, or more bytes than one holds, and were
// passed over, since start. Any means that something has written what it should not have.
pub fn (t &TxEnd) rejected() u32 {
	return if !bound(t.p) { u32(0) } else { rejected(t.p) }
}

// take gives this end the oldest published buffer, or keeps the one it has. False when none waits.
pub fn (mut r RxEnd) take() bool {
	if r.buf != unsafe { nil } {
		return true
	}
	// a pool shared with another core is set up by its producer, which may start later
	if !bound(r.p) || !valid(r.p, r.nbuf, r.bufsz) {
		return false
	}
	mut n := u32(0)
	was := released(r.p)
	i := C.bulk_take(r.p, r.nbuf, r.bufsz, &n)
	if released(r.p) != was && r.wake != unsafe { nil } {
		r.wake(r.peer) // a buffer refused for its length went back: the producer may wait for one
	}
	if i < 0 {
		return false
	}
	r.idx = i
	r.n = n
	r.buf = C.bulk_buf(r.p, r.nbuf, r.bufsz, u32(i))
	r.moved = true
	return true
}

// len is the payload of the taken buffer, bytes; 0 when none is held.
pub fn (r &RxEnd) len() u32 {
	return if r.buf == unsafe { nil } { u32(0) } else { r.n }
}

// read copies n bytes of the taken buffer's payload from `off`. False, with nothing copied, when none
// is held or the payload ends before that.
pub fn (r &RxEnd) read(off u32, dst &u8, n u32) bool {
	if r.buf == unsafe { nil } || off > r.n || n > r.n - off {
		return false
	}
	copy_out(dst, unsafe { r.buf + off }, n)
	return true
}

// rejected is TxEnd.rejected, asked from this end; 0 until the producer has set the pool up.
pub fn (r &RxEnd) rejected() u32 {
	if !bound(r.p) || !valid(r.p, r.nbuf, r.bufsz) {
		return 0
	}
	return rejected(r.p)
}

// release gives the taken buffer back to the producer. False when none is held.
pub fn (mut r RxEnd) release() bool {
	if r.buf == unsafe { nil } {
		return false
	}
	r.buf = unsafe { nil }
	r.moved = true // also one held since an earlier run: the next can be taken now
	C.bulk_release(r.p, r.nbuf, u32(r.idx))
	if r.wake != unsafe { nil } {
		r.wake(r.peer)
	}
	return true
}

// --- for the generated code around the thread that holds the end; a service has no call for these -----

// attach binds the end to its pool; `wake(peer)` runs the service at the other end. An end is bound
// once: a second call does nothing.
pub fn (mut t TxEnd) attach(p C.bulk_t, nbuf u32, bufsz u32, wake fn (int), peer int) {
	if !bound(t.p) {
		t.p = p
		t.nbuf = nbuf
		t.bufsz = bufsz
		t.most = bufsz
		t.wake = wake
		t.peer = peer
	}
}

pub fn (mut r RxEnd) attach(p C.bulk_t, nbuf u32, bufsz u32, wake fn (int), peer int) {
	if !bound(r.p) {
		r.p = p
		r.nbuf = nbuf
		r.bufsz = bufsz
		r.wake = wake
		r.peer = peer
	}
}

// limit holds this end to blocks of at most `n` bytes, where what carries them on takes less than a
// buffer holds (a SOME/IP event). Never more than a buffer.
pub fn (mut t TxEnd) limit(n u32) {
	if n < t.bufsz {
		t.most = n
	}
}

// begin marks the start of a run, so that `pending` answers about what came after it.
pub fn (mut t TxEnd) begin() {
	t.starved = false
}

pub fn (mut r RxEnd) begin() {
	r.moved = false
	r.seen = if !bound(r.p) || !valid(r.p, r.nbuf, r.bufsz) { u32(0) } else { published(r.p) }
}

// pending: is there a reason to run the service again at once? A producer that was refused, once a
// buffer is free.
pub fn (t &TxEnd) pending() bool {
	return t.starved && free(t.p, t.nbuf) > 0
}

// A consumer, while buffers wait and the last run took one, gave one back, or another came during it. One that
// leaves a buffer waiting on purpose, because what it makes has nowhere to go yet, is not run again
// for that same buffer.
pub fn (r &RxEnd) pending() bool {
	if !bound(r.p) || !valid(r.p, r.nbuf, r.bufsz) || ready(r.p, r.nbuf) == 0 {
		return false
	}
	return r.moved || published(r.p) != r.seen
}
