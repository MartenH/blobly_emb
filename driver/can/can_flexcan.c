#include "can_port.h"
#include "S32K358.h" /* hal_nxp's register headers (board.mk's CMSIS path); no RTD */

/* Bare-metal FlexCAN backend for the S32K358 (FlexCAN0..2) — register-level, polled.
 *
 * Classic CAN at 500 kbit/s, or CAN-FD with a 2 Mbit/s data phase when opened in FD mode. Receive
 * through the enhanced Rx FIFO with an accept-all filter, so one path reads classic and FD frames
 * of either id width; transmit through four message buffers sent strictly in the order handed in.
 * No interrupt: every call polls, as can_fdcan.c does.
 *
 * Contract: the board brings up the peripheral around the controller before blob_can_open(): its
 * MC_ME gate (PRTN1 COFB2 REQ65..67 for FlexCAN0..2), their protocol-engine clock on MC_CGM MUX_3
 * at exactly BLOB_FLEXCAN_PE_HZ, the pads and the transceiver (boards/s32k358frdm/board.c,
 * board_can_clock_pins_init). The board opens the gate of a controller it serves and closes the
 * others', so an open gate is what tells this file the rest is in place. This file configures and
 * drives the controller only, and writes nothing outside it: either core may open a controller
 * whose gate CM7_0 opened, one core per controller.
 *
 * Sources. [HAL] hal_nxp@76ba66a6 s32/drivers/s32k3/BaseNXP/header/S32K358_FLEXCAN.h (BSD-3): every
 * register and field name. [RTD] NXP's FlexCAN_Ip 6.0.0 (FlexCAN_Ip_HwAccess.c/.h, DeviceReg.h; read
 * for facts only): the enable/freeze/disable sequences, the enhanced-FIFO filter element layout and
 * the instances that have the FIFO. [MCUX] nxp-mcuxpresso/mcux-sdk@cbdf0e89 drivers/flexcan
 * (BSD-3): the ECC RAM initialisation, the message buffer and FIFO formats, the Tx sequence. [NX]
 * NuttX arch/arm/src/s32k3xx/s32k3xx_flexcan.c: the FD timing registers' encodings. What is general
 * FlexCAN behaviour rather than read for this part is said where it is relied on. */

#ifndef BLOB_FLEXCAN_PE_HZ
#error "BLOB_FLEXCAN_PE_HZ: the FlexCAN protocol-engine clock the board sets (its board.mk CAN_DEFS)"
#endif
#ifndef BLOB_FLEXCAN_BITRATE
#define BLOB_FLEXCAN_BITRATE 500000u
#endif

/* Nominal bit timing, in time quanta: sync 1 + PROPSEG + PSEG1 + PSEG2 = TQ. The defaults are the H7
 * boards' 16 tq at an 81.25% sample point (1 + 12 + 3; boards/h723/board.mk), PROPSEG and PSEG1
 * splitting the 12. Written through CBT (BTF set), whose fields hold more than CTRL1's. */
#ifndef BLOB_FLEXCAN_TQ
#define BLOB_FLEXCAN_TQ 16u
#endif
#ifndef BLOB_FLEXCAN_PROPSEG
#define BLOB_FLEXCAN_PROPSEG 6u
#endif
#ifndef BLOB_FLEXCAN_PSEG1
#define BLOB_FLEXCAN_PSEG1 6u
#endif
#ifndef BLOB_FLEXCAN_PSEG2
#define BLOB_FLEXCAN_PSEG2 3u
#endif
#ifndef BLOB_FLEXCAN_RJW
#define BLOB_FLEXCAN_RJW 3u
#endif
#define PRESDIV (BLOB_FLEXCAN_PE_HZ / (BLOB_FLEXCAN_BITRATE * BLOB_FLEXCAN_TQ))

/* CAN-FD data phase: 20 tq at an 80% sample point (1 + 15 + 4, the H7 boards' data timing), the 15
 * split FPROPSEG 7 + FPSEG1 8 since FPSEG1 holds at most 8. Used only by a bus opened in FD mode. */
