module app

import ports

// block_len is one block, and one buffer of the pool.
pub const block_len = 1024

// Packer (PACK): a service that fills blocks. It is run when an Order arrives, and again when a buffer
// comes back after the pool was empty.
pub struct Packer {
pub mut:
	todo  u32 // blocks ordered and not sent yet
	sent  u16
	block [block_len]u8
}

pub fn (mut s Packer) on_wake(inp ports.PackerIn, mut out ports.PackerOut, mut io ports.PackerPools) {
	if inp.order_new {
		s.todo += inp.order.blocks
	}
	// returns with work left when every buffer is in use: it never waits
	for s.todo > 0 && io.log.loan() {
		s.fill()
		io.log.write(0, &s.block[0], block_len)
		io.log.publish(block_len)
		s.sent++
		s.todo--
	}
	out.pack_state.sent = s.sent
	out.pack_state.refused = u16(io.log.refused())
}

// fill makes the next block: its number, then bytes that follow from it
fn (mut s Packer) fill() {
	s.block[0] = u8(s.sent)
	s.block[1] = u8(s.sent >> 8)
	for i in 2 .. block_len {
		s.block[i] = u8(u32(s.sent) * 7 + u32(i))
	}
}
