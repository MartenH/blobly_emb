module main

// e2e: queued signals (Dispatcher, Worker) in the generated node, whole — its bus bridge and every
// partition on a thread of its own — with the test holding the other end of its CAN channel (a socket
// pair in place of vcan0, so it runs where no CAN driver does). Commands arrive back to back, far
// closer together than any period, and each must run its handler once, with every event it sends
// reaching the other core once, in order.
// @verifies REQ-EVQ-001 REQ-EVQ-002 REQ-EVQ-004 REQ-EVQ-006
import driver.can
import gen
import time

fn C.socketpair(domain i32, typ i32, proto i32, sv &i32) i32

const command_id = u32(0x101)
const progress_id = u32(0x111) // StepProgress

struct Progress {
	done         int
	lost         int
	out_of_order int
}

struct Tester {
mut:
	ch   can.Channel
	last Progress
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

fn (mut t Tester) command(steps int) {
	mut f := can.Frame{
		id:  command_id
		len: 2
	}
	f.data[0] = u8(steps)
	f.data[1] = u8(steps >> 8)
	assert t.ch.send(f)
}

// settled reads StepProgress until `want` steps are accounted for, done or lost, and then for a while
// longer: one too many would show there
fn (mut t Tester) settled(want int) Progress {
	mut deadline := time.sys_mono_now() + u64(5 * time.second)
	mut reached := false
	mut f := can.Frame{}
	for time.sys_mono_now() < deadline {
		if !t.ch.recv(mut f) {
			time.sleep(time.millisecond)
			continue
		}
		if f.id != progress_id {
			continue
		}
		t.last = Progress{int(f.data[0]) | int(f.data[1]) << 8, f.data[2], f.data[3]}
		if !reached && t.last.done + t.last.lost >= want {
			reached = true
			deadline = time.sys_mono_now() + u64(200 * time.millisecond)
		}
	}
	return t.last
}

fn test_every_event_runs_its_handler_once() {
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_SEQPACKET | C.SOCK_NONBLOCK, 0, &sv[0]) == 0
	spawn gen.run(on_fd(sv[0]))
	mut t := Tester{
		ch: on_fd(sv[1])
	}

	// 16 commands in one burst: all are waiting when the bridge first looks, one run each
	for _ in 0 .. 16 {
		t.command(1)
	}
	assert t.settled(16) == Progress{16, 0, 0}

	// a run that sends more events than the queue holds: 32 arrive, in order, and 8 are counted
	t.command(40)
	assert t.settled(16 + 32) == Progress{16 + 32, 0, 0}
	// a loss is reported with the first event after it
	t.command(1)
	assert t.settled(16 + 33 + 8) == Progress{16 + 33, 8, 0}

	// a long run, paced so nothing is lost
	for _ in 0 .. 50 {
		t.command(5)
		time.sleep(12 * time.millisecond)
	}
	assert t.settled(16 + 33 + 8 + 250) == Progress{16 + 33 + 250, 8, 0}
}
