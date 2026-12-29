module ecu

// The run before ended in a crash, or the watchdog ended it (docs/watchdog.md): what boards/common/crash.c
// recorded, as this start reports it (docs/lifecycle.md "A crash"). A node's DTC says that it happened ([[fault]] on = "crash"), and
// its [[did]] with crash = true says where: the record's words, laid out as the bytes a tester
// reads.

// the words of a record, boards/common/crash.h's enum (pinned to it by tools/crash)
pub const crash_words = 16
pub const crash_w_count = 1
pub const crash_w_exception = 2
pub const crash_w_vector = 3
pub const crash_w_thread = 4
pub const crash_w_handler = 5
pub const crash_w_pc = 6
pub const crash_w_lr = 7
pub const crash_w_address = 10
pub const crash_w_cfsr = 11
pub const crash_w_hfsr = 12

pub const crash_no_handler = u32(0xFFFF)
// crash_w_exception where no processor fault ended the run
pub const crash_hung = u32(8) // the watchdog: a thread made no pass for longer than it may
pub const crash_watchdog = u32(9) // the hardware watchdog: not even the kernel tick ran
pub const crash_silent = u32(10) // the second core showed the main core no sign of life
pub const crash_refused = u32(13) // the chip refused an access

// crash_did_len: the bytes of a [[did]] crash = true:
//
//	 0  the core that crashed
//	 1  every core that left a record, one bit each: bit 0 = core 0. Zero = no crash
//	 2  the thread, its id in gen/trace-manifest.csv: 0 = in an interrupt or before the kernel ran,
//	    0xFF = a thread the manifest gives no id
//	 3  crashes in a row that no start had reported, this one included
//	 4  the handler, its id in the manifest (2 bytes): 0xFFFF = none was running
//	 6  what ended it: 3 = HardFault, 2 = NMI, 16 and up = an interrupt nobody handles, 13 = the chip
//	    refused an access of one of its bus masters (docs/memory-protection.md "Outside the cores"),
//	    8 = a thread was late, 9 = the hardware watchdog was not fed, 10 = the core stopped altogether,
//	    as the other core found (docs/watchdog.md)
//	 7  the interrupt it happened in: its vector number, 0 = none
//	 8  the instruction's address
//	12  the link register: where the function it was in returns to
//	16  the address it tried to reach, 0 = the processor does not know it
//	20  CFSR, the processor's reason
//	24  HFSR; where the chip refused an access, which: bits 3..0 whose (0 or 1 that core's, 2 a DMA
//	    controller's or another master's, 3 the security core's), bit 11 set for a write, the rest the
//	    chip's own; where a thread was late, which: bit n - 1 set for thread n of the manifest
//
// Where the chip refused an access, 8, 12 and 20 are zero if no core took a fault for it: a DMA
// controller has no program to name.
// Where a thread was late, 2, 4 and 8 are what ran when it was found: the late thread where it loops,
// and nothing (2 and 8 zero) where it waits for what never comes. The hardware watchdog says what ran on
// a chip that interrupts before it resets (the S32K358), else 2 and 8 are zero, as they are for a core
// that stopped altogether.
//
// each number big-endian, and every byte zero when this start did not follow a crash.
pub const crash_did_len = 28

// Crash is the record this start reports.
pub struct Crash {
pub mut:
	w       [crash_words]u32 // the record of `core`
	core    int
	cores   u32 // bit n: core n left a record; 0 = no crash
	handler u32 // the handler's id in the manifest, or crash_no_handler
}

// left: `core` left a record, and w holds it.
pub fn (mut c Crash) left(core int) {
	c.core = core
	c.cores |= u32(1) << u32(core)
}

// happened: the run before ended in a crash.
pub fn (c &Crash) happened() bool {
	return c.cores != 0
}

// did is byte i of the data identifier.
pub fn (c &Crash) did(i int) u8 {
	if !c.happened() {
		return 0
	}
	word := match i / 4 {
		0 { u32(c.core) << 24 | (c.cores & 0xFF) << 16 | (c.w[crash_w_thread] & 0xFF) << 8 | (c.w[crash_w_count] & 0xFF) }
		1 { (c.handler & 0xFFFF) << 16 | (c.w[crash_w_exception] & 0xFF) << 8 | (c.w[crash_w_vector] & 0xFF) }
		2 { c.w[crash_w_pc] }
		3 { c.w[crash_w_lr] }
		4 { c.w[crash_w_address] }
		5 { c.w[crash_w_cfsr] }
		6 { c.w[crash_w_hfsr] }
		else { u32(0) }
	}
	return u8(word >> u32(24 - 8 * (i % 4)))
}
