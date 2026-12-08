#ifndef BLOBLY_H735_APP_BOARD_H
#define BLOBLY_H735_APP_BOARD_H

/* each board.mk force-includes this into every translation unit, assembly too: hence the
 * guard: the declarations are C. */
#ifndef __ASSEMBLER__

#include <stdint.h>

/* Raise the core to its full clock: PLL1 after Direct-SMPS -> VOS0 on the STM32H7 boards, PLL PHI0
 * at 240 MHz on the S32K358. Call first. */
void board_clock_init(void);

/* Start the board's time base (the DWT cycle counter on the STM32 boards, STM_0 on the S32K358);
 * board_now_us() reads it. Call after the clock init. */
void board_timebase_init(void);

/* Monotonic microseconds since board_timebase_init(). */
uint64_t board_now_us(void);

/* FDCAN1 bring-up: HSE kernel clock + APB clock + PH13/PH14 AF9. */
void board_can_clock_pins_init(void);

/* Platform pin-ownership table (docs/io.md "pins are exclusive"): 1 if the board
 * already owns PA..PK[port]/pin (CAN, SWD/SWO, ETH PHY, ...) — an io point on such
 * a pad is rejected at cfg. Weak default (io_stm32.c) reserves nothing; each
 * board.c overrides with its real table — only the board knows its silicon. */
int board_io_pin_reserved(int port, int pin);

/* No thread-local storage on target: a bare-metal image has no thread pointer for
 * __aeabi_read_tp to return. V3 declares its builtin panic state _Thread_local, and on a
 * target that never unwinds a panic (bare_panic stops the image, osal/vrt) the state is one
 * ordinary global. */
#define _Thread_local

#endif /* __ASSEMBLER__ */

#endif
