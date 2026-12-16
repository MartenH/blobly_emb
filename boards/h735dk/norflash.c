/* STM32H735G-DK octal NOR flash driver (norflash.h) — register-level, no HAL.
 *
 * Pins, commands and the reset sequence follow ST's stm32h735g-dk BSP (stm32h735g_discovery_ospi.c)
 * and its MX25LM51245G component. Two deliberate differences:
 *   - the clock is HCLK3 = 275 MHz / 4 = 68.75 MHz: the two OCTOSPIs share one kernel clock
 *     selection, HCLK3 for the HyperRAM (hyperram.c), and the BSP's PLL2 is this board's FDCAN clock;
 *   - array reads keep the part's power-on 20 dummy clocks, its longest setting, where the BSP
 *     programs 6: Zephyr's STM32 driver names that setting for 66 MHz.
 * "ES0491" is ST's errata sheet for this part.
 */
#include <stm32h735xx.h>
#include "board.h"
#include "norflash.h"

/* 275 / 4 = 68.75 MHz. At / 3 the part answers register reads but ignores write enable and write
 * disable (measured: 0 of 20 taken at / 2 and / 3, 20 of 20 at / 4 to / 8). */
#define NOR_PRESCALER      4u
#define NOR_PRESCALER_SPI  11u  /* 25 MHz for the 1-line start, which has no DQS to sample by */
#define NOR_DUMMY_READ     20u  /* array read (the part's power-on setting) */
#define NOR_DUMMY_REG      5u   /* register read in 8-line DTR */
#define NOR_PAGE           256u /* most one program command takes */

#define NOR_ID             0xC2853Au
#define NOR_SR_WIP         0x01u /* status: erase or program in progress */
#define NOR_SR_WEL         0x02u /* status: write enabled */

#define NOR_RESET_US       100000u  /* reset recovery, the longest: during an erase */
#define NOR_REG_US         40000u   /* configuration register write */
#define NOR_PROGRAM_US     10000u   /* page program: generous, ST's component states no maximum */
#define NOR_ERASE_US       1000000u /* 64 KB block erase, the maximum */
#define NOR_BUS_US         10000u   /* one command on the bus */

/* command formats (CCR): the instruction alone; OR in the address and data phases */
#define SPI_CMD   (1u << OCTOSPI_CCR_IMODE_Pos)
#define SPI_ADDR  ((1u << OCTOSPI_CCR_ADMODE_Pos) | (3u << OCTOSPI_CCR_ADSIZE_Pos))
#define SPI_DATA  (1u << OCTOSPI_CCR_DMODE_Pos)
#define OPI_CMD   ((4u << OCTOSPI_CCR_IMODE_Pos) | (1u << OCTOSPI_CCR_ISIZE_Pos)) /* 16-bit instruction */
#define DTR_CMD   (OPI_CMD | OCTOSPI_CCR_IDTR_Msk)
#define DTR_ADDR  ((4u << OCTOSPI_CCR_ADMODE_Pos) | (3u << OCTOSPI_CCR_ADSIZE_Pos) | OCTOSPI_CCR_ADDTR_Msk)
#define DTR_DATA  ((4u << OCTOSPI_CCR_DMODE_Pos) | OCTOSPI_CCR_DDTR_Msk)
#define DTR_READ  (DTR_CMD | DTR_ADDR | DTR_DATA | OCTOSPI_CCR_DQSE_Msk)

uint32_t norflash_id;

static void pin_nor(GPIO_TypeDef *g, uint32_t pin, uint32_t af) {
	g->MODER = (g->MODER & ~(3u << (pin * 2u))) | (2u << (pin * 2u));
	g->OTYPER &= ~(1u << pin);
	g->OSPEEDR |= 3u << (pin * 2u);
	g->PUPDR &= ~(3u << (pin * 2u));
	g->AFR[pin >> 3] = (g->AFR[pin >> 3] & ~(0xFu << ((pin & 7u) * 4u))) | (af << ((pin & 7u) * 4u));
}

static void wait_us(uint32_t us) {
	uint64_t t0 = board_now_us();
	while (board_now_us() - t0 < us) {
	}
}

/* wait until one of the SR bits in `mask` is set (want = 1) or all are clear (want = 0). The time is
 * taken before the register, so a thread preempted in between still sees a finished transfer. */
static int wait_sr(uint32_t mask, int want) {
	if (((OCTOSPI1->SR & mask) != 0u) == want) return 0; /* the usual case, per data byte */
	uint64_t t0 = board_now_us();
	for (;;) {
		uint64_t now = board_now_us();
		if (((OCTOSPI1->SR & mask) != 0u) == want) return 0;
		if (now - t0 > NOR_BUS_US) return -1;
	}
}

/* end whatever the controller is doing (the mapped window, a command cut short): idle after it */
static int bus_idle(void) {
	if (OCTOSPI1->SR & OCTOSPI_SR_BUSY) OCTOSPI1->CR |= OCTOSPI_CR_ABORT;
	if (wait_sr(OCTOSPI_SR_BUSY, 0) != 0) return -1;
	OCTOSPI1->FCR = OCTOSPI_FCR_CTEF | OCTOSPI_FCR_CTCF;
	return 0;
}

