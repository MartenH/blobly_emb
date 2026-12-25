module main

// The FRDM-A-S32K358 CAN check image (S32K358 port, PR 2). PR 1's bring-up image, which it
// replaces: CM7_0, the lockstep pair, raised to 240 MHz by boards/s32k358frdm, blinks D16 every
// 500 ms off the STM_0 time base, and globals let a probe that attaches without halting
// (scripts/jlink.sh read) see that the image runs, has not restarted and that its time base keeps
// host time. Beside that, FlexCAN0 is open on J15 (driver/can/can_flexcan.c) and answers a tester
// on the bus, so what the driver promises (driver/can/can_port.h) can be asked of this silicon:
//
//   every data frame but the control frame comes back with id + 1, its width (11 or 29 bit) and its
//   payload kept, in the channel's format (a CAN-FD channel sends every frame as CAN-FD: can.v);
//   0x6F3, one byte counting, every 100 ms: the node is alive, and a frame is pending when the bus
//   is not;
//   0x6F0, the control frame (11-bit, byte 0 the command), answered on 0x6F1:
//     0x01 / 0x02  close and open again, classic / CAN-FD
//     0x03         the status
//     0x04 hi lo   read nothing for hi:lo ms (at most 5000), then the status: a burst sent meanwhile
//                  overflows the enhanced Rx FIFO, and rx_overruns says so (REQ-CAN-DRV-008)
//     0x05 n       n frames (1..32) on 0x6F2 as fast as tx_ready lets them go, then
//                  [0x05, sent, tx_idle just after the last send, tx_idle at the end, the µs from
//                  the last send until tx_idle (u32, big-endian)]: tx_idle is the wire, not the
//                  message buffer (can_port.h)
//     0x06 1 / 0   arm / disarm the stall close: armed, a frame pending for 50 ms (the bus shorted)
//                  closes the channel; it stays closed 5 s, opens again in its mode, disarms, and
//                  sends the status with flag 1. Nothing goes out in between, whatever the bus does
//                  meanwhile: a deliberate close is not undone by bus-off recovery (REQ-CAN-DRV-009)
//   the status: [command, mode (0 classic, 1 CAN-FD), rx_overruns (u16, big-endian, saturated),
//   busoff_recoveries (u16, the same), flags, g_can_fault]; flags bit 0 the stall close ran. An open
//   that fails sends nothing more (g_can_open 0, D16 turns red).
//
// Before that, once, FlexCAN1 and FlexCAN2 are asked too (loop_check). The board wires neither, so the
// Makefile has the driver run both in internal loopback, each hearing only itself: they are opened
// beside FlexCAN0, classic and then CAN-FD, send and receive a frame each, and say which interrupt
// line their Rx FIFO raises. g_can_loop and g_can_rx_irq hold the answers.
//
// D16 blinks green when board_clock_init() reached PLL PHI0 and FlexCAN0 is open, red otherwise
// (g_clock_fault, g_can_fault and g_can_open say which), so a cold boot with no probe attached
// still shows which. test/can_check.lua (blobly_net, run by test/can_bench.sh) is the tester.
//
// Entered as blob_entry() by boards/common/startup.c's Reset_Handler (BOARD_ENTRY), after reset.S's
// ECC init and the .data/.bss setup; V's _vinit() never runs, so no global here has a default
// (scripts/lint_vinit.sh holds the image to that).

#include "@VMODROOT/examples/s32k358_can/check.h"

import driver.can
import osal.vrt as _ // V's builtin hooks on target

fn C.board_clock_init()
fn C.board_timebase_init()
fn C.board_can_clock_pins_init()
fn C.board_now_us() u64
fn C.board_led_set(led i32, rgb i32)
fn C.check_clock_ok() i32
fn C.check_can_fault() u32
fn C.check_rx_lines(n i32) u32

// the value g_canary holds from the first instruction of blob_entry on: a connect that wrote this
// RAM, or an image that never got here, reads anything else
const canary = u32(0xB10B1E55)
const half_period_us = u64(500_000)
// board_led_set's arguments (boards/s32k358frdm/s32k358frdm.h): LED 0 is D16; rgb bit 0 red, bit 1 green
const led_d16 = i32(0)
const rgb_off = i32(0)
const rgb_red = i32(1)
const rgb_green = i32(2)

// the protocol's ids, all 11-bit
const ctl_id = u32(0x6F0)
const status_id = u32(0x6F1)
const burst_id = u32(0x6F2)
const beat_id = u32(0x6F3)