#ifndef BLOB_FLEXCAN_DBITRATE
#define BLOB_FLEXCAN_DBITRATE 2000000u
#endif
#ifndef BLOB_FLEXCAN_DTQ
#define BLOB_FLEXCAN_DTQ 20u
#endif
#ifndef BLOB_FLEXCAN_DPROPSEG
#define BLOB_FLEXCAN_DPROPSEG 7u
#endif
#ifndef BLOB_FLEXCAN_DPSEG1
#define BLOB_FLEXCAN_DPSEG1 8u
#endif
#ifndef BLOB_FLEXCAN_DPSEG2
#define BLOB_FLEXCAN_DPSEG2 4u
#endif
#ifndef BLOB_FLEXCAN_DRJW
#define BLOB_FLEXCAN_DRJW 4u
#endif
#define DPRESDIV (BLOB_FLEXCAN_PE_HZ / (BLOB_FLEXCAN_DBITRATE * BLOB_FLEXCAN_DTQ))

/* The clock divides exactly into each bit rate, the segments add up to the bit, and every field fits
 * its register ([HAL] CBT: EPRESDIV 10 bits, EPROPSEG 6, EPSEG1/EPSEG2/ERJW 5, each written as value
 * - 1; FDCBT: FPRESDIV 10, FPROPSEG 5 written as the value itself [NX] [MCUX], FPSEG1/FPSEG2/FRJW 3,
 * value - 1). A fractional divide would shift the bit rate silently, so it does not compile. */
_Static_assert(BLOB_FLEXCAN_PE_HZ == BLOB_FLEXCAN_BITRATE * BLOB_FLEXCAN_TQ * PRESDIV,
               "FlexCAN: the PE clock is not bitrate x tq x prescaler (nominal)");
_Static_assert(1u + BLOB_FLEXCAN_PROPSEG + BLOB_FLEXCAN_PSEG1 + BLOB_FLEXCAN_PSEG2 == BLOB_FLEXCAN_TQ,
               "FlexCAN: the nominal segments do not add up to the bit");
_Static_assert(PRESDIV >= 1u && PRESDIV <= 1024u && BLOB_FLEXCAN_PROPSEG >= 1u && BLOB_FLEXCAN_PROPSEG <= 64u &&
                   BLOB_FLEXCAN_PSEG1 >= 1u && BLOB_FLEXCAN_PSEG1 <= 32u && BLOB_FLEXCAN_PSEG2 >= 2u &&
                   BLOB_FLEXCAN_PSEG2 <= 32u && BLOB_FLEXCAN_RJW >= 1u && BLOB_FLEXCAN_RJW <= BLOB_FLEXCAN_PSEG2,
               "FlexCAN: a nominal timing field is out of its range");
_Static_assert(BLOB_FLEXCAN_PE_HZ == BLOB_FLEXCAN_DBITRATE * BLOB_FLEXCAN_DTQ * DPRESDIV,
               "FlexCAN: the PE clock is not bitrate x tq x prescaler (data phase)");
_Static_assert(1u + BLOB_FLEXCAN_DPROPSEG + BLOB_FLEXCAN_DPSEG1 + BLOB_FLEXCAN_DPSEG2 == BLOB_FLEXCAN_DTQ,
               "FlexCAN: the data-phase segments do not add up to the bit");
_Static_assert(DPRESDIV >= 1u && DPRESDIV <= 1024u && BLOB_FLEXCAN_DPROPSEG <= 31u && BLOB_FLEXCAN_DPSEG1 >= 1u &&
                   BLOB_FLEXCAN_DPSEG1 <= 8u && BLOB_FLEXCAN_DPSEG2 >= 2u && BLOB_FLEXCAN_DPSEG2 <= 8u &&
                   BLOB_FLEXCAN_DRJW >= 1u && BLOB_FLEXCAN_DRJW <= BLOB_FLEXCAN_DPSEG2,
               "FlexCAN: a data-phase timing field is out of its range");

/* Message buffers. MB RAM starts at base + 0x80 ([HAL]: the struct leaves it as RESERVED_4) in 512 B
 * blocks; a buffer is a control/status word, an id word and its data, 16 B for 8 data bytes and 72 B
 * for 64 ([MCUX] fsl_flexcan.c:1889-1912). An FD bus sizes block 0 for 64 bytes (FDCTRL.MBDSR0 3,
 * seven buffers); the four used here sit in block 0 either way. */
