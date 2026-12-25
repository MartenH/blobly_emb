module boot

// The boot -> app info cell (boards/common/bootcell.h), over host memory: what the application is
// told about the start it is running from. The cell's RAM outlives a reset, so each case is a
// sequence of resets over the same cell.

#flag -I @VMODROOT/boot/testdata
#flag -I @VMODROOT/boards/common
#include "bootcell.h"

fn C.bootcell_info_reset(programmed int)
fn C.bootcell_info_start()
fn C.bootcell_set_info(reason u32)
fn C.host_info() u32
fn C.host_info_garbage(magic u32, reason u32)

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