/* one command in the format `ccr`: n bytes written from `out`, or read into `in`, or neither (n = 0).
 * The last register the format needs (IR, AR, or the first data byte) starts it. */
static int command(uint32_t ccr, uint32_t dummy, uint32_t instr, uint32_t addr, const uint8_t *out, uint8_t *in,
                   uint32_t n) {
	volatile uint8_t *dr = (volatile uint8_t *)&OCTOSPI1->DR;
	if (bus_idle() != 0) return -1;
	OCTOSPI1->CR = (OCTOSPI1->CR & ~OCTOSPI_CR_FMODE) | (in ? OCTOSPI_CR_FMODE_0 : 0u);
	if (n) OCTOSPI1->DLR = n - 1u;
	OCTOSPI1->TCR = OCTOSPI_TCR_DHQC | dummy;
	OCTOSPI1->CCR = ccr;
	OCTOSPI1->IR = instr;
	if (ccr & OCTOSPI_CCR_ADMODE) OCTOSPI1->AR = addr;
	for (uint32_t i = 0; i < n; i++) {
		if (wait_sr(in ? (OCTOSPI_SR_FTF | OCTOSPI_SR_TCF) : OCTOSPI_SR_FTF, 1) != 0) return -1;
		if (in) in[i] = *dr;
		else *dr = out[i];
	}
	/* ES0491 2.8.9: a short read by DQS can receive surplus bytes; an abort right after it drops them */
	if (in && (ccr & OCTOSPI_CCR_DQSE)) OCTOSPI1->CR |= OCTOSPI_CR_ABORT;
	if (wait_sr(OCTOSPI_SR_TCF, 1) != 0) return -1;
	return bus_idle();
}

/* map the part for reading. WCCR stays 0: nothing writes through the window. */
static int map(void) {
	if (bus_idle() != 0) return -1;
	OCTOSPI1->CR &= ~OCTOSPI_CR_FMODE;
	OCTOSPI1->TCR = OCTOSPI_TCR_DHQC | NOR_DUMMY_READ;
	OCTOSPI1->CCR = DTR_READ;
	OCTOSPI1->IR = 0xEE11u; /* 8-line DTR read */
	OCTOSPI1->CR |= OCTOSPI_CR_FMODE; /* 11: memory-mapped */
	__DSB();
	return 0;
}

static int status(uint8_t *sr) {
	uint8_t two[2]; /* DTR moves two bytes a clock: the register, twice */
	if (command(DTR_READ, NOR_DUMMY_REG, 0x05FAu, 0u, 0, two, 2u) != 0) return -1;
	*sr = two[0];
	return 0;
}

static int wait_ready(uint32_t max_us) {
	uint64_t t0 = board_now_us();
	for (;;) {
		uint64_t now = board_now_us();
		uint8_t sr;
		if (status(&sr) != 0) return -1;
		if ((sr & NOR_SR_WIP) == 0u) return 0;
		if (now - t0 > max_us) return -1;
	}
}

static int write_enable(void) {
	uint8_t sr;
	if (command(DTR_CMD, 0u, 0x06F9u, 0u, 0, 0, 0u) != 0 || status(&sr) != 0) return -1;
	return (sr & NOR_SR_WEL) ? 0 : -1;
}

/* reset the part from whichever mode it is in (an MCU reset leaves it in 8-line DTR): the reset pair
 * in each format, of which it understands one */
static int reset_part(void) {
	if (command(SPI_CMD, 0u, 0x66u, 0u, 0, 0, 0u) != 0 || command(SPI_CMD, 0u, 0x99u, 0u, 0, 0, 0u) != 0) return -1;
	if (command(OPI_CMD, 0u, 0x6699u, 0u, 0, 0, 0u) != 0 || command(OPI_CMD, 0u, 0x9966u, 0u, 0, 0, 0u) != 0) return -1;
	if (command(DTR_CMD, 0u, 0x6699u, 0u, 0, 0, 0u) != 0 || command(DTR_CMD, 0u, 0x9966u, 0u, 0, 0, 0u) != 0) return -1;
	wait_us(NOR_RESET_US);
	return 0;
}