const op_classic = u8(0x01)
const op_fd = u8(0x02)
const op_status = u8(0x03)
const op_pause = u8(0x04)
const op_burst = u8(0x05)
const op_stall = u8(0x06)

const flag_stall_closed = u8(1)

const beat_period_us = u64(100_000)
const stall_us = u64(50_000)
const closed_us = u64(5_000_000)
const pause_max_ms = u32(5000)
const burst_max = u32(32)
// how long a reply or an echo waits for a free message buffer, and the burst for the wire to go
// idle: far past any frame's time at 500 kbit/s, short enough that a dead bus costs the loop little
const tx_wait_us = u64(10_000)
const idle_wait_us = u64(100_000)

// What a probe reads while the image runs. Exported under their own names, so jlink.sh read finds
// them as written; zeroed by Reset_Handler with .bss.
@[export: 'g_canary']
__global g_canary u32 // canary, written once at entry
@[export: 'g_blink']
__global g_blink u32 // D16 toggles since entry
@[export: 'g_uptime_us']
__global g_uptime_us u64 // board_now_us(), every pass of the loop
@[export: 'g_can_open']
__global g_can_open u32 // 1 while FlexCAN0 is open
@[export: 'g_can_fd']
__global g_can_fd u32 // 1 when it is open in CAN-FD mode
@[export: 'g_can_bad_open']
__global g_can_bad_open u32 // 1: opening an instance the driver does not serve was refused (REQ-CAN-DRV-005)
@[export: 'g_can_loop']
__global g_can_loop u32 // loop_check's steps that passed, a bit each: 0xFF when all did
@[export: 'g_can_rx_irq1']
__global g_can_rx_irq1 u32 // the interrupt lines FlexCAN1's Rx FIFO raised, a byte each (check.h)
@[export: 'g_can_rx_irq2']
__global g_can_rx_irq2 u32 // and FlexCAN2's
@[export: 'g_can_echoed']
__global g_can_echoed u32 // frames echoed
@[export: 'g_can_stall_closes']
__global g_can_stall_closes u32 // stall closes run

// entry is the image's entry point: startup.c calls it by its exported C name (BOARD_ENTRY). Not
// V's `fn main`, which V3 wraps in a hosted C main that runs _vinit.
@[export: 'blob_entry']
fn entry() {
	g_canary = canary
	C.board_clock_init() // the boot snapshot, then CM7_0 to 240 MHz, or FIRC on a fault
	C.board_timebase_init() // STM_0 from 0 -> board_now_us(), and g_core_khz measured
	C.board_can_clock_pins_init() // FlexCAN0's clock and gate, PTA6/PTA7, the TJA1043 to Normal

	// the driver serves FlexCAN0..2: any other name is refused, not opened
	mut bad := can.Channel{}
	if !bad.open('3', false) {
		g_can_bad_open = 1
	}
	mut ch := can.Channel{}
	reopen(mut ch, false)
	// with FlexCAN0 open, so that opening the other two is seen to leave it as it was: bench_test.sh
	// reads its registers, and test/can_check.lua talks to it, after this
	loop_check(false)
	loop_check(true)

	mut lit := false
	mut next_blink := C.board_now_us() + half_period_us
	mut next_beat := C.board_now_us() + beat_period_us
	mut beat := u8(0)
	mut pending_since := u64(0) // when a frame was first seen pending, 0 while none is
	mut armed := false
	mut rx := can.Frame{}
	for {
		now := C.board_now_us()
		g_uptime_us = now
		if now >= next_blink {
			lit = !lit
			C.board_led_set(led_d16, if lit { on_colour() } else { rgb_off })
			g_blink++
			next_blink = next_edge(next_blink, now, half_period_us)
		}
		if g_can_open == 0 {
			continue
		}
		// whichever path sent it (the heartbeat, an echo, a reply), a frame pending starts the clock
		if ch.tx_idle() {
			pending_since = 0
		} else if pending_since == 0 {
			pending_since = now
		}
		if now >= next_beat {
			if ch.tx_ready() {
				mut f := can.Frame{
					id:  beat_id
					len: 1
				}
				f.data[0] = beat
				if ch.send(f) {
					beat++
				}
			}
			next_beat = next_edge(next_beat, now, beat_period_us)
		}
		if armed && pending_since != 0 && now - pending_since > stall_us {
			stall_close(mut ch)
			armed = false
			pending_since = 0
			continue
		}
		for ch.recv(mut rx) {
			if rx.ext || rx.id != ctl_id {
				echo(mut ch, rx)
				continue
			}
			op := arg(rx, 0)
			match op {
				op_classic, op_fd {
					reopen(mut ch, op == op_fd)
					armed = false
					pending_since = 0
					if g_can_open != 0 {
						status(mut ch, op, 0)
					}
				}
				op_status {
					status(mut ch, op, 0)
				}
				op_pause {
					mut ms := (u32(arg(rx, 1)) << 8) | u32(arg(rx, 2))
					if ms > pause_max_ms {
						ms = pause_max_ms
					}
					end := C.board_now_us() + u64(ms) * 1000
					for C.board_now_us() < end {}
					status(mut ch, op, 0)
					pending_since = 0 // the loop did not watch the wire: the next pass starts afresh
				}
				op_burst {
					burst(mut ch, arg(rx, 1))
					pending_since = 0
				}
				op_stall {
					armed = arg(rx, 1) != 0
					status(mut ch, op, 0)
					pending_since = 0 // armed, the 50 ms count from the next pass, not from before
				}
				else {}
			}
			if g_can_open == 0 {
				break
			}
		}
	}
}

