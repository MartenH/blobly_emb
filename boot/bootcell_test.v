module boot

// The boot -> app info cell and the start cell (boards/common/bootcell.h), over host memory: what the
// application is told about the start it is running from, and how many starts in a row have failed. The
// cells' RAM outlives a reset, so each case is a sequence of resets over the same cells.

#flag -I @VMODROOT/boot/testdata
#flag -I @VMODROOT/boards/common
#include "bootcell.h"

fn C.bootcell_info_reset(programmed int)
fn C.bootcell_info_start()
fn C.bootcell_set_info(reason u32)
fn C.host_info() u32
fn C.host_info_garbage(magic u32, reason u32)
fn C.bootcell_start_clear()
fn C.bootcell_start_ended(crashed int, image u32) u32
fn C.bootcell_start_begins(image u32)
fn C.host_start_garbage(magic u32, word u32)

const info_magic = u32(0x46495442)
const normal = u32(0)
const programmed = u32(1)
const no_app = u32(2)

fn test_the_first_start_after_a_download_reads_programmed_and_the_next_normal() {
	C.host_info_garbage(0xDEADBEEF, 0x100)
	C.bootcell_info_start()
	assert C.host_info() == normal, 'a power-on: whatever the RAM holds without the magic is no word of a download'
	// a stay that programmed an image: the boot manager stays, resets, and starts the application
	C.bootcell_set_info(no_app)
	C.bootcell_info_reset(1)
	C.bootcell_info_start()
	assert C.host_info() == programmed
	// the application resets for its own reasons: the cell still reads programmed when boot runs
	C.bootcell_info_start()
	assert C.host_info() == normal, 'a later reset repeated the previous start\'s reason'
	C.bootcell_info_start()
	assert C.host_info() == normal
}

fn test_a_stay_that_programmed_nothing_starts_the_application_normally() {
	C.host_info_garbage(info_magic, programmed)
	C.bootcell_set_info(no_app)
	C.bootcell_info_reset(0)
	C.bootcell_info_start()
	assert C.host_info() == normal
}

fn test_a_stay_ended_by_a_plain_reset_says_nothing_of_a_download() {
	// a watchdog or the reset pin during the stay: no word was left
	C.bootcell_set_info(no_app)
	C.bootcell_info_start()
	assert C.host_info() == normal
}

const crash = 1
const other = 0 // a tester's reset, the reset pin, a power-up that spared the RAM
const image = u32(0x1234_5678) // the image in the slot, by its checksum

// starts_and_ends is a start of the application that a reset ended before it had run well: what the
// boot manager then reads
fn starts_and_ends(how int) u32 {
	C.bootcell_start_begins(image)
	return C.bootcell_start_ended(how, image)
}

fn power_on() {
	C.host_start_garbage(0xDEADBEEF, 0xFFFF_FFFF)
	assert C.bootcell_start_ended(crash, image) == 0, 'what a power-on leaves in the RAM is no count'
}

// @verifies REQ-BOOT-021
fn test_starts_that_a_crash_ended_are_counted_in_a_row() {
	power_on()
	for n in 1 .. 300 {
		want := u32(if n < 255 { n } else { 255 })
		assert starts_and_ends(crash) == want
	}
}

// @verifies REQ-BOOT-021
fn test_an_application_that_ran_well_starts_the_count_anew() {
	power_on()
	assert starts_and_ends(crash) == 1
	assert starts_and_ends(crash) == 2
	C.bootcell_start_begins(image)
	C.bootcell_start_clear() // the application, 10 s on
	assert C.bootcell_start_ended(crash, image) == 0, 'a crash after that is no failed start'
	assert starts_and_ends(crash) == 1
}

// @verifies REQ-BOOT-021
fn test_a_reset_that_no_crash_asked_for_counts_nothing_and_forgets_nothing() {
	power_on()
	assert starts_and_ends(crash) == 1
	assert starts_and_ends(crash) == 2
	assert starts_and_ends(other) == 0
	assert starts_and_ends(crash) == 3
}

// @verifies REQ-BOOT-021
// The boot manager stays; whatever ends its stay, a crash of its own among them, the application is tried once.
fn test_after_a_stay_the_application_has_one_try() {
	power_on()
	for _ in 0 .. 3 {
		starts_and_ends(crash)
	}
	for how in [other, crash] {
		assert C.bootcell_start_ended(how, image) == 0
		assert C.bootcell_start_ended(how, image) == 0
	}
	assert starts_and_ends(crash) == 4
}

// @verifies REQ-BOOT-021
fn test_after_a_download_no_start_has_failed() {
	power_on()
	for _ in 0 .. 3 {
		starts_and_ends(crash)
	}
	C.bootcell_info_reset(0)
	assert starts_and_ends(crash) == 4, 'the image is the one that failed'
	C.bootcell_info_reset(1)
	assert starts_and_ends(crash) == 1
}

// @verifies REQ-BOOT-021
// Another image that no download brought: `make flash`, or a reset pressed after a download's check.
fn test_another_image_has_failed_no_start() {
	power_on()
	for _ in 0 .. 3 {
		starts_and_ends(crash)
	}
	another := image + 1
	C.bootcell_start_begins(image)
	assert C.bootcell_start_ended(crash, another) == 0, 'the run that crashed was another image\'s'
	C.bootcell_start_begins(another)
	assert C.bootcell_start_ended(crash, another) == 1
	C.bootcell_start_begins(another)
	assert C.bootcell_start_ended(crash, 0) == 0, 'no valid image in the slot'
	assert starts_and_ends(crash) == 1
}
