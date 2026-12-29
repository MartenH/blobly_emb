/* flash_sim.c — the simulated board's flash: RAM behind the rules of the STM32H7's
 * (boards/common/flash_h72x.c), so what the journal and the boot manager do to it succeeds and fails
 * here as it does there. Erased is 0xFF, a sector is erased whole, and a 32-byte flash word is
 * programmed once, whatever was written: programming it again fails until its sector is erased, as the
 * ECC makes it fail on the chip. It holds its
 * content across a system reset, and each run of the machine starts with the factory's application and
 * a blank journal. */
#include <stdint.h>
#include "bootmap.h"

#define FLASH_END (NVM_B_ADDR + NVM_SIZE)
#define MADE_MAGIC 0x48534C46u

/* BOOT_BASE is address 0, which the compiler takes for a null pointer unless it cannot see it */
static volatile uint32_t *word_at(uint32_t addr) {
	__asm__ volatile("" : "+r"(addr));
	return (volatile uint32_t *)addr;
}

static int in_flash(uint32_t addr) {
	return addr < FLASH_END;
}

/* the boot manager's sector is never erased or written by an image */
static int writable(uint32_t addr) {
	return addr >= APP_BASE && addr < FLASH_END;
}

/* which flash words have been programmed since their sector's erase: a bit each, beside the flash's own
 * content, so a word programmed with 0xFF is not taken for an erased one */
static volatile uint32_t *programmed(uint32_t addr) {
	return word_at(SIM_FLASH_DONE_ADDR + addr / 32u / 32u * 4u);
}

static uint32_t programmed_bit(uint32_t addr) {
	return 1u << (addr / 32u % 32u);
}

static void fill(uint32_t addr, uint32_t size) {
	for (uint32_t i = 0; i < size; i += 4u) *word_at(addr + i) = 0xFFFFFFFFu;
}

/* sim_flash_init: at the first start, the staged application into its slot and the journal's sectors
 * blank (QEMU's RAM starts at 0). The boot manager is the first to run it, so it never writes under itself. */
void sim_flash_init(void) {
	volatile uint32_t *made = word_at(SIM_FLASH_MADE_ADDR);
	if (*made == MADE_MAGIC) return;
	for (uint32_t i = 0; i < APP_SIZE; i += 4u) {
		uint32_t w = *word_at(SIM_STAGE_ADDR + i);
		*word_at(APP_BASE + i) = w;
		if (w != 0xFFFFFFFFu) *programmed(APP_BASE + i) |= programmed_bit(APP_BASE + i);
	}
	fill(NVM_A_ADDR, NVM_SIZE);
	fill(NVM_B_ADDR, NVM_SIZE);
	*made = MADE_MAGIC;
}

/* boot_slot_guard (boards/common/boot_glue.c has the default): the boot manager's first look at the
 * slot comes before board_clock_init, so the flash gets its content here. No read of it can fault. */
int boot_slot_guard(int on) {
	if (on) sim_flash_init();
	return 1;
}

int bflash_erase(uint32_t addr, uint32_t size) {
	uint32_t end = addr + size;
	while (addr < end) {
		if (!writable(addr)) return 0;
		uint32_t s = addr & ~(FLASH_SECTOR - 1u);
		fill(s, FLASH_SECTOR);
		for (uint32_t w = s; w < s + FLASH_SECTOR; w += 32u) *programmed(w) &= ~programmed_bit(w);
		addr = s + FLASH_SECTOR;
	}
	return 1;
}

int bflash_blank(uint32_t addr, uint32_t len) {
	for (uint32_t i = 0; i < len; i += 32u) {
		if (!in_flash(addr + i)) return 0;
		for (uint32_t k = 0; k < 32u; k += 4u)
			if (*word_at(addr + i + k) != 0xFFFFFFFFu) return 0;
	}
	return 1;
}

int bflash_program(uint32_t addr, const uint8_t *data, uint32_t len) {
	if ((addr & 31u) || (len & 31u)) return 0;
	for (uint32_t off = 0; off < len; off += 32u) {
		if (!writable(addr + off) || (*programmed(addr + off) & programmed_bit(addr + off))) return 0;
		*programmed(addr + off) |= programmed_bit(addr + off);
		for (uint32_t i = 0; i < 32u; i += 4u) {
			const uint8_t *s = data + off + i;
			*word_at(addr + off + i) = (uint32_t)s[0] | ((uint32_t)s[1] << 8) |
			                           ((uint32_t)s[2] << 16) | ((uint32_t)s[3] << 24);
		}
	}
	return 1;
}

int bflash_read(uint32_t addr, uint8_t *out, uint32_t len) {
	for (uint32_t i = 0; i < len; i++) {
		uint32_t a = addr + i;
		out[i] = (uint8_t)(*word_at(a & ~3u) >> (8u * (a & 3u)));
	}
	return 1;
}
