/* linux_board.h — the PC's board, forced into every translation unit of its images beside board.h
 * (board.mk), and what its images and the program that starts them agree on (chip.c). */
#ifndef BLOBLY_LINUX_BOARD_H
#define BLOBLY_LINUX_BOARD_H

#include <stdint.h>

/* the trace recorder's counter (boards/common/trace_hooks.c): nanoseconds, wrapping */
uint32_t board_clock_ns(void);
#define TRACE_CLOCK_READ() board_clock_ns()

/* NetX's random numbers (driver/eth/netx_up.c): Linux's, where a chip has a TRNG and an ID (diag_board.c) */
unsigned int board_random(void);
#define NET_RANDOM() board_random()

/* a core's interrupt lines (tx_linux.h); bus n is on IRQ_CAN + n */
#define IRQ_DOORBELL 0
#define IRQ_CAN      1
#define IRQ_ETH      4

/* a processor fault is recorded and resets the chip (crash_signal.c): from board.c, once the memory is there */
void crash_signals(int core);

/* What chip.c leaves open for an image, by number: the RAM the cores share, then their interrupt
 * lines (tx_linux.h) and the crash records, in one file; and the data flash. An image is started as `<image> <core>`. */
#define CHIP_FD_RAM   100
#define CHIP_FD_FLASH 101

/* The hardware watchdog, which chip.c is: behind the crash records, in their page. Core 0 starts and feeds it
 * (watchdog.c). */
#define CHIP_WATCHDOG_OFF 0x100u /* in the page at CRASH_ADDR */
struct chip_watchdog {
	volatile uint32_t fed;   /* moves at every feed */
	volatile uint32_t ms;    /* standing still for longer than this resets the chip; 0 = not started */
	volatile uint32_t reset; /* 1 = the last reset was its */
};

/* an image's exit status that asks for a reset of the chip */
#define CHIP_RESET 77

#endif