#define TX_MBS 4u
#define MB_WORDS_CLASSIC 4u
#define MB_WORDS_FD 18u
/* control/status word ([HAL] [MCUX]): EDL 31, BRS 30, ESI 29, CODE 27:24, SRR 22, IDE 21, RTR 20,
 * DLC 19:16. The id word: a standard id in 28:18, an extended one in 28:0. Data big-endian. */
#define CS_EDL (1u << 31)
#define CS_BRS (1u << 30)
#define CS_SRR (1u << 22)
#define CS_IDE (1u << 21)
#define CS_RTR (1u << 20)
#define CS_CODE(cs) (((cs) >> 24) & 0xFu)
#define CS_DLC(cs) (((cs) >> 16) & 0xFu)
#define CODE_TX_INACTIVE 0x8u /* idle; what a transmitted buffer returns to (general FlexCAN) */
#define CODE_TX_ABORT 0x9u    /* abort a pending one (MCR.AEN set) */
#define CODE_TX_DATA 0xCu     /* transmit */

/* The enhanced Rx FIFO's output: the oldest frame at base + 0x2000, laid out as a message buffer
 * (CS, id, data), its IDHIT word after the data ([MCUX] fsl_flexcan.h:238, fsl_flexcan.c:3208-3241).
 * Read it whole, then pop it by writing ERFSR.ERFDA. */
#define ERF_OUT_OFFSET 0x2000u

/* ECC RAM: every word written once in freeze mode, under CTRL2.WRMFRZ, before the controller uses
 * it: 0x80..0xADF (MB RAM, RXIMR and the space between) and 0xC20..0x31FF (timestamps, the FIFO's
 * output and its filters) ([MCUX] fsl_flexcan.c:762-775; the ranges are the S32K344 feature file's,
 * the K358's register map is the same). RXFIR (0x4C) is written too. */
#define ECC_LO_START 0x80u
#define ECC_LO_END 0xAE0u
#define ECC_HI_START 0xC20u
#define ECC_HI_END 0x3200u
#define RXFIR_OFFSET 0x4Cu

/* Polls a register at most this many times: well past freeze entry (178 bit times) and a soft
 * reset, and still a bounded fail rather than a hang. */
#define WAIT_MAX 1000000u

static uint8_t dlc_to_len(uint8_t dlc) {
	static const uint8_t t[16] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 12, 16, 20, 24, 32, 48, 64};
	return t[dlc & 0xFu];
}
static uint8_t len_to_dlc(uint8_t len) {
	if (len <= 8u) return len;
	if (len <= 12u) return 9u;
	if (len <= 16u) return 10u;
	if (len <= 20u) return 11u;
	if (len <= 24u) return 12u;
	if (len <= 32u) return 13u;
	if (len <= 48u) return 14u;
	return 15u;
}

/* FlexCAN0..2, bus names "0".."2"; any other name is refused at open. The part has eight. These
 * three share MUX_3 and have the enhanced Rx FIFO this backend receives through ([RTD]
 * DeviceReg.h:216-222; [HAL] S32K358_COMMON.h gives these three alone an interrupt line for message
 * buffers 64-95, FlexCAN1_3 and FlexCAN2_3, which the S32K344, with the FIFO on CAN0 only, lacks).
 * FlexCAN1 and FlexCAN2 have not run on silicon yet; examples/s32k358_can asks it. */
#define INSTANCES 3u
/* The ones this image's core may use, bit n for FlexCANn. On a chip whose cores each drive some, the board
 * says which are this core's: the others' registers may be closed to it. */
#ifndef BLOB_FLEXCAN_MINE
#define BLOB_FLEXCAN_MINE 7
#endif
static FLEXCAN_Type *inst(int h) {
	switch (h) {
#if BLOB_FLEXCAN_MINE & 1
	case 0: return IP_CAN_0;
#endif
#if BLOB_FLEXCAN_MINE & 2
	case 1: return IP_CAN_1;
#endif
#if BLOB_FLEXCAN_MINE & 4
	case 2: return IP_CAN_2;
#endif
	default: return (FLEXCAN_Type *)0;
	}
}

