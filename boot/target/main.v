module main

// The boot manager image (docs/bootloader.md) — ONE source for every board and every node. Bare
// metal, no kernel on the decision: decide, and either jump (happy path, from near-reset state —
// clocks and buses never touched) or stay and serve the UDS programming session (boot.Prog). Nothing
// here names a board or a node: the flash layout and the cells are the board's (bootmap.h), the
// bus, the ids and the keys the node's (gen/boot_gen.h, written by loom2v from its [boot] + [isotp]
// and [doip]), both read through boards/common/boot_glue.c. So a tester addresses the application
// and then its bootloader identically — same bus, same ids, same frame format; same DoIP entity.
// Where it serves: on a node with no DoIP the bus is the one transport and the stay path is a bare
// superloop (serve_notd_boot_doip.v); on a [doip] node the stay path enters ThreadX so the
// application's network seam serves DoIP beside the bus (serve_d_boot_doip.v, boards/common/boot_net.c).
// Built per node by boot/boot.mk (`make boot`), which a [boot] node's gen/loom_build.mk includes.
import boot
import boot.bufs
import comm.diag
import comm.isotp
import driver.can
import osal.vrt as _ // V's builtin hooks on target

fn C.board_clock_init()
fn C.boot_park_satellite()
fn C.board_can_clock_pins_init() // the FDCAN kernel clock + pin AF: blob_can_open does NOT mux pins
fn C.board_now_us() u64
fn C.boot_take_request(handoff &u32) u32
fn C.boot_failed_starts(image u32) u32
fn C.boot_start_begins(image u32)
fn C.boot_info_start()
fn C.boot_info_reset(programmed int)
fn C.boot_info_no_app()
fn C.boot_jump_app()
fn C.boot_slot_guard(on int) int
fn C.boot_sys_reset()
fn C.boot_app_base() u32
fn C.boot_app_size() u32
fn C.boot_erase_unit() u32
fn C.boot_rx_id() u32
fn C.boot_tx_id() u32
fn C.boot_ext() int
fn C.boot_can_idx() int
fn C.boot_can_fd() int
fn C.boot_bs() u8
fn C.boot_stmin() u8
fn C.boot_tx_dl() u8
fn C.boot_keys(image &u8, session &u8)
fn C.boot_buf() &u8
fn C.boot_buf_len() int
fn C.boot_max_message() int
fn C.boot_rng(out &u8, n int) int
fn C.bflash_erase(addr u32, size u32) int
fn C.bflash_program(addr u32, data &u8, len u32) int
fn C.bflash_read(addr u32, out &u8, len u32) int

// FlashOps wrappers (the ctx is unused on target — the flash is the flash)
fn fl_erase(_ voidptr, addr u32, size u32) bool {
	return C.bflash_erase(addr, size) != 0
}

fn fl_program(_ voidptr, addr u32, data &u8, len u32) bool {
	return C.bflash_program(addr, data, len) != 0
}

fn fl_read(_ voidptr, addr u32, out &u8, len u32) bool {
	return C.bflash_read(addr, out, len) != 0
}

fn now_us() u64 {
	return C.board_now_us()
}

fn rng_hook(out &u8, n int) bool {
	return C.boot_rng(out, n) != 0
}

// the message buffers: the node's maximum message length ([isotp] max_message, BOOT_MAX_MESSAGE)
// laid out by boot.bufs over the one block boot_glue.c provides, sized by the generator from the
// same layout (BOOT_BUF_LEN). Computed where used, never kept in a pointer global.
fn buffers() bufs.Layout {
	return bufs.layout(C.boot_max_message(), net_serves())
}

fn region(off int) &u8 {
	return unsafe { C.boot_buf() + off }
}

// module-sized state stays OUT of entry frames (stack-copy discipline)
__global (
	g_prog boot.Prog
	g_link isotp.Link
	// the decision's facts the serve loop needs: entered by request, over a valid app (held back, where
	// there was no request: its starts failed), and — for a handoff — the transport holding the session
	// it opens (boot.via_*; 0 = none)
	g_requested bool
	g_app_ok    bool
	g_handoff   u32
)

