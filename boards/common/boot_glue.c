/* boot_glue.c — the C half of the boot manager image (boot/target/main.v), the same for every board
 * and node: what the V program asks is answered from the board's bootmap.h (flash layout, cells,
 * through bootcell.h) and the node's gen/boot_gen.h (bus, ids, flow control, keys — written by
 * loom2v from [boot] + [isotp]). The jump runs from NEAR-RESET state by design
 * (docs/bootloader.md): nothing is enabled when the happy path takes it, so nothing is deinit'd.
 * The 0x29 challenge comes from the board's TRNG through diag_board.c's seam — the one RNG driver
 * the application's 0x27 uses too (health-test threshold, seed-error recovery). */
#include <stdint.h>
#include "bootcell.h"
#include "boot_gen.h"
#include "crash.h"
#include "watch.h"

int diag_sa_init(void);
int diag_sa_seed(uint8_t *out, int n);

/* the pending request (0 = none) and, for a handoff, the transport that holds its session: 1 the bus,
 * 2 the network (boot.via_bus / via_net); 0 for a request no session was promised to */
uint32_t boot_take_request(uint32_t *handoff) {
	uint32_t why = bootcell_take_request();
	*handoff = why == BOOTCELL_REQ_HANDOFF ? 1u : why == BOOTCELL_REQ_HANDOFF_NET ? 2u : 0u;
	return why != 0;
}

/* the boot info cell's reasons (bootcell.h), named here so the V side holds no copy */
void boot_info_start(void) { bootcell_info_start(); }
void boot_info_reset(int programmed) { bootcell_info_reset(programmed); }
void boot_info_no_app(void) { bootcell_set_info(BOOT_REASON_NO_APP); }

/* boot_failed_starts: how many starts in a row have failed, the last one among them; 0 where that one did not.
 * Asked once, before the decision, with the checksum of the image in the slot. A hardware watchdog that gives
 * no warning leaves no record of the run it ended: it is written here, for the application to find like any
 * other. */
uint32_t boot_failed_starts(uint32_t image) {
	if (board_watchdog_reset()) crash_watchdog();
	return bootcell_start_ended(crash_ended_the_run(), image);
}
void boot_start_begins(uint32_t image) { bootcell_start_begins(image); }

uint32_t boot_app_base(void) { return APP_BASE; }
uint32_t boot_app_size(void) { return APP_SIZE; }
uint32_t boot_erase_unit(void) { return FLASH_SECTOR; }
uint32_t boot_rx_id(void) { return BOOT_RX_ID; }
uint32_t boot_tx_id(void) { return BOOT_TX_ID; }
int boot_ext(void) { return BOOT_EXT; } /* BOOT_RX_ID / BOOT_TX_ID are 29-bit identifiers */
int boot_can_idx(void) { return BOOT_CAN_IDX; }
int boot_can_fd(void) { return BOOT_CAN_FD; }
uint8_t boot_bs(void) { return BOOT_BS; }
uint8_t boot_stmin(void) { return BOOT_STMIN; }
uint8_t boot_tx_dl(void) { return BOOT_TX_DL; }

/* the message buffers: one block, sized by the generator from the node's maximum message length
 * (BOOT_MAX_MESSAGE, its [isotp] max_message) through boot.bufs' layout, which the V side carves
 * it by too — and refuses to run on when this block is smaller than its layout */
static uint8_t g_boot_buf[BOOT_BUF_LEN] __attribute__((aligned(4)));

uint8_t *boot_buf(void) { return g_boot_buf; }
int boot_buf_len(void) { return (int)BOOT_BUF_LEN; }
int boot_max_message(void) { return (int)BOOT_MAX_MESSAGE; }

static const uint8_t g_image_key[32] = BOOT_IMAGE_KEY;
static const uint8_t g_session_key[32] = BOOT_SESSION_KEY;

void boot_keys(uint8_t *image, uint8_t *session) {
	for (int i = 0; i < 32; i++) {
		image[i] = g_image_key[i];
		session[i] = g_session_key[i];
	}
}

int boot_rng(uint8_t *out, int n) {
	return diag_sa_init() && diag_sa_seed(out, n);
}

/* boot_park_satellite: on a dual-core part (the board has an xcore.h), retract the satellite's
 * clock release before the boot touches the clocks — SRAM4 survives the reset that brought us here,
 * and a release left in it would start the CM4's kernel under clocks about to change. The CM7
 * application releases it again once it has set them. It also retracts the owner-written window's
 * ack, so a satellite running beside a boot manager reads its owner signals as never-fresh rather
 * than a previous owner boot's values. A single-core board has nothing to park. */
#if __has_include("xcore.h")
#include "xcore.h"
void boot_park_satellite(void) {
	xcore_clk_retract();
	*(volatile uint32_t *)XCORE_OW_ACK_ADDR = 0u;
	__asm__ volatile("dsb");
}
#else
void boot_park_satellite(void) {}
#endif

/* boot_slot_guard: the boot manager's memory-mapped reads of the slot lie between a call with 1
 * and a call with 0, which returns 1 when what was read can be trusted. Nothing to do where a
 * torn flash word reads as data (the STM32H7 boards: the image's CRC then fails). A board whose
 * flash ends such a read in a fault has its own (boards/s32k358frdm/flash_c40.c). */
__attribute__((weak)) int boot_slot_guard(int on) {
	(void)on;
	return 1;
}

/* boot_jump_app: VTOR -> the app's vector table, MSP from its word 0, jump to its reset vector. */
void boot_jump_app(void) {
	volatile uint32_t *vt = (volatile uint32_t *)APP_VECTORS;
	*(volatile uint32_t *)0xE000ED08u = APP_VECTORS; /* SCB->VTOR */
	__asm__ volatile("dsb; isb");
	__asm__ volatile("msr msp, %0" : : "r"(vt[0]));
	((void (*)(void))vt[1])();
	for (;;) {
	}
}

/* boot_sys_reset: the system reset the application's 0x11 uses (sys_reset.c) */
void boot_sys_reset(void) {
	diag_sys_reset();
}
