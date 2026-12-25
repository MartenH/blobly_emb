module main

// e2e: a buffer pool between two services (Packer, Checker) in the generated node, whole — its bus
// bridge and every partition on a thread of its own — with the test holding the other end of its CAN
// channel (a socket pair in place of vcan0). Far more blocks are ordered than the pool has buffers,
// and each arrives once, whole and in order. Both services wait 5 s without data, so a wake that did not come would be seen as time.
// @verifies REQ-SVC-006 REQ-SVC-007
import driver.can
import gen
import time

fn C.socketpair(domain i32, typ i32, proto i32, sv &i32) i32

const order_id = u32(0x102)
const beat_id = u32(0x110) // JobProgress, which carries the Reporter's Beat
const progress_id = u32(0x112) // BlockProgress

struct Progress {
	sent  int
	good  int
	bad   int
	empty int
	beat  int
}

// on_fd is a channel over an already open socket (Channel.open makes one only for an interface)
fn on_fd(fd i32) can.Channel {
	mut ch := can.Channel{}
	unsafe {
		*(&int(&ch)) = int(fd) // sock, its first field
	}
	assert ch.tx_ready(), 'the channel does not send on the socket it was given'
	return ch
}

fn order(mut ch can.Channel, blocks int) {
	mut f := can.Frame{
		id:  order_id
		len: 2
	}
	f.data[0] = u8(blocks)
	f.data[1] = u8(blocks >> 8)
	assert ch.send(f)
}

// next_progress is the next BlockProgress frame, with the newest Beat before it, or a failure after
// 2 s without one
fn next_progress(mut ch can.Channel) Progress {
	deadline := time.sys_mono_now() + u64(2 * time.second)
	mut f := can.Frame{}
	mut beat := -1
	for time.sys_mono_now() < deadline {
		if !ch.recv(mut f) {
			time.sleep(time.millisecond)
			continue
		}
		if f.id == beat_id {
			beat = int(f.data[6]) | int(f.data[7]) << 8
		} else if f.id == progress_id && beat >= 0 {
			return Progress{int(f.data[0]) | int(f.data[1]) << 8, int(f.data[2]) | int(f.data[3]) << 8, f.data[4], f.data[5], beat}
		}
	}
	assert false, 'no BlockProgress frame for 2 s: the FB stopped'
	return Progress{}
}

// good_reaches reads BlockProgress until `want` blocks were checked, within `ms`
fn good_reaches(mut ch can.Channel, want int, ms int) Progress {
	deadline := time.sys_mono_now() + u64(ms) * u64(time.millisecond)
	mut p := next_progress(mut ch)
	for p.good + p.bad < want && time.sys_mono_now() < deadline {
		p = next_progress(mut ch)
	}
	return p
}

fn test_blocks_cross_whole_and_in_order() {
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_SEQPACKET | C.SOCK_NONBLOCK, 0, &sv[0]) == 0
	spawn gen.run(on_fd(sv[0]))
	mut ch := on_fd(sv[1])
	mut p := next_progress(mut ch)
	assert p.sent == 0 && p.good == 0

	// a published block runs the consumer: three, one order at a time
	for n in 1 .. 4 {
		order(mut ch, 1)
		p = good_reaches(mut ch, n, 2000)
		assert p.good == n && p.bad == 0, '${p}'
	}

	// 20000 through four buffers: the producer finds the pool empty and goes on when one is given back
	order(mut ch, 20_000)
	before := next_progress(mut ch)
	p = good_reaches(mut ch, 20_003, 60_000)
	assert p.good == 20_003 && p.bad == 0, '${p}'
	assert p.beat != before.beat
	// the FB's signals are the latest value of each, read together: the producer's may be a period older
	for p.sent != 20_003 {
		p = next_progress(mut ch)
	}
	assert p.empty > 0, 'the pool was never empty: the test proves nothing about the way back'
}