/* The instance's bit in MC_ME PRTN1_COFB2_STAT: BLOCK65..67, one bit apart. */
_Static_assert(MC_ME_PRTN1_COFB2_STAT_BLOCK66_MASK == MC_ME_PRTN1_COFB2_STAT_BLOCK65_MASK << 1 &&
                   MC_ME_PRTN1_COFB2_STAT_BLOCK67_MASK == MC_ME_PRTN1_COFB2_STAT_BLOCK65_MASK << 2,
               "PRTN1_COFB2_STAT: FlexCAN0..2 are not three bits in a row");
static uint32_t gate_bit(int h) {
	return MC_ME_PRTN1_COFB2_STAT_BLOCK65_MASK << h;
}

/* A bench option, for controllers with no bus wired: bit n runs FlexCANn in internal loopback, the
 * transmitter fed back to the receiver inside the chip (CTRL1.LPB), the pins out of it, and
 * self-reception on (MCR.SRXDIS clear), so every frame sent is acknowledged and received by the
 * controller itself. -DBLOB_FLEXCAN_LOOPBACK alone is 1: FlexCAN0. board.c reads the same mask:
 * a controller in loopback needs its clock and gate but no pads. */
#ifndef BLOB_FLEXCAN_LOOPBACK
#define BLOB_FLEXCAN_LOOPBACK 0u
#endif
static int loopback(int h) {
	return (((uint32_t)(BLOB_FLEXCAN_LOOPBACK) >> h) & 1u) != 0u;
}

/* Per instance, reset by open(). Named for this backend, so an SWD read by symbol finds them. */
static uint8_t flexcan_fd[INSTANCES];         /* opened in FD mode: send() emits FD frames */
static uint8_t flexcan_closed[INSTANCES] = {1u, 1u, 1u}; /* not open, or close()d: nothing touches the bus */
static uint8_t flexcan_recovering[INSTANCES];  /* bus-off seen, recovery not yet complete */
static uint8_t flexcan_tx_next[INSTANCES];     /* the buffer the next frame goes into (TX_MBS: full) */
static uint32_t flexcan_rx_lost[INSTANCES];    /* FIFO overflow events (REQ-CAN-DRV-008) */
static uint32_t flexcan_busoff_rec[INSTANCES]; /* completed bus-off recoveries (REQ-CAN-DRV-009) */

static volatile uint32_t *reg_at(FLEXCAN_Type *c, uint32_t off) {
	return (volatile uint32_t *)((uintptr_t)c + off);
}
static volatile uint32_t *mb(int h, FLEXCAN_Type *c, uint32_t k) {
	return reg_at(c, 0x80u) + k * (flexcan_fd[h] ? MB_WORDS_FD : MB_WORDS_CLASSIC);
}

static int wait_mcr(FLEXCAN_Type *c, uint32_t mask, uint32_t want) {
	for (uint32_t t = 0u; t < WAIT_MAX; t++) {
		if ((c->MCR & mask) == want) return 1;
	}
	return 0;
}

/* A buffer still waiting for the bus: its CODE stays DATA until the frame is transmitted. */
static int tx_pending(int h, FLEXCAN_Type *c, uint32_t k) {
	return CS_CODE(mb(h, c, k)[0]) == CODE_TX_DATA;
}
static int tx_all_idle(int h, FLEXCAN_Type *c) {
	for (uint32_t k = 0u; k < TX_MBS; k++) {
		if (tx_pending(h, c, k)) return 0;
	}
	return 1;
}

/* The buffer the next frame goes into, or -1 if none is free. The controller sends the lowest
 * pending buffer first (CTRL1.LBUF), so frames are written only above every pending one: 0, 1, 2,
 * 3, and back to 0 only once all four have gone. That keeps the order the frames were handed in, as
 * the FDCAN backend's Tx FIFO does (an ISO-TP consecutive frame must not overtake its predecessor). */
static int tx_slot(int h, FLEXCAN_Type *c) {
	if (flexcan_tx_next[h] >= TX_MBS) {
		if (!tx_all_idle(h, c)) return -1;
		flexcan_tx_next[h] = 0u;
	}
	return (int)flexcan_tx_next[h];
}

/* Bus-off recovery (REQ-CAN-DRV-009). The controller recovers on its own (CTRL1.BOFFREC clear: 128
 * occurrences of 11 recessive bits, then back to error active), so the driver only counts it.
 * ESR1.BOFFINT latches the entry and FLTCONF (1x) says the controller is still bus-off; a recovery
 * is complete once a poll finds FLTCONF out of bus-off after either was seen. The flags latch
 * whatever the interrupt masks say and are cleared by writing 1 (general FlexCAN). Polled from send,
 * tx_ready, tx_idle, recv and the counter read, as can_fdcan.c does; several bus-offs between two
 * polls count once. Nothing after close(): the controller is disabled and nothing recovers. */
