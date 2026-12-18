/* tools/c40/c40_host.c — boards/s32k358frdm/flash_c40.c on the host (c40_test.v builds the two
 * with -DC40_HOST and runs the result): the two register blocks as plain memory, a model of what
 * the array does when EHV is set, and the checks. The model is what the driver's comment states
 * about the C40 array, so the test holds the driver to those rules: which sector it unlocks, where
 * each word lands, that it never programs a segment twice or half, and what it refuses unwritten. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "S32K358_FLASH.h"
#include "S32K358_PFLASH.h"

int bflash_erase(uint32_t addr, uint32_t size);
int bflash_program(uint32_t addr, const uint8_t *data, uint32_t len);
int bflash_read(uint32_t addr, uint8_t *out, uint32_t len);
int bflash_blank(uint32_t addr, uint32_t len);

#define BASE 0x10000000u
#define SIZE 0x00020000u
#define SECTOR 0x2000u
#define SEGS (SIZE / 8u)

FLASH_Type c40_host_flash;
PFLASH_Type c40_host_pflash;

static uint8_t arr[SIZE];      /* the data-flash block */
static uint8_t bad[SEGS];      /* segments whose ECC is past correcting */
static uint8_t written[SEGS];  /* segments programmed since their erase */
static unsigned hv;            /* operations started */
static unsigned hv_refused;    /* of those, ones the array would not carry out */
static int hang;               /* DONE never rises */
static const uint32_t domain = 0u;

/* a DATA register nobody wrote since the last operation holds this */
static uint32_t unwritten(unsigned i) { return 0xDEAD0000u | i; }

/* idle: the interface free (the next PEADR write takes it for our domain) and nothing pending */
static void idle(void) {
	c40_host_flash.MCR = domain << FLASH_MCR_PEID_SHIFT;
	c40_host_flash.MCRS = FLASH_MCRS_DONE_MASK | FLASH_MCRS_PEG_MASK;
	for (unsigned i = 0; i < FLASH_DATA_COUNT; i++) c40_host_flash.DATA[i] = unwritten(i);
}

uint32_t c40_host_domain(void) { return domain; }

int c40_rd64(uint32_t addr, uint32_t *lo, uint32_t *hi) {
	if (addr < BASE || addr >= BASE + SIZE || (addr & 7u) != 0u) {
		printf("FAIL: c40_rd64 asked for 0x%08x\n", addr);
		return 0;
	}
	if (bad[(addr - BASE) / 8u]) return 0;
	memcpy(lo, &arr[addr - BASE], 4);
	memcpy(hi, &arr[addr - BASE + 4u], 4);
	return 1;
}

/* c40_host_hv: what the array does with the operation the registers describe */
void c40_host_hv(void) {
	FLASH_Type *f = &c40_host_flash;
	uint32_t mcr = f->MCR;
	uint32_t a = c40_host_pflash.PFCPGM_PEADR_L;
	hv++;
	int ok = (mcr & FLASH_MCR_EHV_MASK) != 0u && a >= BASE && a < BASE + SIZE
	         && (c40_host_pflash.PFCBLK_SPELOCK[4] & (1u << ((a - BASE) / SECTOR))) == 0u
	         && ((mcr & FLASH_MCR_PEID_MASK) >> FLASH_MCR_PEID_SHIFT) == domain;
	int ers = (mcr & FLASH_MCR_ERS_MASK) != 0u, pgm = (mcr & FLASH_MCR_PGM_MASK) != 0u;
	if (ok && ers && !pgm) {
		/* the interlock write, and a sector erase, not a block one */
		ok = f->DATA[0] != unwritten(0) && (mcr & FLASH_MCR_ESS_MASK) == 0u;
		if (ok) {
			uint32_t s = (a - BASE) & ~(SECTOR - 1u);
			memset(&arr[s], 0xFF, SECTOR);
			memset(&bad[s / 8u], 0, SECTOR / 8u);
			memset(&written[s / 8u], 0, SECTOR / 8u);
		}
	} else if (ok && pgm && !ers) {
		uint32_t q = (a - BASE) & ~127u;
		/* the address names the first word programmed */
		ok = f->DATA[((a - BASE) % 128u) / 4u] != unwritten(((a - BASE) % 128u) / 4u);
		for (unsigned i = 0; i < ((a - BASE) % 128u) / 4u; i++) {
			if (f->DATA[i] != unwritten(i)) ok = 0;
		}
		for (unsigned sg = 0; sg < 16u; sg++) {
			int lo = f->DATA[2u * sg] != unwritten(2u * sg);
			int hi = f->DATA[2u * sg + 1u] != unwritten(2u * sg + 1u);
			if (!lo && !hi) continue;
			uint32_t off = q + 8u * sg;
			if (lo != hi || written[off / 8u]) {
				/* half a segment, or a second program of one: its ECC no longer fits. (On the
				 * chip a segment programmed twice reads as a bus error or as wrong data,
				 * depending on the two values: docs/s32k358.md. The model takes the error.) */
				bad[off / 8u] = 1;
				ok = 0;
			}
			written[off / 8u] = 1;
			for (unsigned k = 0; k < 8u; k++) {
				arr[off + k] &= (uint8_t)(f->DATA[2u * sg + k / 4u] >> (8u * (k % 4u)));
			}
		}
	} else {
		ok = 0;
	}
	if (!ok) hv_refused++;
	/* the status whole: the driver's write-one-to-clear of PEP and PES is a plain store here */
	f->MCRS = hang ? 0u : FLASH_MCRS_DONE_MASK | (ok ? FLASH_MCRS_PEG_MASK : FLASH_MCRS_PEP_MASK);
	for (unsigned i = 0; i < FLASH_DATA_COUNT; i++) f->DATA[i] = unwritten(i);
}