// next_edge: the next edge on a period's grid; past a stall (a halted core) the grid starts again
// rather than firing once for every edge missed
fn next_edge(prev u64, now u64, period u64) u64 {
	mut next := prev + period
	if next <= now {
		next = now + period
	}
	return next
}

// arg: byte i of a received frame, 0 past its length (a short command reads its arguments as 0)
fn arg(f can.Frame, i int) u8 {
	return if i < int(f.len) { f.data[i] } else { u8(0) }
}

// on_colour: D16's lit colour, green while the clock reached PLL PHI0 and FlexCAN0 is open
fn on_colour() i32 {
	return if C.check_clock_ok() != 0 && g_can_open != 0 { rgb_green } else { rgb_red }
}

// reopen closes FlexCAN0 when it is open and opens it in the mode asked
fn reopen(mut ch can.Channel, fd bool) {
	if g_can_open != 0 {
		ch.close()
	}
	g_can_open = if ch.open('0', fd) { u32(1) } else { u32(0) }
	g_can_fd = if g_can_open != 0 && fd { u32(1) } else { u32(0) }
}

// loop_check opens FlexCAN1 and FlexCAN2 together, each in internal loopback, sends a frame of its
// own on each and asks that each receives that frame and no other. In g_can_loop, from bit 0 classic
// and from bit 4 CAN-FD: FlexCAN1 opened, FlexCAN2 opened, FlexCAN1 received, FlexCAN2 received.
fn loop_check(fd bool) {
	base := if fd { u32(1) << 4 } else { u32(1) }
	mut one := can.Channel{}
	mut two := can.Channel{}
	open1 := one.open('1', fd)
	open2 := two.open('2', fd)
	if open1 {
		g_can_loop |= base
	}
	if open2 {
		g_can_loop |= base << 1
	}
	if open1 && open2 {
		f1 := loop_frame(1, fd)
		f2 := loop_frame(2, fd)
		sent1 := one.send(f1)
		sent2 := two.send(f2)
		if !fd {
			g_can_rx_irq1 = C.check_rx_lines(1)
			g_can_rx_irq2 = C.check_rx_lines(2)
		}
		if sent1 && only(mut one, f1) {
			g_can_loop |= base << 2
		}
		if sent2 && only(mut two, f2) {
			g_can_loop |= base << 3
		}
	}
	if open1 {
		one.close()
	}
	if open2 {
		two.close()
	}
}

// loop_frame: controller n's frame, unlike the other's in id and in every byte: 11-bit with 8 bytes
// on a classic channel, 29-bit with 64 on a CAN-FD one
fn loop_frame(n u8, fd bool) can.Frame {
	mut f := can.Frame{
		id:  if fd { u32(0x1234_5670) + u32(n) } else { u32(0x120) + u32(n) }
		len: if fd { u8(64) } else { u8(8) }
		ext: fd
	}
	for i in 0 .. int(f.len) {
		f.data[i] = (n << 6) | u8(i)
	}
	return f
}

