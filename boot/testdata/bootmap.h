/* A host stand-in for a board's bootmap.h: the handshake cells in the test's own memory, so
 * boards/common/bootcell.h runs as it is (boot/bootcell_test.v). */
#ifndef HOST_BOOTMAP_H
#define HOST_BOOTMAP_H

#include <stdint.h>

static uint32_t host_req_cell[2];
static uint32_t host_info_cell[2];
static uint32_t host_start_cell[3];

#define BOOTCELL_REQ_ADDR ((uintptr_t)host_req_cell)
#define BOOTCELL_REQ_MAGIC 0x544F4F42u
#define BOOTCELL_INFO_ADDR ((uintptr_t)host_info_cell)
#define BOOTCELL_INFO_MAGIC 0x46495442u
#define BOOTCELL_START_ADDR ((uintptr_t)host_start_cell)

#define BOOT_REASON_NORMAL 0u
#define BOOT_REASON_PROGRAMMED 1u
#define BOOT_REASON_NO_APP 2u

/* the info cell as the application finds it: its reason, or 0xFFFFFFFF without the magic */
static inline uint32_t host_info(void) {
	return host_info_cell[0] == BOOTCELL_INFO_MAGIC ? host_info_cell[1] : 0xFFFFFFFFu;
}

/* what a power-on leaves in the RAM */
static inline void host_info_garbage(uint32_t magic, uint32_t reason) {
	host_info_cell[0] = magic;
	host_info_cell[1] = reason;
}

static inline void host_start_garbage(uint32_t magic, uint32_t word) {
	host_start_cell[0] = magic;
	host_start_cell[1] = word;
	host_start_cell[2] = word;
}

#endif