// entry is the image's entry point: crt0.S jumps to it by its exported C name (BOARD_ENTRY)
// after bss/data init. Not V's `fn main`, which V3 wraps in a hosted C main (VEXE env setup,
// _vinit); the image enters by a name it owns, never by V's mangling of `main`.
@[export: 'blob_entry']
fn entry() {
	app_base := C.boot_app_base()
	app_size := C.boot_app_size()
	// a dual-core part's satellite release is retracted FIRST, on every path: a reset between a
	// release and its take leaves it set, and neither the app's clock init nor this boot's may
	// run with the satellite free to start
	C.boot_park_satellite()
	// --- the boot decision, from near-reset state (REQ-BOOT-001/002/010/021) ---
	g_requested = C.boot_take_request(&g_handoff) != 0
	// slot-bounded: a bit-rotted/torn header can keep the valid mark while its length field
	// points past the app region — check_image_slot rejects that before crc32 walks off flash
	// memory-mapped flash, read under the board's guard: where a torn word faults a read, the
	// check still returns, and a read that failed makes its verdict no
	C.boot_slot_guard(1)
	checked := boot.check_image_slot(unsafe { &u8(app_base) }, app_size)
	g_app_ok = C.boot_slot_guard(0) != 0 && checked
	// which image it is, for the count of its failed starts: read only where the check found it whole
	image := if g_app_ok { boot.parse_header(unsafe { &u8(app_base) }).image_crc } else { u32(0) }
	if boot.decide(g_requested, g_app_ok, C.boot_failed_starts(image)) == .run_app {
		C.boot_start_begins(image)
		C.boot_info_start() // programmed, when the reset that led here followed a download; else normal
		C.boot_jump_app() // never returns; nothing was initialized
	}

	// --- stay: programming mode (REQ-BOOT-004: always reachable) ---
	C.boot_info_no_app()
	C.board_clock_init()
	C.board_can_clock_pins_init()
	g_prog.flash = boot.FlashOps{
		erase:   fl_erase
		program: fl_program
		read:    fl_read
	}
	// the buffers: a block smaller than the layout (a boot_gen.h older than this image) is never
	// written past — parked, but flashable over SWD
	max_message := C.boot_max_message()
	lay := buffers()
	if lay.total > C.boot_buf_len() || max_message < boot.min_message {
		for {}
	}
	// EXPLICIT init: field defaults are _vinit work — freestanding never runs it. The block length
	// the session advertises follows the node's maximum message (REQ-BOOT-020)
	g_prog.init(max_message) // default session
	// two trust anchors — image vs session, different custody (examples/keys/README.md); the
	// node's own, from its [boot]
	C.boot_keys(&g_prog.image_key[0], &g_prog.session_key[0])
	g_prog.rng = rng_hook // the 0x29 challenge source (the board's TRNG)
	// ISO-TP's timers (0 would wait forever on a lost FC), the flow control the node's [isotp]
	// grants and the frame length it answers with: its tx_dl, above 8 only on a CAN-FD bus, which
	// BOOT_CAN_FD opens the channel in (generation refuses the rest)
	boot.LinkCfg{
		bs:    C.boot_bs()
		stmin: C.boot_stmin()
		tx_dl: C.boot_tx_dl()
	}.configure(mut g_link)
	// the link reassembles into the request buffer and sends from the response buffer: the server
	// reads a request before the pass goes on and writes an answer only while the link is idle
	g_link.bind_rx(region(lay.req), max_message)
	g_link.bind_tx(region(lay.rsp), max_message)
	g_prog.app_base = app_base
	g_prog.app_size = app_size
	g_prog.erase_unit = C.boot_erase_unit() // a sector per step, a 0x78 between (Prog.step)
	// identification (REQ-BOOT-009): F180 = bootloader version, F181 = app state (0 none that is
	// valid, 1 valid, 2 valid and held back: its starts failed), F195 = the valid installed image's
	// sw_version at boot (0 when there is none) — the DID the application answers too
	bl := [u8(0x00), 0x03]!
	g_prog.add_did(0xF180, &bl[0], 2)
	state := [u8(if !g_app_ok { 0 } else if g_requested { 1 } else { 2 })]!
	g_prog.add_did(0xF181, &state[0], 1)
	// the header is read only where the check found the image whole: a torn one may not be readable
	ver := if g_app_ok { boot.parse_header(unsafe { &u8(app_base) }).sw_version } else { u32(0) } // a version that cannot run is no version
	vb := [u8(ver >> 24), u8(ver >> 16), u8(ver >> 8), u8(ver)]!
	g_prog.add_did(0xF195, &vb[0], 4)
	serve() // never returns: the serve loop, on its transports (the serve_*_boot_doip.v variant)
}

