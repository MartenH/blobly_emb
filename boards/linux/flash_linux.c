/* flash_linux.c — the PC's data flash: a file, so the journal outlives the chip's reset and the
 * program (board.c maps it, chip.c opens it). Erased is 0xFF, by the sector, and a word of 32 bytes
 * is programmed once, as on the boards. The application is not in flash here. */
#include <stdint.h>
#include <string.h>
#include "bootmap.h"

#define END (NVM_A_ADDR + 2u * NVM_SIZE)

static uint8_t *at(uint32_t addr) {
	return (uint8_t *)(uintptr_t)addr;
}

static int inside(uint32_t addr, uint32_t len) {
	return addr >= NVM_A_ADDR && addr <= END && len <= END - addr;
}

int bflash_erase(uint32_t addr, uint32_t size) {
	uint32_t from = addr & ~(FLASH_SECTOR - 1u);
	uint32_t to = (addr + size + FLASH_SECTOR - 1u) & ~(FLASH_SECTOR - 1u);
	if (!inside(from, to - from)) return 0;
	memset(at(from), 0xFF, to - from);
	return 1;
}

int bflash_blank(uint32_t addr, uint32_t len) {
	if (!inside(addr, len)) return 0;
	for (uint32_t i = 0; i < len; i++)
		if (at(addr)[i] != 0xFFu) return 0;
	return 1;
}

int bflash_program(uint32_t addr, const uint8_t *data, uint32_t len) {
	if ((addr & 31u) || (len & 31u) || !bflash_blank(addr, len)) return 0;
	memcpy(at(addr), data, len);
	return 1;
}

int bflash_read(uint32_t addr, uint8_t *out, uint32_t len) {
	if (!inside(addr, len)) return 0;
	memcpy(out, at(addr), len);
	return 1;
}
