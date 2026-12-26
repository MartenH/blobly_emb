/* The S32K358's FlexCAN with its enhanced Rx FIFO, as driver/can/can_flexcan.c uses it; the formats are the
 * ones that file names its sources for. */
#include "S32K358.h"

#define TX_ROOM 4
#define RX_ROOM 32

typedef union {
	FLEXCAN_Type; /* the registers nothing but the driver changes */
	FLEXCAN_Type view[1];
	uint32_t word[0x3200 / 4];
} Regs;
static Regs regs[BUSES];
static MC_ME_Type mc_me;

static struct {
	uint32_t esr, shown_esr, shown_erfsr;
	int off, lost;
	unsigned rx_get, rx_n;
	uint32_t rx[RX_ROOM][18];
} hw[BUSES];

static int tick(Regs *c) {
	int h = (int)(c - regs);
	accesses++;
	uint32_t mcr = c->MCR;
	if (mcr & FLEXCAN_MCR_SOFTRST_MASK && !dead) {
		mcr = FLEXCAN_MCR_FRZ_MASK | FLEXCAN_MCR_HALT_MASK | FLEXCAN_MCR_SUPV_MASK | 0xFu;
		c->ERFCR = c->IMASK1 = 0;
		hw[h].off = hw[h].lost = 0; /* the error counters too */
		hw[h].esr = hw[h].rx_n = 0;
	}
	mcr &= ~(FLEXCAN_MCR_LPMACK_MASK | FLEXCAN_MCR_FRZACK_MASK | FLEXCAN_MCR_NOTRDY_MASK);
	if (mcr & FLEXCAN_MCR_MDIS_MASK || dead) {
		mcr |= FLEXCAN_MCR_LPMACK_MASK | FLEXCAN_MCR_NOTRDY_MASK;
	} else if (mcr & FLEXCAN_MCR_FRZ_MASK && mcr & FLEXCAN_MCR_HALT_MASK) {
		mcr |= FLEXCAN_MCR_FRZACK_MASK | FLEXCAN_MCR_NOTRDY_MASK;
	}
	c->MCR = mcr;

	/* both cleared by writing 1; the bits shown never equal what the driver writes */
	if (c->ESR1 != hw[h].shown_esr) hw[h].esr &= ~c->ESR1;
	if (c->ERFSR != hw[h].shown_erfsr) {
		if (c->ERFSR & FLEXCAN_ERFSR_ERFOVF_MASK) hw[h].lost = 0;
		if (c->ERFSR & FLEXCAN_ERFSR_ERFCLR_MASK) {
			hw[h].rx_n = 0;
		} else if (c->ERFSR & FLEXCAN_ERFSR_ERFDA_MASK) {
			if (hw[h].rx_n == 0u) {
				fail("a frame popped from an empty Rx FIFO");
			} else {
				hw[h].rx_get = (hw[h].rx_get + 1u) % RX_ROOM;
				hw[h].rx_n--;
			}
		}
	}
	c->ESR1 = hw[h].shown_esr = hw[h].esr | (hw[h].off ? 2u << FLEXCAN_ESR1_FLTCONF_SHIFT : FLEXCAN_ESR1_SYNCH_MASK);
	c->ERFSR = hw[h].shown_erfsr = hw[h].rx_n | (hw[h].rx_n ? FLEXCAN_ERFSR_ERFDA_MASK : FLEXCAN_ERFSR_ERFE_MASK) |
	                               (hw[h].lost ? FLEXCAN_ERFSR_ERFOVF_MASK : 0u);
	if (hw[h].rx_n) memcpy(&c->word[0x2000 / 4], hw[h].rx[hw[h].rx_get], sizeof(hw[h].rx[0]));
	return 0;
}

static void power_up(void) {
	memset(regs, 0, sizeof(regs));
	memset(hw, 0, sizeof(hw));
	for (int h = 0; h < BUSES; h++) {
		regs[h].MCR = FLEXCAN_MCR_MDIS_MASK | FLEXCAN_MCR_FRZ_MASK | FLEXCAN_MCR_HALT_MASK;
		regs[h].CTRL1 = FLEXCAN_CTRL1_BOFFREC_MASK | FLEXCAN_CTRL1_LOM_MASK; /* anything: a soft reset leaves it */
		regs[h].FDCTRL = FLEXCAN_FDCTRL_FDRATE_MASK;
	}
	*(uint32_t *)&mc_me.PRTN1_COFB2_STAT =
	    MC_ME_PRTN1_COFB2_STAT_BLOCK65_MASK | MC_ME_PRTN1_COFB2_STAT_BLOCK66_MASK | MC_ME_PRTN1_COFB2_STAT_BLOCK67_MASK;
}