// serve_loop runs the programming session until a reset: on the node's diagnostic bus — opened as
// the application opens it, an FD bus in FD mode so the answers carry the application's frame
// format — and, on a [doip] node, over DoIP (net_pass). Its frame holds the channel for good: on a
// [doip] node it is the boot thread's.
fn serve_loop() {
	mut ch := can.Channel{}
	idx := C.boot_can_idx()
	ifname := if idx == 1 { '1' } else if idx == 2 { '2' } else { '0' } // the driver's one-digit index
	can_ok := ch.open(ifname, C.boot_can_fd() != 0)
	if !can_ok && !net_serves() {
		for {} // no transport, nothing to serve — parked, but flashable over SWD
	}
	// the node's [isotp] ids, and their format: 29-bit when the application's are (ext, or normal
	// fixed addressing), so a tester reaches the bootloader on the ids it used for the application
	rx_id := C.boot_rx_id()
	tx_id := C.boot_tx_id()
	ext := C.boot_ext() != 0
	lay := buffers()
	req := region(lay.req)
	rsp := region(lay.rsp)
	boot_t0 := C.board_now_us() // REQ-BOOT-014: the stay-window baseline
	if g_handoff != 0 {
		// the application answered 0x10 02 already: the tester holds a programming session, and
		// this server opens it rather than make it ask twice (the session survives the handoff),
		// held by the transport it was asked over
		g_prog.open_handed_off(boot_t0, u8(g_handoff))
	}
	for {
		now := C.board_now_us()
		net_pass(now, lay) // the network's reports and its request, if this node serves DoIP
		// the bus side is comm/diag's, the application's own: intake, the busy guard, the answer
		// pumped with a refusal aborting it, S3 held while an exchange is in flight
		mut due := false
		if can_ok {
			due = diag.serve_step(mut g_prog, mut g_link, rx_id, tx_id, ext, now, mut ch, req,
				rsp, now_us)
		} else {
			g_prog.tick(now)
			due = g_prog.reset_due()
		}
		// back to the application, if there is one. REQ-BOOT-014: a tester's request brought us here, and
		// it is silent. REQ-BOOT-021: the application's starts failed, and it is time for another, once no
		// exchange is under way
		back := g_app_ok && if g_requested {
			g_prog.idle_return_due(now, boot_t0)
		} else {
			g_prog.retry_due(now, boot_t0) && !diag.in_flight(&g_link)
		}
		if due || back {
			if can_ok {
				diag.wire_drain(mut ch, now_us) // REQ-BOOT-012: the answer on the wire, bounded
			}
			net_drain() // ... and out of TCP's transmit queue, bounded
			C.boot_info_reset(int(g_prog.programmed))
			C.boot_sys_reset() // no request pending -> the boot jumps to the app, if it is valid
		}
		// every pass yields: the serve loop is above the network threads, so skipping the rest while
		// a CAN exchange is in flight (a lost Consecutive Frame, a Flow Control that never comes)
		// would starve DoIP. A tick bounds CAN polling far inside ISO-TP's N_Cr / N_Bs.
		rest()
	}
}

// main is never called on target (crt0 enters at `entry`); V requires one in module main
fn main() {
	entry()
}
