/* linux_board.h — the PC's board, forced into every translation unit of its images beside board.h
 * (board.mk), and what its images and the program that starts them agree on (chip.c). */
#ifndef BLOBLY_LINUX_BOARD_H
#define BLOBLY_LINUX_BOARD_H

#include <stdint.h>

/* the trace recorder's counter (boards/common/trace_hooks.c): nanoseconds, wrapping */
uint32_t board_clock_ns(void);
#define TRACE_CLOCK_READ() board_clock_ns()

/* What chip.c leaves open for an image, by number: the RAM the cores share, then their interrupt
 * lines (tx_linux.h), in one file; and the data flash. An image is started as `<image> <core>`. */
#define CHIP_FD_RAM   100
#define CHIP_FD_FLASH 101

/* an image's exit status that asks for a reset of the chip */
#define CHIP_RESET 77

#endif
