/* The STM32H7's FDCAN (Bosch M_CAN), as driver/can/can_fdcan.c uses it: RM0468 "FDCAN registers", message RAM
 * "Tx buffer element", "Rx FIFO element". */
/* the device header's registers, without the Arm core's header, which only an Arm compiler reads */
#define __CORE_CM7_H_GENERIC
#define __CORE_CM7_H_DEPENDANT
#define __IO volatile
#define __I volatile const
#define __O volatile
#include <stm32h7xx.h>

#define TX_ROOM 8
#define RX_ROOM 8

typedef union {
	FDCAN_GlobalTypeDef; /* the registers nothing but the driver changes */
	FDCAN_GlobalTypeDef view[1];
} Regs;
static Regs regs[BUSES];
static uint32_t ram[2560]; /* SRAMCAN, 10 KB, one for all */

static struct {
	uint32_t ir, shown_ir;
	int off;
	unsigned tx_put, tx_n; /* the Tx FIFO: where the next goes, how many wait */
	unsigned rx_get, rx_n;
} hw[BUSES];

#define UNTOUCHED 0xFFFFFFFFu
#define ALWAYS FDCAN_IR_TSW /* a flag the driver never clears, so a write to IR is seen */

static unsigned field(uint32_t reg, uint32_t mask) { return (reg & mask) / (mask & -mask); }
static unsigned tx_size(const Regs *c) { return field(c->TXBC, FDCAN_TXBC_TFQS); }

static int tick(Regs *c) {
	int h = (int)(c - regs);
	accesses++;
	if (dead) {
		c->CCCR = 0;
		return 0;
	}
	if ((c->CCCR & FDCAN_CCCR_INIT) == 0u) c->CCCR &= ~FDCAN_CCCR_CCE;
	if (c->IR != hw[h].shown_ir) hw[h].ir &= ~c->IR; /* cleared by writing 1 */
	if (c->TXBAR != 0u) {
		if (hw[h].tx_n >= tx_size(c) || c->TXBAR != 1u << hw[h].tx_put) {
			fail("a transmission asked for that is not the Tx FIFO's next");
		} else {
			hw[h].tx_put = (hw[h].tx_put + 1u) % tx_size(c);
			hw[h].tx_n++;
		}
		c->TXBAR = 0;
	}
	if (c->RXF0A != UNTOUCHED) {
		if (hw[h].rx_n == 0u || c->RXF0A != hw[h].rx_get) {
			if (c->RXF0A != 0u || accesses > 1u) fail("a frame acknowledged that is not the Rx FIFO's oldest");
		} else {
			hw[h].rx_get = (hw[h].rx_get + 1u) % RX_ROOM;
			hw[h].rx_n--;
		}
	}
	c->RXF0A = UNTOUCHED;
	c->IR = hw[h].shown_ir = hw[h].ir | ALWAYS;
	c->PSR = hw[h].off ? FDCAN_PSR_BO : 0u;
	c->RXF0S = hw[h].rx_n << FDCAN_RXF0S_F0FL_Pos | hw[h].rx_get << FDCAN_RXF0S_F0GI_Pos;
	uint32_t waiting = 0, full = hw[h].tx_n >= tx_size(c);
	for (unsigned i = 0; i < hw[h].tx_n; i++) waiting |= 1u << (hw[h].tx_put + tx_size(c) - 1u - i) % tx_size(c);
	c->TXBRP = waiting;
	c->TXFQS = (tx_size(c) - hw[h].tx_n) << FDCAN_TXFQS_TFFL_Pos | hw[h].tx_put << FDCAN_TXFQS_TFQPI_Pos |
	           (full ? FDCAN_TXFQS_TFQF : 0u);
	return 0;
}

static void power_up(void) {
	memset(regs, 0, sizeof(regs));
	memset(hw, 0, sizeof(hw));
	memset(ram, 0xA5, sizeof(ram));
	for (int h = 0; h < BUSES; h++) {
		regs[h].CCCR = FDCAN_CCCR_INIT;
		regs[h].RXF0A = UNTOUCHED;
	}
}