static void busoff_poll(int h, FLEXCAN_Type *c) {
	if (!c || flexcan_closed[h]) return;
	uint32_t esr = c->ESR1;
	uint32_t latched = esr & (FLEXCAN_ESR1_BOFFINT_MASK | FLEXCAN_ESR1_BOFFDONEINT_MASK);
	if (latched != 0u) c->ESR1 = latched;
	if ((esr & FLEXCAN_ESR1_BOFFINT_MASK) != 0u) flexcan_recovering[h] = 1u;
	if ((esr & FLEXCAN_ESR1_FLTCONF_MASK) >= (2u << FLEXCAN_ESR1_FLTCONF_SHIFT)) {
		flexcan_recovering[h] = 1u;
	} else if (flexcan_recovering[h]) {
		flexcan_recovering[h] = 0u;
		flexcan_busoff_rec[h]++;
	}
}

/* ERFSR.ERFOVF: a frame arrived with the enhanced Rx FIFO full and was lost. One event, >= 1 frame
 * (REQ-CAN-DRV-008), cleared by writing 1. Polled from recv and the counter read, so a loss is
 * counted before the FIFO is drained, and a count read before the next recv already holds it. */
static void ovf_poll(int h, FLEXCAN_Type *c) {
	if (!c || flexcan_closed[h]) return;
	if ((c->ERFSR & FLEXCAN_ERFSR_ERFOVF_MASK) != 0u) {
		flexcan_rx_lost[h]++;
		c->ERFSR = FLEXCAN_ERFSR_ERFOVF_MASK;
	}
}

/* Freeze mode, the only mode the configuration registers accept writes in: FRZ and HALT, then
 * FRZACK ([RTD] FlexCAN_EnterFreezeMode). */
static int enter_freeze(FLEXCAN_Type *c) {
	c->MCR |= FLEXCAN_MCR_FRZ_MASK | FLEXCAN_MCR_HALT_MASK;
	return wait_mcr(c, FLEXCAN_MCR_FRZACK_MASK, FLEXCAN_MCR_FRZACK_MASK);
}

