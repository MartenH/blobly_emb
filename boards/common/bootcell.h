/* bootcell.h — the boot request, boot info and start cells as both sides of the handoff read and
 * write them (docs/bootloader.md, "The handoff, both directions"): the application asks for the
 * programming session (boot_handoff.c, a shell `boot` command), the boot manager takes the request
 * and leaves its reason for the app (the boot images' glue), and it counts the starts that failed.
 * The ADDRESSES and the app slot are the board's (bootmap.h); this is the one statement of what the
 * cells hold, so the two sides cannot drift.
 * The cells sit in RAM a system reset leaves alone (D3 SRAM4 on the STM32H7 boards, where a
 * power-on fills it with garbage; the end of SRAM_2 on the S32K358) — hence a magic each, and a
 * request consumed when read. */
#ifndef BLOBLY_BOOTCELL_H
#define BLOBLY_BOOTCELL_H

#include <stdint.h>
#include "bootmap.h"

/* why the application asked (the request cell's argument) */
#define BOOTCELL_REQ_SHELL 1u   /* a bench `boot` command: no tester session was promised */
#define BOOTCELL_REQ_HANDOFF 2u /* 0x10 02 answered 50 02 over the bus: the tester holds a programming session */
#define BOOTCELL_REQ_HANDOFF_NET 3u /* ... over DoIP: the session is the network tester's, who reconnects */

/* app -> boot: enter (and stay in) programming mode at the next reset */
static inline void bootcell_request(uint32_t why) {
	volatile uint32_t *c = (volatile uint32_t *)BOOTCELL_REQ_ADDR;
	c[1] = why; /* first: the magic that makes the pair valid lands last */
	c[0] = BOOTCELL_REQ_MAGIC;
	__asm__ volatile("dsb");
}

/* boot: the pending request's kind (0 = none) — consumed, so a later reset decides afresh. A kind
 * this header does not name is a request with no promise behind it. */
static inline uint32_t bootcell_take_request(void) {
	volatile uint32_t *c = (volatile uint32_t *)BOOTCELL_REQ_ADDR;
	if (c[0] != BOOTCELL_REQ_MAGIC) return 0;
	uint32_t why = c[1];
	c[0] = 0;
	return (why == BOOTCELL_REQ_HANDOFF || why == BOOTCELL_REQ_HANDOFF_NET) ? why : BOOTCELL_REQ_SHELL;
}

/* The start cell: how many starts of the application in a row have failed (docs/bootloader.md "An
 * application that cannot start"), with a mark while one is under way: from the jump until the
 * application has run well for a while (boot_handoff.c), or the boot manager stays. Three words: the
 * magic, the count with its mark, and the image that was started, by its header's checksum, since
 * another image can come by other ways than a download (`make flash`). */
#define BOOTCELL_START_MAGIC 0x54525453u /* 'STRT' */
#define BOOTCELL_START_COUNT 0xFFu       /* the count, which stops there */
#define BOOTCELL_START_UNDER_WAY 0x100u

/* app, once it has run well, and boot, after a download: no start has failed */
static inline void bootcell_start_clear(void) {
	*(volatile uint32_t *)BOOTCELL_START_ADDR = 0;
}

/* boot, once at every reset: how many starts in a row have failed, if one was under way and this reset
 * ended it with a crash or a hang (`crashed`); else 0, whatever the count is. The count of an image that
 * is not the one in the slot now (`image`) is forgotten. */
static inline uint32_t bootcell_start_ended(int crashed, uint32_t image) {
	volatile uint32_t *c = (volatile uint32_t *)BOOTCELL_START_ADDR;
	if (c[0] != BOOTCELL_START_MAGIC) return 0;
	if (c[2] != image) {
		c[0] = 0;
		return 0;
	}
	uint32_t n = c[1] & BOOTCELL_START_COUNT;
	int failed = crashed && (c[1] & BOOTCELL_START_UNDER_WAY) != 0u;
	if (failed && n < BOOTCELL_START_COUNT) n++;
	c[1] = n;
	return failed ? n : 0u;
}

/* boot, before the jump, after bootcell_start_ended: a start of `image` is under way */
static inline void bootcell_start_begins(uint32_t image) {
	volatile uint32_t *c = (volatile uint32_t *)BOOTCELL_START_ADDR;
	uint32_t n = c[0] == BOOTCELL_START_MAGIC ? c[1] & BOOTCELL_START_COUNT : 0u;
	c[2] = image;
	c[1] = n | BOOTCELL_START_UNDER_WAY;
	c[0] = BOOTCELL_START_MAGIC;
}

/* boot -> app: why the application is running (BOOT_REASON_*) */
static inline void bootcell_set_info(uint32_t reason) {
	volatile uint32_t *c = (volatile uint32_t *)BOOTCELL_INFO_ADDR;
	c[1] = reason;
	c[0] = BOOTCELL_INFO_MAGIC;
}

/* The application is started one reset AFTER a programming session, by a boot manager that knows
 * nothing of it — so the reset leaves word of a download in the info cell itself, in a value no
 * application is given: a BOOT_REASON_PROGRAMMED found by the start is the previous start's, which
 * a warm reset leaves in this RAM, and says nothing about this one. */
#define BOOTCELL_INFO_WAS_PROGRAMMED 0x100u

/* boot, before the reset that ends a stay: did this stay leave a newly checked image? */
static inline void bootcell_info_reset(int programmed) {
	if (programmed) bootcell_start_clear(); /* the failed starts were before the download, of the same software even */
	bootcell_set_info(programmed ? BOOTCELL_INFO_WAS_PROGRAMMED : BOOT_REASON_NORMAL);
#ifdef __arm__
	__asm__ volatile("dsb"); /* in the RAM before the reset, as bootcell_request's */
#endif
}

/* boot, before the jump: PROGRAMMED on the first start after a download, NORMAL on every other */
static inline void bootcell_info_start(void) {
	volatile uint32_t *c = (volatile uint32_t *)BOOTCELL_INFO_ADDR;
	int fresh = c[0] == BOOTCELL_INFO_MAGIC && c[1] == BOOTCELL_INFO_WAS_PROGRAMMED;
	bootcell_set_info(fresh ? BOOT_REASON_PROGRAMMED : BOOT_REASON_NORMAL);
}

#endif
