module eth

// The PC's UDP seam on loopback: a multicast group is one more thing a node's socket receives
// (driver/eth/eth_udp.c), read through the same recv as what is sent to the node itself.
import os
import time

const base = 24000 + (os.getpid() % 2000) * 4 // below the ephemeral range, four ports a process
const group_a = [u8(239), 77, 0, 1]!
const group_b = [u8(239), 77, 0, 2]!

struct Heard {
	text string
	ip   [4]u8
	port u16
}

// drain reads what the socket has, waiting up to 200 ms for the first datagram
fn drain(s Socket) []Heard {
	mut out := []Heard{}
	mut buf := [64]u8{}
	for _ in 0 .. 100 {
		mut ip := [4]u8{}
		mut port := u16(0)
		n := s.recv(mut ip, &port, &buf[0], 64)
		if n >= 0 {
			out << Heard{buf[..n].bytestr(), ip, port}
		} else if out.len > 0 {
			break
		} else {
			time.sleep(2 * time.millisecond)
		}
	}
	return out
}

fn say(s Socket, ip [4]u8, port u16, text string) {
	assert s.send(ip, port, text.str, text.len), text
}

fn opened(ip string, port int) Socket {
	mut s := Socket{}
	assert s.open(ip, u16(port)), '${ip}:${port} did not open'
	return s
}

// @verifies REQ-NET-022
fn test_every_node_in_a_group_receives_what_is_sent_to_it() {
	mut tx := opened('127.0.0.1', base)
	mut one := opened('127.0.0.1', base + 1)
	mut two := opened('127.0.0.2', base + 2)
	mut out := opened('127.0.0.1', base + 3) // joined nothing
	defer {
		tx.close()
		one.close()
		two.close()
		out.close()
	}
	assert one.join(group_a, u16(base + 3))
	assert two.join(group_a, u16(base + 3))
	say(tx, group_a, u16(base + 3), 'mode')
	for s in [one, two] {
		h := drain(s)
		assert h.len == 1, h.str()
		assert h[0].text == 'mode'
		// the source is the sender's own endpoint, which the receive filter asks for
		assert h[0].ip == [u8(127), 0, 0, 1]! && int(h[0].port) == base
	}
	// a node that did not join hears nothing, though it is bound to the group's port
	assert drain(out).len == 0
	// ...and nor does the sender
	assert drain(tx).len == 0
}

fn test_a_node_reads_its_own_datagrams_and_its_groups_in_turn() {
	mut tx := opened('127.0.0.1', base)
	mut rx := opened('127.0.0.1', base + 1)
	defer {
		tx.close()
		rx.close()
	}
	// one group on the node's own port, one on another
	assert rx.join(group_a, u16(base + 1))
	assert rx.join(group_b, u16(base + 2))
	for i in 0 .. 3 {
		say(tx, [u8(127), 0, 0, 1]!, u16(base + 1), 'own${i}')
		say(tx, group_a, u16(base + 1), 'a${i}')
		say(tx, group_b, u16(base + 2), 'b${i}')
	}
	time.sleep(20 * time.millisecond)
	assert drain(rx).map(it.text) == ['own0', 'a0', 'b0', 'own1', 'a1', 'b1', 'own2', 'a2', 'b2']
	// group B is not heard on group A's port
	say(tx, group_b, u16(base + 1), 'wrong port')
	assert drain(rx).len == 0
}

fn test_seven_groups_and_no_more() {
	mut s := opened('127.0.0.1', base)
	for i in 0 .. 7 {
		assert s.join([u8(239), 77, 1, u8(i)]!, u16(base)), 'group ${i}'
	}
	assert !s.join([u8(239), 77, 1, 7]!, u16(base))
	s.close()
	// closed, its groups are gone with it, and the next socket starts with none
	mut again := opened('127.0.0.1', base)
	defer {
		again.close()
	}
	assert again.join([u8(239), 77, 1, 7]!, u16(base))
	assert !again.join([u8(10), 0, 0, 1]!, u16(base)), 'joined an address that is no group'
}