static int on_bus(int h) {
	tick(&regs[h]);
	return (regs[h].CCCR & FDCAN_CCCR_INIT) == 0u;
}

/* element n of the message RAM's area that starts at word `at`: 2 words and 64 bytes each */
static uint32_t *element(unsigned at, unsigned n, uint32_t size_code) {
	if (size_code != 7u) fail("a message RAM element is not sized for 64 bytes");
	return &ram[at + n * 18u];
}

static int bus_takes(int h, Frame *f) {
	Regs *c = &regs[h];
	if (!on_bus(h) || hw[h].off || hw[h].tx_n == 0u) return 0;
	unsigned n = (hw[h].tx_put + tx_size(c) - hw[h].tx_n) % tx_size(c);
	const uint32_t *e = element(field(c->TXBC, FDCAN_TXBC_TBSA), n, field(c->TXESC, FDCAN_TXESC_TBDS));
	hw[h].tx_n--;
	f->ext = e[0] >> 30 & 1;
	f->remote = e[0] >> 29 & 1;
	f->id = f->ext ? e[0] & 0x1FFFFFFFu : e[0] >> 18 & 0x7FFu;
	f->fd = (e[1] >> 21 & 1) && (c->CCCR & FDCAN_CCCR_FDOE);
	if (f->fd && !(e[1] >> 20 & 1 && c->CCCR & FDCAN_CCCR_BRSE)) fail("a CAN-FD frame without the faster data phase");
	f->len = bytes_of(e[1] >> 16 & 15u);
	if (!f->fd && f->len > 8u) f->len = 8u;
	for (unsigned i = 0; i < f->len; i++) f->data[i] = (uint8_t)(e[2 + i / 4] >> 8 * (i % 4));
	return 1;
}

static int bus_gives(int h, const Frame *f) {
	Regs *c = &regs[h];
	if (!on_bus(h) || hw[h].off || (f->fd && !(c->CCCR & FDCAN_CCCR_FDOE))) return 0;
	if (f->remote && c->GFC & (f->ext ? FDCAN_GFC_RRFE : FDCAN_GFC_RRFS)) return 0;
	if (hw[h].rx_n == field(c->RXF0C, FDCAN_RXF0C_F0S)) {
		hw[h].ir |= FDCAN_IR_RF0L;
		return 0;
	}
	unsigned n = (hw[h].rx_get + hw[h].rx_n++) % RX_ROOM;
	uint32_t *e = element(field(c->RXF0C, FDCAN_RXF0C_F0SA), n, field(c->RXESC, FDCAN_RXESC_F0DS));
	e[0] = (f->ext ? 1u << 30 | f->id : f->id << 18) | (f->remote ? 1u << 29 : 0u);
	e[1] = dlc_of(f->len) << 16 | (f->fd ? 3u << 20 : 0u);
	for (unsigned i = 0; i < 16; i++) e[2 + i] = 0xA5A5A5A5u;
	for (unsigned i = 0; i < f->len; i++) ((uint8_t *)&e[2])[i] = f->data[i];
	return 1;
}

static void bus_off(int h) {
	tick(&regs[h]);
	hw[h].off = 1;
	regs[h].CCCR |= FDCAN_CCCR_INIT; /* the controller's own doing */
}

static int bus_back(int h) {
	if (!on_bus(h)) return 0;
	hw[h].off = 0;
	return 1;
}

/* a kernel clock that does not run: INIT is never acknowledged */
#define NO_CLOCK() (dead = 1)
#define CLOCK() (dead = 0)

/* from here on, the driver's */
#undef FDCAN1
#undef FDCAN2
#undef FDCAN3
#undef SRAMCAN_BASE
#define FDCAN1 (&regs[0])
#define FDCAN2 (&regs[1])
#define FDCAN3 (&regs[2])
#define SRAMCAN_BASE ((uintptr_t)ram)
#define FDCAN_GlobalTypeDef Regs
#define CCCR view[tick(c)].CCCR
#define IR view[tick(c)].IR
#define PSR view[tick(c)].PSR
#define TXFQS view[tick(c)].TXFQS
#define TXBRP view[tick(c)].TXBRP
#define RXF0S view[tick(c)].RXF0S
