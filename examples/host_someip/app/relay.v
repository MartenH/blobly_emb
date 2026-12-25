module app

import ports

// block_max is one buffer of either pool; an event carries 1,400 bytes of it.
pub const block_max = 1408

// ask: the first byte of a block that asks for as many blocks as its second byte says.
pub const ask = u8(0xA5)

// Relay: a service with the Ethernet thread at the other end of both its pools. It is run when a block
// has arrived and when a sent one's buffer comes back; it never waits.
pub struct Relay {
pub mut:
	todo  u32 // blocks asked for and not sent yet
	next  u8
	block [block_max]u8
}

pub fn (mut s Relay) on_wake(_ ports.RelayIn, mut _ ports.RelayOut, mut io ports.RelayPools) {
	for {
		for s.todo > 0 {
			if !io.blocks_out.loan() {
				return // run again when one has been sent
			}
			io.blocks_out.write(0, &s.next, 1)
			io.blocks_out.publish(1)
			s.next++
			s.todo--
		}
		// a buffer to answer in, before the block to answer is taken
		if !io.blocks_out.loan() || !io.blocks_in.take() {
			return
		}
		n := io.blocks_in.len()
		io.blocks_in.read(0, &s.block[0], n)
		io.blocks_in.release()
		if n == 2 && s.block[0] == ask {
			s.todo = s.block[1]
			s.next = 0
			continue // answered in the buffer already on loan
		}
		io.blocks_out.write(0, &s.block[0], n)
		io.blocks_out.publish(n)
	}
}
