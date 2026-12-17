/* STM32H735G-DK 64 MB octal NOR flash (Macronix MX25LM51245G) on OCTOSPI1, read memory-mapped at
 * NORFLASH_BASE. Its own chip on its own bus: erasing or programming it never stalls code running
 * from the internal flash.
 *
 * One owner: the three calls take no lock, so only one thread makes them. They block (an erase for
 * up to a second), and while an erase or a program runs the mapped window cannot be read: an access
 * there is a bus error. It stays closed if the part does not finish (an erase or a program past its
 * time limit): norflash_init resets the part and opens it again. An offset is from the start of the
 * part, not an address. */
#ifndef BOARD_NORFLASH_H
#define BOARD_NORFLASH_H
#include <stdint.h>

#define NORFLASH_BASE  0x90000000u
#define NORFLASH_SIZE  0x04000000u
#define NORFLASH_BLOCK 0x00010000u /* the erase unit, 64 KB */

extern uint32_t norflash_id; /* as norflash_init read it: 0xC2853A (manufacturer, type, density) */

/* norflash_init: reset the part, check its id, switch it to 8-line DTR and map it. Takes about
 * 0.1 s (the part's reset). Call after board_timebase_init and before the kernel starts: it changes
 * RCC registers the display thread's hyperram_init changes too. Returns 0, or -1: not usable. */
int norflash_init(void);

/* norflash_erase: erase the block at `off` (a multiple of NORFLASH_BLOCK) and check it reads 0xFF.
 * Returns 0 or -1. */
int norflash_erase(uint32_t off);

/* norflash_program: write `len` bytes from `src` into erased flash at `off`, and read them back.
 * `off` and `len` are even (the part takes two bytes a clock); `src` is not in this flash.
 * Returns 0 or -1. */
int norflash_program(uint32_t off, const uint8_t *src, uint32_t len);

#endif