// only: ch receives `want` within tx_wait_us, and nothing else once its wire is idle
fn only(mut ch can.Channel, want can.Frame) bool {
	mut got := can.Frame{}
	end := C.board_now_us() + tx_wait_us
	for !ch.recv(mut got) {
		if C.board_now_us() >= end {
			return false
		}
	}
	if got.id != want.id || got.ext != want.ext || got.len != want.len {
		return false
	}
	for i in 0 .. int(want.len) {
		if got.data[i] != want.data[i] {
			return false
		}
	}
	for !ch.tx_idle() {
		if C.board_now_us() >= end {
			return false
		}
	}
	return !ch.recv(mut got)
}

// send_within sends f once a message buffer is free, or gives up after tx_wait_us
fn send_within(mut ch can.Channel, f can.Frame) bool {
	end := C.board_now_us() + tx_wait_us
	for !ch.tx_ready() {
		if C.board_now_us() >= end {
			return false
		}
	}
	return ch.send(f)
}

// echo sends f back with id + 1, its width, length and payload kept
fn echo(mut ch can.Channel, f can.Frame) {
	mut out := can.Frame{
		id:  (f.id + 1) & (if f.ext { u32(0x1FFF_FFFF) } else { u32(0x7FF) })
		len: f.len
		ext: f.ext
	}
	for i in 0 .. int(f.len) {
		out.data[i] = f.data[i]
	}
	if send_within(mut ch, out) {
		g_can_echoed++
	}
}

// put_u16 writes v, saturated at 0xFFFF, big-endian at data[i]
fn put_u16(mut f can.Frame, i int, v u32) {
	s := if v > 0xFFFF { u32(0xFFFF) } else { v }
	f.data[i] = u8(s >> 8)
	f.data[i + 1] = u8(s)
}

// status answers a command on 0x6F1: its byte, the mode, the driver's two counters, flags and the
// board's CAN fault
fn status(mut ch can.Channel, op u8, flags u8) {
	mut f := can.Frame{
		id:  status_id
		len: 8
	}
	f.data[0] = op
	f.data[1] = u8(g_can_fd)
	put_u16(mut f, 2, ch.rx_overruns())
	put_u16(mut f, 4, ch.busoff_recoveries())
	f.data[6] = flags
	f.data[7] = u8(C.check_can_fault())
	send_within(mut ch, f)
}

// burst sends n frames on 0x6F2 as fast as tx_ready lets them go, then times how long the last one
// takes to leave the controller, by tx_idle
fn burst(mut ch can.Channel, n_asked u8) {
	mut n := u32(n_asked)
	if n == 0 {
		n = 1
	}
	if n > burst_max {
		n = burst_max
	}
	mut sent := u32(0)
	mut last := u64(0)
	mut idle_after_last := false
	for i in 0 .. n {
		mut f := can.Frame{
			id:  burst_id
			len: 8
		}
		f.data[0] = u8(i)
		if !send_within(mut ch, f) {
			break
		}
		// asked at once, before anything else: the frame cannot have left the controller yet
		idle_after_last = ch.tx_idle()
		last = C.board_now_us()
		sent++
	}
	mut idle_now := ch.tx_idle()
	mut took := u32(0)
	// nothing sent, nothing to time: took stays 0
	if sent != 0 {
		for !idle_now && C.board_now_us() - last < idle_wait_us {
			idle_now = ch.tx_idle()
		}
		took = u32(C.board_now_us() - last)
	}
	mut f := can.Frame{
		id:  status_id
		len: 8
	}
	f.data[0] = op_burst
	f.data[1] = u8(sent)
	f.data[2] = if idle_after_last { u8(1) } else { u8(0) }
	f.data[3] = if idle_now { u8(1) } else { u8(0) }
	f.data[4] = u8(took >> 24)
	f.data[5] = u8(took >> 16)
	f.data[6] = u8(took >> 8)
	f.data[7] = u8(took)
	send_within(mut ch, f)
}

// stall_close closes the channel on a frame left pending, keeps it closed, opens it again in its
// mode and says so
fn stall_close(mut ch can.Channel) {
	fd := g_can_fd != 0
	ch.close()
	g_can_open = 0
	g_can_stall_closes++
	end := C.board_now_us() + closed_us
	for C.board_now_us() < end {
		g_uptime_us = C.board_now_us()
	}
	reopen(mut ch, fd)
	if g_can_open != 0 {
		status(mut ch, op_stall, flag_stall_closed)
	}
}

// main is never called on target (startup.c enters at `entry`); V requires one in module main
fn main() {
	entry()
}