static int fails;
#define CHECK(c, ...) \
	do { \
		if (!(c)) { \
			fails++; \
			printf("FAIL %s:%d: ", __FILE__, __LINE__); \
			printf(__VA_ARGS__); \
			printf("\n"); \
		} \
	} while (0)

/* the registers as an operation must leave them: every sector locked, nothing open */
static void settled(const char *what) {
	CHECK(c40_host_pflash.PFCBLK_SPELOCK[4] == 0xFFFFFFFFu, "%s: sector locks 0x%08x", what,
	      c40_host_pflash.PFCBLK_SPELOCK[4]);
	CHECK((c40_host_flash.MCR & (FLASH_MCR_PGM_MASK | FLASH_MCR_ERS_MASK | FLASH_MCR_EHV_MASK)) == 0u,
	      "%s: MCR 0x%08x left open", what, c40_host_flash.MCR);
	for (unsigned b = 0; b < 4u; b++) {
		CHECK(c40_host_pflash.PFCBLK_SPELOCK[b] == 0xFFFFFFFFu, "%s: code block %u unlocked", what, b);
	}
	CHECK(c40_host_pflash.PFCBLKU_SPELOCK[0] == 1u, "%s: UTEST unlocked", what);
}

int main(void) {
	uint8_t src[512], out[512];
	for (unsigned i = 0; i < sizeof src; i++) src[i] = (uint8_t)(i * 7u + 3u);
	memset(arr, 0xFF, sizeof arr);
	for (unsigned b = 0; b < 5u; b++) c40_host_pflash.PFCBLK_SPELOCK[b] = 0xFFFFFFFFu;
	c40_host_pflash.PFCBLKU_SPELOCK[0] = 1u;
	idle();

	/* one journal record */
	CHECK(bflash_program(BASE + 0x2000u, src, 32) == 1, "a 32-byte program");
	CHECK(hv == 1 && hv_refused == 0, "one operation, hv %u refused %u", hv, hv_refused);
	CHECK(memcmp(&arr[0x2000], src, 32) == 0, "the record's bytes");
	CHECK(arr[0x2020] == 0xFF && arr[0x1FFF] == 0xFF, "its neighbours untouched");
	settled("program");
	CHECK(bflash_read(BASE + 0x2000u, out, 32) == 1 && memcmp(out, src, 32) == 0, "read back");
	CHECK(bflash_blank(BASE + 0x2000u, 32) == 0, "a programmed record is not blank");
	CHECK(bflash_blank(BASE + 0x2020u, 32) == 1, "the next slot is blank");

	/* across quad pages: 32 bytes to the page's end, a whole page, then 8 */
	hv = 0;
	idle();
	CHECK(bflash_program(BASE + 0x4060u, src, 168) == 1, "a program across three quad pages");
	CHECK(hv == 3 && hv_refused == 0, "three operations, hv %u refused %u", hv, hv_refused);
	CHECK(memcmp(&arr[0x4060], src, 168) == 0, "its bytes");
	CHECK(arr[0x4060 + 168] == 0xFF && arr[0x405F] == 0xFF, "its neighbours untouched");
	settled("long program");
	/* a read that starts and ends inside segments */
	CHECK(bflash_read(BASE + 0x4063u, out, 21) == 1 && memcmp(out, src + 3, 21) == 0, "an unaligned read");

	/* refused with nothing started */
	hv = 0;
	idle();
	CHECK(bflash_program(BASE + 0x2044u, src, 8) == 0, "an unaligned address");
	CHECK(bflash_program(BASE + 0x2040u, src, 12) == 0, "half a segment");
	CHECK(bflash_program(BASE + 0x2040u, src, 0) == 0, "nothing");
	CHECK(bflash_program(BASE, src, 32) == 0, "sector 0");
	CHECK(bflash_program(BASE + 0x1FF8u, src, 16) == 0, "from sector 0 into sector 1");
	CHECK(bflash_program(0x00400000u, src, 32) == 0, "code flash");
	CHECK(bflash_program(0x1B000000u, src, 32) == 0, "UTEST");
	CHECK(bflash_program(BASE + SIZE - 8u, src, 16) == 0, "past the block's end");
	CHECK(bflash_program(BASE + SIZE, src, 8) == 0, "after the block");
	CHECK(bflash_program(0xFFFFFFF8u, src, 16) == 0, "a range that wraps");
	CHECK(bflash_erase(BASE, SECTOR) == 0, "erasing sector 0");
	CHECK(bflash_erase(BASE + 0x1000u, SECTOR) == 0, "erasing from inside sector 0");
	CHECK(bflash_erase(0x00400000u, SECTOR) == 0, "erasing code flash");
	CHECK(bflash_erase(0x1B000000u, SECTOR) == 0, "erasing UTEST");
	CHECK(bflash_erase(BASE + SIZE - SECTOR, 2u * SECTOR) == 0, "erasing past the end");
	CHECK(bflash_erase(BASE + 0x2000u, 0) == 0, "erasing nothing");
	CHECK(bflash_blank(BASE, 32) == 0 && bflash_blank(0x00400000u, 32) == 0, "blank outside the sectors");
	CHECK(hv == 0, "a refusal started %u operation(s)", hv);
	settled("refusals");

	/* the last sector is the driver's too */
	CHECK(bflash_program(BASE + SIZE - 32u, src, 32) == 1 && memcmp(&arr[SIZE - 32u], src, 32) == 0,
	      "the block's last record");

	/* a second program of a segment fails, and the segment then reads as an error */
	hv = 0;
	hv_refused = 0;
	idle();
	CHECK(bflash_program(BASE + 0x2008u, src + 64, 8) == 0, "a second program of one segment");
	CHECK(hv == 1 && hv_refused == 1, "the array refused it, hv %u refused %u", hv, hv_refused);
	settled("failed program");
	CHECK(bflash_read(BASE + 0x2000u, out, 32) == 1, "a read over a bad segment still returns");
	CHECK(memcmp(out, src, 8) == 0 && memcmp(out + 16, src + 16, 16) == 0, "the good segments' bytes");
	CHECK(out[8] == 0 && out[15] == 0, "the bad segment zeroed");
	CHECK(bflash_blank(BASE + 0x2008u, 8) == 0, "a bad segment is not blank");

	/* erase: the sectors the range touches, and no other; it heals the bad segment */
	hv = 0;
	hv_refused = 0;
	idle();
	arr[0xA000] = 0x55; /* sector 5 */
	CHECK(bflash_erase(BASE + 0x2000u, 0x8000u) == 1, "a four-sector erase");
	CHECK(hv == 4 && hv_refused == 0, "four operations, hv %u refused %u", hv, hv_refused);
	CHECK(bflash_blank(BASE + 0x2000u, 0x8000u) == 1, "sectors 1..4 blank");
	CHECK(arr[0xA000] == 0x55, "sector 5 untouched");
	settled("erase");
	hv = 0;
	idle();
	CHECK(bflash_program(BASE + 0x6100u, src, 8) == 1, "a program in sector 3");
	CHECK(bflash_erase(BASE + 0x6100u, 8) == 1 && hv == 2, "an erase from inside a sector takes that sector");
	CHECK(bflash_blank(BASE + 0x6000u, SECTOR) == 1, "sector 3 blank again");
	CHECK(bflash_program(BASE + 0x2000u, src, 32) == 1, "a program after the erase");

	/* the interface held by another domain: nothing started, the sector locked again */
	hv = 0;
	idle();
	c40_host_flash.MCR = 3u << FLASH_MCR_PEID_SHIFT;
	CHECK(bflash_program(BASE + 0x2040u, src, 32) == 0, "a program while another domain holds the interface");
	CHECK(bflash_erase(BASE + 0x4000u, SECTOR) == 0, "an erase while it does");
	CHECK(hv == 0, "started %u operation(s)", hv);
	settled("held interface");

	/* an operation left open: refused */
	idle();
	c40_host_flash.MCR |= FLASH_MCR_PGM_MASK;
	CHECK(bflash_program(BASE + 0x2040u, src, 32) == 0 && hv == 0, "a program while one is open");
	c40_host_flash.MCR &= ~FLASH_MCR_PGM_MASK;

	/* DONE never rises: the call returns, failed, with the sector locked */
	idle();
	hang = 1;
	CHECK(bflash_program(BASE + 0x2040u, src, 32) == 0, "a program the array never finishes");
	settled("hung program");
	hang = 0;

	if (fails == 0) printf("c40_host: ok\n");
	return fails != 0;
}
