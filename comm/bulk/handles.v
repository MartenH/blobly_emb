@[has_globals]
module bulk

// What a service holds of a [[bulk]] pool: the number of an end, in its own memory, and no more
// (docs/service-threads.md "Buffer pools"). The end itself (ends.v) is the platform's, and every call
// here is one system call to it. A service runs without privileges (docs/memory-protection.md), so that
// call is the only way to a buffer. It is answered for the thread that opened the end and no other: a
// number the service has written over is refused like any other violation, and moves no buffer.
//
// The PC makes the same call as a function call, so what a test finds here is what a board does.

// Tx: the producer's end, as the service has it.
pub struct Tx {
mut:
	end  u32 // which end, from 1; 0 before it is opened
	most u32 // the most bytes of one block
}

// Rx: the consumer's end, as the service has it.
pub struct Rx {
mut:
	end  u32
	held u32 // 1 + the payload of the taken buffer, bytes; 0 when none is held
}

// loan gives this end a free buffer to fill, or keeps the one it has. False when every buffer is in
// use: counted (`refused`), and the service is run again when one comes back.
pub fn (mut t Tx) loan() bool {
	return ask(t.end, .loan, 0, unsafe { nil }, 0) != 0
}

// size is the most one block holds, bytes.
pub fn (t &Tx) size() u32 {
	return t.most
}

// write copies n bytes into the loaned buffer at `off`. False, with nothing written, when none is
// held or they do not fit.
pub fn (mut t Tx) write(off u32, src &u8, n u32) bool {
	return ask(t.end, .write, off, src, n) != 0
}

// publish gives the loaned buffer to the consumer, its first `len` bytes being the payload. False,
// and the buffer kept, when none is held or it is not that large.
pub fn (mut t Tx) publish(len u32) bool {
	return ask(t.end, .publish, 0, unsafe { nil }, len) != 0
}

// refused is how many loans found no buffer, since start.
pub fn (t &Tx) refused() u32 {
	return ask(t.end, .refused, 0, unsafe { nil }, 0)
}

// rejected is how many entries of the pool named no buffer, or more bytes than one holds, and were
// passed over, since start. Any means that something has written what it should not have.
pub fn (t &Tx) rejected() u32 {
	return ask(t.end, .tx_rejected, 0, unsafe { nil }, 0)
}

// take gives this end the oldest published buffer, or keeps the one it has. False when none waits.
pub fn (mut r Rx) take() bool {
	r.held = ask(r.end, .take, 0, unsafe { nil }, 0)
	return r.held != 0
}

// len is the payload of the taken buffer, bytes; 0 when none is held.
pub fn (r &Rx) len() u32 {
	return if r.held == 0 { u32(0) } else { r.held - 1 }
}

// read copies n bytes of the taken buffer's payload from `off`. False, with nothing copied, when none
// is held or the payload ends before that.
pub fn (r &Rx) read(off u32, dst &u8, n u32) bool {
	return ask(r.end, .read, off, dst, n) != 0
}

// release gives the taken buffer back to the producer. False when none is held.
pub fn (mut r Rx) release() bool {
	r.held = 0
	return ask(r.end, .release, 0, unsafe { nil }, 0) != 0
}

// rejected is Tx.rejected, asked from this end; 0 until the producer has set the pool up.
pub fn (r &Rx) rejected() u32 {
	return ask(r.end, .rx_rejected, 0, unsafe { nil }, 0)
}

// Op: what a service asks of an end. A producer's come before `take`, a consumer's from it on.
enum Op as u32 {
	loan
	write
	publish
	refused
	tx_rejected
	take
	read
	release
	rx_rejected
}

@[inline]
fn ask(end u32, op Op, off u32, p &u8, n u32) u32 {
	if end == 0 {
		return 0 // not opened: it holds nothing, and there is nobody to ask
	}
	return sys(end << 8 | u32(op), off, p, n)
}

// --- the platform's side of the call ----------------------------------------------------------------

// Held is an end a service has the number of, and the thread it was opened on.
struct Held {
mut:
	tx    &TxEnd  = unsafe { nil }
	rx    &RxEnd  = unsafe { nil }
	owner voidptr = unsafe { nil }
}

// The ends of this image's services. loom2v sizes it to them (`-d bulk_ends=N` in gen/loom_build.mk);
// the PC has the default, which loom2v holds a node to (bulk_host_ends there).
__global g_bulk_ends [$d('bulk_ends', 32)]Held

// open gives the thread that calls it end `i` of its image, for its service. Once, when the end is
// attached: what a service is told about its pool does not change after that. Called on the end by its
// global's name: through a reference, V keeps a copy of what holds the end on the heap.
pub fn (mut t TxEnd) open(i int) Tx {
	g_bulk_ends[i] = Held{
		tx:    unsafe { t }
		owner: me()
	}
	return Tx{
		end:  u32(i) + 1
		most: t.most
	}
}

pub fn (mut r RxEnd) open(i int) Rx {
	g_bulk_ends[i] = Held{
		rx:    unsafe { r }
		owner: me()
	}
	return Rx{
		end: u32(i) + 1
	}
}

// may: is this an end of the thread that asks, and on the side that has this call? Every bit of `what`
// is the service's to have got wrong.
fn may(what u32) bool {
	i := what >> 8
	if i == 0 || i > u32(g_bulk_ends.len) {
		return false
	}
	h := &g_bulk_ends[i - 1]
	op := what & 0xFF
	mine := h.owner == me()
	return if op < u32(Op.take) {
		mine && h.tx != unsafe { nil }
	} else {
		mine && h.rx != unsafe { nil } && op <= u32(Op.rx_rejected)
	}
}

// serve does what a service asked, with the platform's privileges and on its stack
// (boards/common/app_call.c app_sys). The ends check what they are given; this checks whose end it is.
@[export: 'bulk_serve']
fn serve(what u32, off u32, p &u8, n u32) u32 {
	if !may(what) {
		refuse()
	}
	h := &g_bulk_ends[(what >> 8) - 1]
	mut t := unsafe { h.tx }
	mut r := unsafe { h.rx }
	return match unsafe { Op(what & 0xFF) } {
		.loan { u32(t.loan()) }
		.write { u32(t.write(off, p, n)) }
		.publish { u32(t.publish(n)) }
		.refused { t.refused() }
		.tx_rejected { t.rejected() }
		.take { if r.take() { 1 + r.len() } else { u32(0) } }
		.read { u32(r.read(off, p, n)) }
		.release { u32(r.release()) }
		.rx_rejected { r.rejected() }
	}
}