int blob_can_open(const char *name, int fd_mode) {
	int h = (name && name[0] && !name[1]) ? (name[0] - '0') : -1;
	FLEXCAN_Type *c = inst(h);
	if (!c) return -1;
	flexcan_closed[h] = 1u;
	/* the board opened the gate (REQ-CAN-DRV-005): a register access with it closed faults */
	if ((IP_MC_ME->PRTN1_COFB2_STAT & gate_bit(h)) == 0u) return -1;

	/* out of disable mode; LPMACK clears only with the protocol-engine clock running, so a board
	 * that left MUX_3 off fails here ([RTD] FlexCAN_Enable) */
	c->MCR &= ~FLEXCAN_MCR_MDIS_MASK;
	if (!wait_mcr(c, FLEXCAN_MCR_LPMACK_MASK, 0u)) return -1;
	/* a soft reset, which leaves the module in freeze ([RTD] FlexCAN_Init), then freeze asked anyway */
	c->MCR |= FLEXCAN_MCR_SOFTRST_MASK;
	if (!wait_mcr(c, FLEXCAN_MCR_SOFTRST_MASK, 0u)) return -1;
	if (!enter_freeze(c)) return -1;

	/* ECC RAM: written once, every word ([MCUX]); then its error flags cleared (write 1) */
	c->CTRL2 |= FLEXCAN_CTRL2_WRMFRZ_MASK;
	*reg_at(c, RXFIR_OFFSET) = 0u;
	for (uint32_t off = ECC_LO_START; off < ECC_LO_END; off += 4u) *reg_at(c, off) = 0u;
	for (uint32_t off = ECC_HI_START; off < ECC_HI_END; off += 4u) *reg_at(c, off) = 0u;
	c->CTRL2 &= ~FLEXCAN_CTRL2_WRMFRZ_MASK;
	c->ERRSR = FLEXCAN_ERRSR_CEIOF_MASK | FLEXCAN_ERRSR_FANCEIOF_MASK | FLEXCAN_ERRSR_HANCEIOF_MASK |
	           FLEXCAN_ERRSR_CEIF_MASK | FLEXCAN_ERRSR_FANCEIF_MASK | FLEXCAN_ERRSR_HANCEIF_MASK;

	/* MCR: the four Tx buffers, no self-reception, individual masks, abort enabled, FD if asked;
	 * the legacy FIFO off (the enhanced one excludes it). FDEN reads back 0 on an instance without
	 * FD ([MCUX]): refused rather than run classic under an FD caller. */
	uint32_t mcr = c->MCR & ~(FLEXCAN_MCR_MAXMB_MASK | FLEXCAN_MCR_RFEN_MASK | FLEXCAN_MCR_FDEN_MASK);
	mcr |= FLEXCAN_MCR_MAXMB(TX_MBS - 1u) | FLEXCAN_MCR_SRXDIS_MASK | FLEXCAN_MCR_IRMQ_MASK | FLEXCAN_MCR_AEN_MASK;
	if (loopback(h)) mcr &= ~FLEXCAN_MCR_SRXDIS_MASK;
	if (fd_mode) mcr |= FLEXCAN_MCR_FDEN_MASK;
	c->MCR = mcr;
	if (fd_mode && (c->MCR & FLEXCAN_MCR_FDEN_MASK) == 0u) return -1;
	flexcan_fd[h] = fd_mode ? 1u : 0u;

	/* CTRL1 (not reset by the soft reset, [RTD]): automatic bus-off recovery (BOFFREC clear), the
	 * lowest pending buffer first (LBUF), no listen-only, loopback only as asked at build time
	 * (above); the timing is CBT's. */
	c->CTRL1 = FLEXCAN_CTRL1_LBUF_MASK | (loopback(h) ? FLEXCAN_CTRL1_LPB_MASK : 0u);
	c->CBT = FLEXCAN_CBT_BTF_MASK | FLEXCAN_CBT_EPRESDIV(PRESDIV - 1u) | FLEXCAN_CBT_ERJW(BLOB_FLEXCAN_RJW - 1u) |
	         FLEXCAN_CBT_EPROPSEG(BLOB_FLEXCAN_PROPSEG - 1u) | FLEXCAN_CBT_EPSEG1(BLOB_FLEXCAN_PSEG1 - 1u) |
	         FLEXCAN_CBT_EPSEG2(BLOB_FLEXCAN_PSEG2 - 1u);
	/* CTRL2 (not reset either): remote requests stored, IDE/RTR compared; ISO CAN FD (the CRC
	 * with the stuff count, as the H7's FDCAN and blobly_net's adapters speak it) */
	uint32_t ctrl2 = FLEXCAN_CTRL2_RRS_MASK | FLEXCAN_CTRL2_EACEN_MASK;
	if (fd_mode) {
		c->FDCBT = FLEXCAN_FDCBT_FPRESDIV(DPRESDIV - 1u) | FLEXCAN_FDCBT_FRJW(BLOB_FLEXCAN_DRJW - 1u) |
		           FLEXCAN_FDCBT_FPROPSEG(BLOB_FLEXCAN_DPROPSEG) | FLEXCAN_FDCBT_FPSEG1(BLOB_FLEXCAN_DPSEG1 - 1u) |
		           FLEXCAN_FDCBT_FPSEG2(BLOB_FLEXCAN_DPSEG2 - 1u);
		/* bit-rate switching, block 0's buffers sized for 64 bytes; no transceiver delay
		 * compensation, which the H7 backend runs 2 Mbit/s without too */
		c->FDCTRL = FLEXCAN_FDCTRL_FDRATE_MASK | FLEXCAN_FDCTRL_MBDSR0(3u);
		ctrl2 |= FLEXCAN_CTRL2_ISOCANFDEN_MASK;
	} else {
		c->FDCTRL = 0u; /* its reset value sets FDRATE ([RTD] DeviceReg.h:168) */
	}
	c->CTRL2 = ctrl2;

	/* no interrupts; every flag of a previous session cleared */
	c->IMASK1 = 0u;
	c->IFLAG1 = 0xFFFFFFFFu;
	c->ESR1 = FLEXCAN_ESR1_ERRINT_MASK | FLEXCAN_ESR1_BOFFINT_MASK | FLEXCAN_ESR1_RWRNINT_MASK |
	          FLEXCAN_ESR1_TWRNINT_MASK | FLEXCAN_ESR1_BOFFDONEINT_MASK | FLEXCAN_ESR1_ERRINT_FAST_MASK |
	          FLEXCAN_ESR1_ERROVR_MASK;
	for (uint32_t k = 0u; k < TX_MBS; k++) mb(h, c, k)[0] = CODE_TX_INACTIVE << 24;

	/* The enhanced Rx FIFO, accept-all ([MCUX] fsl_flexcan.c:2551-2610, the element layout [RTD]
	 * HwAccess.h:246-262): its flags and contents cleared; one extended filter element (filter and
	 * mask words) and two standard ones, each with a mask of 0 = every bit a don't-care, so every
	 * frame of either width is taken, remote frames too (recv drops those). */
	c->ERFSR = FLEXCAN_ERFSR_ERFCLR_MASK | FLEXCAN_ERFSR_ERFUFW_MASK | FLEXCAN_ERFSR_ERFOVF_MASK |
	           FLEXCAN_ERFSR_ERFWMI_MASK | FLEXCAN_ERFSR_ERFDA_MASK;
	c->ERFCR = FLEXCAN_ERFCR_NEXIF(1u) | FLEXCAN_ERFCR_NFE(1u) | FLEXCAN_ERFCR_ERFWM(0u);
	for (uint32_t i = 0u; i < 4u; i++) c->ERFFEL[i] = 0u;
	c->ERFIER = 0u;
	c->ERFCR |= FLEXCAN_ERFCR_ERFEN_MASK;
	/* off, nothing would ever be received: refused, as an instance without FD is under an FD caller */
	if ((c->ERFCR & FLEXCAN_ERFCR_ERFEN_MASK) == 0u) return -1;

	flexcan_tx_next[h] = 0u;
	flexcan_recovering[h] = 0u;
	flexcan_rx_lost[h] = 0u;
	flexcan_busoff_rec[h] = 0u;

	/* out of freeze: the controller joins the bus once it has seen 11 recessive bits */
	c->MCR &= ~(FLEXCAN_MCR_HALT_MASK | FLEXCAN_MCR_FRZ_MASK);
	if (!wait_mcr(c, FLEXCAN_MCR_FRZACK_MASK, 0u)) return -1;
	flexcan_closed[h] = 0u;
	return h;
}