int norflash_init(void) {
	RCC->AHB4ENR |= RCC_AHB4ENR_GPIOBEN | RCC_AHB4ENR_GPIODEN | RCC_AHB4ENR_GPIOEEN | RCC_AHB4ENR_GPIOFEN
	              | RCC_AHB4ENR_GPIOGEN;
	(void)RCC->AHB4ENR;
	/* OCTOSPIM port 1: NCS PG6, CLK PF10 (AF9), DQS PB2, IO0/1 PD11/12 (AF9), IO2 PE2 (AF9),
	 * IO3 PD13 (AF9), IO4/5 PD4/5, IO6 PG9 (AF9), IO7 PD7 — AF10 unless noted */
	pin_nor(GPIOG, 6u, 10u);
	pin_nor(GPIOF, 10u, 9u);
	pin_nor(GPIOB, 2u, 10u);
	pin_nor(GPIOD, 11u, 9u);
	pin_nor(GPIOD, 12u, 9u);
	pin_nor(GPIOE, 2u, 9u);
	pin_nor(GPIOD, 13u, 9u);
	pin_nor(GPIOD, 4u, 10u);
	pin_nor(GPIOD, 5u, 10u);
	pin_nor(GPIOG, 9u, 9u);
	pin_nor(GPIOD, 7u, 10u);

	/* kernel clock HCLK3 and port 1 wired to OCTOSPI1: both the reset values (hyperram.c) */
	RCC->D1CCIPR &= ~(3u << RCC_D1CCIPR_OCTOSPISEL_Pos);
	RCC->AHB3ENR |= RCC_AHB3ENR_OSPI1EN | RCC_AHB3ENR_IOMNGREN;
	(void)RCC->AHB3ENR;
	RCC->AHB3RSTR |= RCC_AHB3RSTR_OSPI1RST;
	RCC->AHB3RSTR &= ~RCC_AHB3RSTR_OSPI1RST;

	OCTOSPI1->DCR1 = (1u << OCTOSPI_DCR1_MTYP_Pos)         /* Macronix: its byte order in DTR */
	               | (25u << OCTOSPI_DCR1_DEVSIZE_Pos)     /* 2^26 bytes */
	               | ((2u - 1u) << OCTOSPI_DCR1_CSHT_Pos); /* delay block in the path, clock mode 0 */
	OCTOSPI1->DCR2 = (NOR_PRESCALER_SPI - 1u) << OCTOSPI_DCR2_PRESCALER_Pos;
	OCTOSPI1->CR = ((4u - 1u) << OCTOSPI_CR_FTHRES_Pos) | OCTOSPI_CR_EN;

	/* on one line: the id, then 8-line DTR (configuration register 2, address 0, bit 1). That bit is
	 * volatile: a power cycle or reset_part brings the one-line mode back. */
	static const uint8_t dtr = 0x02u;
	uint8_t id[3], sr;
	if (reset_part() != 0) return -1;
	if (command(SPI_CMD | SPI_DATA, 0u, 0x9Fu, 0u, 0, id, 3u) != 0) return -1;
	norflash_id = ((uint32_t)id[0] << 16) | ((uint32_t)id[1] << 8) | id[2];
	if (norflash_id != NOR_ID) return -1;
	if (command(SPI_CMD, 0u, 0x06u, 0u, 0, 0, 0u) != 0) return -1;
	if (command(SPI_CMD | SPI_ADDR | SPI_DATA, 0u, 0x72u, 0u, &dtr, 0, 1u) != 0) return -1;
	wait_us(NOR_REG_US);

	OCTOSPI1->DCR2 = (NOR_PRESCALER - 1u) << OCTOSPI_DCR2_PRESCALER_Pos;
	/* write enable off, then on: the part answers in the new mode (a dead bus reads the same both
	 * times) */
	if (command(DTR_CMD, 0u, 0x04FBu, 0u, 0, 0, 0u) != 0) return -1; /* write disable */
	if (status(&sr) != 0 || (sr & (NOR_SR_WIP | NOR_SR_WEL)) != 0u || write_enable() != 0) return -1;
	if (command(DTR_CMD, 0u, 0x04FBu, 0u, 0, 0, 0u) != 0) return -1; /* write disable */
	return map();
}

int norflash_erase(uint32_t off) {
	if (off >= NORFLASH_SIZE || (off % NORFLASH_BLOCK) != 0u) return -1;
	if (write_enable() != 0 || command(DTR_CMD | DTR_ADDR, 0u, 0xDC23u, off, 0, 0, 0u) != 0
	    || wait_ready(NOR_ERASE_US) != 0 || map() != 0) return -1;
	const volatile uint32_t *m = (const volatile uint32_t *)(NORFLASH_BASE + off);
	for (uint32_t i = 0; i < NORFLASH_BLOCK / 4u; i++) {
		if (m[i] != 0xFFFFFFFFu) return -1;
	}
	return 0;
}

int norflash_program(uint32_t off, const uint8_t *src, uint32_t len) {
	if (off > NORFLASH_SIZE || len > NORFLASH_SIZE - off || ((off | len) & 1u) != 0u) return -1;
	/* a page at a time, the first up to its page's end: a command wraps inside its page */
	for (uint32_t done = 0; done < len;) {
		uint32_t n = NOR_PAGE - (off + done) % NOR_PAGE;
		if (n > len - done) n = len - done;
		if (write_enable() != 0
		    || command(DTR_CMD | DTR_ADDR | DTR_DATA, 0u, 0x12EDu, off + done, src + done, 0, n) != 0
		    || wait_ready(NOR_PROGRAM_US) != 0) return -1;
		done += n;
	}
	if (map() != 0) return -1;
	const volatile uint8_t *m = (const volatile uint8_t *)(NORFLASH_BASE + off);
	for (uint32_t i = 0; i < len; i++) {
		if (m[i] != src[i]) return -1;
	}
	return 0;
}
