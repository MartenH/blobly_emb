module main

// e2e: a service (Digester) in the generated node, whole — its bus bridge and every partition on a
// thread of its own — with the test holding the other end of its CAN channel (a socket pair in place of
// vcan0, so it runs where no CAN driver does). Jobs far longer than the FB's period are asked for
// back to back: each is done once, and the FB's frames keep coming while they are.
// @verifies REQ-SVC-001 REQ-SVC-002 REQ-SVC-003
import driver.can
import app
import gen
import ports
import time

fn C.socketpair(domain i32, typ i32, proto i32, sv &i32) i32

const job_id = u32(0x100)
const progress_id = u32(0x110) // JobProgress

struct Progress {
	jobs   int
	digest int
	idle   int
	lost   int
	beat   int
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

fn ask(mut ch can.Channel, kib int) {
	mut f := can.Frame{
		id:  job_id
		len: 2
	}
	f.data[0] = u8(kib)
	f.data[1] = u8(kib >> 8)
	assert ch.send(f)
}

// next_progress is the next JobProgress frame, or a failure after 2 s without one
fn next_progress(mut ch can.Channel) Progress {
	deadline := time.sys_mono_now() + u64(2 * time.second)
	mut f := can.Frame{}
	for time.sys_mono_now() < deadline {
		if !ch.recv(mut f) {
			time.sleep(time.millisecond)
			continue
		}
		if f.id == progress_id {
			return Progress{int(f.data[0]) | int(f.data[1]) << 8, int(f.data[2]) | int(f.data[3]) << 8, f.data[4], f.data[5], int(f.data[6]) | int(f.data[7]) << 8}
		}
	}
	assert false, 'no JobProgress frame for 2 s: the FB stopped'
	return Progress{}
}

// jobs_reach reads JobProgress until `want` jobs are done, within `ms`
fn jobs_reach(mut ch can.Channel, want int, ms int) Progress {
	deadline := time.sys_mono_now() + u64(ms) * u64(time.millisecond)
	mut p := next_progress(mut ch)
	for p.jobs < want && time.sys_mono_now() < deadline {
		p = next_progress(mut ch)
	}
	return p
}

// digest_of is what one job answers: the service's own code, called as the platform calls it
fn digest_of(kib u16) int {
	mut s := app.Digester{}
	mut out := ports.DigesterOut{}
	mut inp := ports.DigesterIn{
		job_new: true
	}
	inp.job.kib = kib
	s.on_wake(inp, mut out)
	assert out.digest_state.jobs == 1
	return int(out.digest_state.digest)
}

fn test_a_service_works_while_the_fb_keeps_its_period() {
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_SEQPACKET | C.SOCK_NONBLOCK, 0, &sv[0]) == 0
	spawn gen.run(on_fd(sv[0]))
	mut ch := on_fd(sv[1])

	// with nothing to do it runs all the same, once per wait_ms (500)
	mut p := next_progress(mut ch)
	for p.idle < 3 {
		p = next_progress(mut ch)
	}
	assert p.jobs == 0

	// a job wakes it: ten short ones, each asked for when the last is done, take far less than ten
	// waits of 500 ms would
	t0 := time.sys_mono_now()
	for n in 1 .. 11 {
		ask(mut ch, 1)
		assert jobs_reach(mut ch, n, 2000).jobs == n
	}
	ms := (time.sys_mono_now() - t0) / u64(time.millisecond)
	assert ms < 2500, 'ten jobs took ${ms} ms: they waited for the timeout'

	// size a job to take some 200 ms on this machine, then ask for four at once
	probe := time.sys_mono_now()
	digest_of(4096)
	us := (time.sys_mono_now() - probe) / u64(time.microsecond)
	mut kib := int(u64(4096) * 200_000 / (us + 1))
	if kib > 65535 {
		kib = 65535
	}
	before := next_progress(mut ch)
	for _ in 0 .. 4 {
		ask(mut ch, kib)
	}
	// the FB's frames come while the first job runs: many of them before it is done
	mut frames := 0
	p = next_progress(mut ch)
	for p.jobs == 10 {
		frames++
		p = next_progress(mut ch)
	}
	assert frames >= 3, 'only ${frames} frames while a job ran'
	assert p.beat != before.beat
	idle := p.idle
	p = jobs_reach(mut ch, 14, 20_000)
	assert p.jobs == 14 && p.lost == 0, '${p}'
	assert p.digest == digest_of(u16(kib))
	// the wakes of the jobs that came while it worked are spent with them: no run without a job, until
	// wait_ms has passed
	for _ in 0 .. 5 {
		p = next_progress(mut ch)
	}
	assert p.idle == idle
}