int blob_can_send(int h, uint32_t id, const uint8_t *data, uint8_t len, int flags) {
	FLEXCAN_Type *c = inst(h);
	if (!c || flexcan_closed[h]) return -1;
	busoff_poll(h, c);
	int fd = (flags & BLOB_CAN_FLAG_FD) ? 1 : 0;
	if (fd && !flexcan_fd[h]) return -1; /* an FD frame on a classic bus */
	if (!fd && len > 8u) return -1;
	if (len > 64u) return -1;
	/* only an exact CAN-FD length (0-8, 12, 16, 20, 24, 32, 48, 64), as can_fdcan.c refuses */
	if (dlc_to_len(len_to_dlc(len)) != len) return -1;
	int k = tx_slot(h, c);
	if (k < 0) return -1; /* every buffer pending: tx_ready() said so */

	/* [MCUX] FLEXCAN_WriteTxMb: inactive first, the id, the data, the control word last */
	volatile uint32_t *e = mb(h, c, (uint32_t)k);
	e[0] = CODE_TX_INACTIVE << 24;
	c->IFLAG1 = 1u << (uint32_t)k;
	int ext = (flags & BLOB_CAN_FLAG_EXT) ? 1 : 0;
	e[1] = ext ? (id & 0x1FFFFFFFu) : ((id & 0x7FFu) << 18);
	uint8_t dlc = len_to_dlc(len);
	for (uint32_t w = 0u; w < (dlc_to_len(dlc) + 3u) / 4u; w++) {
		uint32_t word = 0u;
		for (uint32_t b = 0u; b < 4u; b++) {
			uint32_t i = w * 4u + b;
			word |= (uint32_t)(i < len ? data[i] : 0u) << (24u - 8u * b); /* big-endian */
		}
		e[2u + w] = word;
	}
	e[0] = (CODE_TX_DATA << 24) | ((uint32_t)dlc << 16) | (ext ? (CS_SRR | CS_IDE) : 0u) | (fd ? (CS_EDL | CS_BRS) : 0u);
	flexcan_tx_next[h] = (uint8_t)(k + 1);
	return 0;
}