static int on_bus(int h) {
	tick(&regs[h]);
	return (regs[h].MCR & (FLEXCAN_MCR_LPMACK_MASK | FLEXCAN_MCR_FRZACK_MASK)) == 0u && !(regs[h].CTRL1 & FLEXCAN_CTRL1_LOM_MASK);
}

static int bus_takes(int h, Frame *f) {
	Regs *c = &regs[h];
	if (!on_bus(h) || hw[h].off) return 0;
	if (!(c->CTRL1 & FLEXCAN_CTRL1_LBUF_MASK)) fail("the lowest buffer does not go first");
	int fdbus = (c->MCR & FLEXCAN_MCR_FDEN_MASK) != 0u;
	unsigned words = 4;
	if (fdbus) {
		words = 18;
		if ((c->FDCTRL & FLEXCAN_FDCTRL_MBDSR0_MASK) != FLEXCAN_FDCTRL_MBDSR0(3u)) fail("a buffer of a CAN-FD bus is not sized for 64 bytes");
	}
	for (unsigned k = 0; k <= (c->MCR & FLEXCAN_MCR_MAXMB_MASK); k++) {
		uint32_t *e = &c->word[0x80 / 4 + k * words];
		if ((e[0] >> 24 & 15u) != 0xCu) continue;
		f->ext = e[0] >> 21 & 1;
		f->remote = e[0] >> 20 & 1;
		f->id = f->ext ? e[1] & 0x1FFFFFFFu : e[1] >> 18 & 0x7FFu;
		f->fd = fdbus && e[0] >> 31;
		if (f->fd && !(e[0] >> 30 & 1 && c->FDCTRL & FLEXCAN_FDCTRL_FDRATE_MASK)) fail("a CAN-FD frame without the faster data phase");
		f->len = bytes_of(e[0] >> 16 & 15u);
		if (!f->fd && f->len > 8u) f->len = 8u;
		for (unsigned i = 0; i < f->len; i++) f->data[i] = (uint8_t)(e[2 + i / 4] >> (24 - 8 * (i % 4)));
		e[0] = (e[0] & 0xF0FFFFFFu) | 8u << 24; /* transmitted: inactive */
		return 1;
	}
	return 0;
}

static int bus_gives(int h, const Frame *f) {
	Regs *c = &regs[h];
	if (!on_bus(h) || hw[h].off || (f->fd && !(c->MCR & FLEXCAN_MCR_FDEN_MASK))) return 0;
	if (!(c->ERFCR & FLEXCAN_ERFCR_ERFEN_MASK)) return 0;
	if (hw[h].rx_n == RX_ROOM) {
		hw[h].lost = 1;
		return 0;
	}
	uint32_t *e = hw[h].rx[(hw[h].rx_get + hw[h].rx_n++) % RX_ROOM];
	e[0] = (f->fd ? 3u << 30 : 0u) | (f->ext ? 3u << 21 : 0u) | (f->remote ? 1u << 20 : 0u) | dlc_of(f->len) << 16;
	e[1] = f->ext ? f->id : f->id << 18;
	for (unsigned i = 0; i < 16; i++) e[2 + i] = 0;
	for (unsigned i = 0; i < f->len; i++) e[2 + i / 4] |= (uint32_t)f->data[i] << (24 - 8 * (i % 4));
	return 1;
}

static void bus_off(int h) {
	tick(&regs[h]);
	hw[h].off = 1;
	hw[h].esr |= FLEXCAN_ESR1_BOFFINT_MASK;
}

static int bus_back(int h) {
	if (!on_bus(h) || regs[h].CTRL1 & FLEXCAN_CTRL1_BOFFREC_MASK) return 0;
	hw[h].off = 0;
	hw[h].esr |= FLEXCAN_ESR1_BOFFDONEINT_MASK;
	return 1;
}

/* a protocol-engine clock that does not run: the controller never leaves low power */
#define NO_CLOCK() (dead = 1)
#define CLOCK() (dead = 0)

/* from here on, the driver's */
#undef IP_CAN_0
#undef IP_CAN_1
#undef IP_CAN_2
#undef IP_MC_ME
#define IP_CAN_0 (&regs[0])
#define IP_CAN_1 (&regs[1])
#define IP_CAN_2 (&regs[2])
#define IP_MC_ME (&mc_me)
#define FLEXCAN_Type Regs
#define MCR view[tick(c)].MCR
#define ESR1 view[tick(c)].ESR1
#define ERFSR view[tick(c)].ERFSR