int blob_can_tx_ready(int h) {
	FLEXCAN_Type *c = inst(h);
	if (!c || flexcan_closed[h]) return 0;
	busoff_poll(h, c);
	return flexcan_tx_next[h] < TX_MBS || tx_all_idle(h, c);
}

/* Wire-done: a buffer's CODE leaves DATA only once its frame is transmitted (acknowledged), so no
 * pending buffer means every frame handed in is on the wire (REQ-BOOT-012). After close() nothing is
 * pending: close aborted it. */
int blob_can_tx_idle(int h) {
	FLEXCAN_Type *c = inst(h);
	if (!c || flexcan_closed[h]) return 1;
	busoff_poll(h, c);
	return tx_all_idle(h, c);
}

int blob_can_recv(int h, uint32_t *id, uint8_t *data, uint8_t *len, int *flags) {
	FLEXCAN_Type *c = inst(h);
	if (!c || flexcan_closed[h]) return -1;
	busoff_poll(h, c);
	ovf_poll(h, c);
	if ((c->ERFSR & FLEXCAN_ERFSR_ERFDA_MASK) == 0u) return -1;
	volatile uint32_t *f = reg_at(c, ERF_OUT_OFFSET);
	uint32_t cs = f[0], idw = f[1];
	if ((cs & CS_RTR) != 0u) { /* a remote frame: dropped (docs/porting.md) */
		c->ERFSR = FLEXCAN_ERFSR_ERFDA_MASK;
		return -1;
	}
	*flags = 0;
	if ((cs & CS_IDE) != 0u) {
		*id = idw & 0x1FFFFFFFu;
		*flags |= BLOB_CAN_FLAG_EXT;
	} else {
		*id = (idw >> 18) & 0x7FFu;
	}
	uint8_t dlc = (uint8_t)CS_DLC(cs);
	uint8_t n;
	if ((cs & CS_EDL) != 0u) {
		n = dlc_to_len(dlc);
		*flags |= BLOB_CAN_FLAG_FD;
	} else {
		n = dlc > 8u ? 8u : dlc;
	}
	*len = n;
	for (uint32_t i = 0u; i < n; i++) data[i] = (uint8_t)(f[2u + (i >> 2)] >> (24u - 8u * (i & 3u)));
	c->ERFSR = FLEXCAN_ERFSR_ERFDA_MASK; /* pop */
	return 0;
}

uint32_t blob_can_rx_overruns(int h) {
	FLEXCAN_Type *c = inst(h);
	if (!c) return 0u;
	ovf_poll(h, c);
	return flexcan_rx_lost[h];
}

uint32_t blob_can_busoff_recoveries(int h) {
	FLEXCAN_Type *c = inst(h);
	if (!c) return 0u;
	busoff_poll(h, c);
	return flexcan_busoff_rec[h];
}

/* A deliberate close stays closed (REQ-CAN-DRV-009): every pending frame aborted, so a recovery
 * that completes before the controller stops has nothing to send; automatic recovery asked off
 * (BOFFREC set); freeze; then disable mode, whose clocks are stopped, so neither a recovery nor a
 * retransmission can follow ([RTD] FlexCAN_Disable). Bounded waits, each step taken whether the one
 * before it acknowledged or not. */
void blob_can_close(int h) {
	FLEXCAN_Type *c = inst(h);
	if (!c || flexcan_closed[h]) return;
	flexcan_closed[h] = 1u;
	for (uint32_t k = 0u; k < TX_MBS; k++) {
		if (tx_pending(h, c, k)) mb(h, c, k)[0] = CODE_TX_ABORT << 24;
	}
	c->CTRL1 |= FLEXCAN_CTRL1_BOFFREC_MASK;
	(void)enter_freeze(c);
	c->MCR |= FLEXCAN_MCR_MDIS_MASK;
	(void)wait_mcr(c, FLEXCAN_MCR_LPMACK_MASK, FLEXCAN_MCR_LPMACK_MASK);
}
