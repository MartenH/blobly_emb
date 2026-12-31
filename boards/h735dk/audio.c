/* STM32H735G-DK audio out (audio.h): a WM8994 codec on I2C4, fed by SAI1 block B (PF6 data, PF7
 * master clock, PF8 bit clock, PF9 frame sync) from DMA2 stream 1.
 *
 * Clock: PLL2_P = 24.62 MHz (board.c) / 6 = the codec's master clock, 4.103 MHz = 256 x 16.03 kHz
 * (an even division, so the master clock's duty cycle is 50%).
 * Frame: I2S, 64 bit clocks, two 32-bit slots. A slot's first 16 bits are the codec's timeslot 0,
 * which this routes to the headphone output; the rest are sent as 0. A chime is mono: the interface
 * sends each sample in both slots, left and right. Data and frame sync change on the bit clock's
 * falling edge; the codec samples them on its rising edge. The master clock runs from audio_init
 * on (the codec's start-up needs it); bit clock and frame sync run from the first chime on.
 */
#include <stm32h735xx.h>
#include "tx_api.h"
#include "board.h"
#include "touch.h"
#include "audio.h"

#define CODEC_ADDR  0x1Au
#define CODEC_ID    0x8994u
#define HP_VOLUME   0x30u /* 0x00..0x3F in 1 dB steps, 0x39 = 0 dB */
#define STOP_US     2000u
#define SAI         SAI1_Block_B
#define DMA_STREAM  DMA2_Stream1
#define DMA_MUX     DMAMUX1_Channel9 /* DMA2 stream 1 */
#define DMA_REQ_SAI1_B 88u
#define DMA_FLAGS   (0x3Du << 6)     /* stream 1's flags in LISR / LIFCR */

volatile uint32_t audio_codec_id;  /* bench diagnostic, read over SWD: the codec's ID register */
/* bench diagnostic: the codec's power management 1 register as last set — 0x0303 up (bias, VMID
 * and the headphone outputs), 0 down, 0xFFFF when it did not answer */
volatile uint32_t audio_codec_pm1;
static int g_ok;

/* the chime playing: in the AXI SRAM, since DMA2 does not reach the DTCM */
#define CHIME_N (AUDIO_CHIME_MS * CHIME_HZ / 1000u)
_Static_assert(CHIME_N <= 65535u, "one DMA transfer, counted in 16 bits");
static int16_t g_chime[CHIME_N] __attribute__((section(".axisram"), aligned(4)));

static int codec_write(uint16_t reg, uint16_t v) {
	uint8_t w[4] = { (uint8_t)(reg >> 8), (uint8_t)reg, (uint8_t)(v >> 8), (uint8_t)v };
	return i2c4_xfer(CODEC_ADDR, w, 4, 0, 0);
}

/* the codec's power management 1 register, read back for the bench diagnostic */
static void codec_note_pm1(void) {
	uint8_t reg[2] = { 0x00, 0x01 }, v[2] = { 0xFF, 0xFF };
	audio_codec_pm1 = i2c4_xfer(CODEC_ADDR, reg, 2, v, 2) ? ((uint32_t)v[0] << 8) | v[1] : 0xFFFFu;
}

static void sleep_ms(uint32_t ms) {
	tx_thread_sleep(ms + 1u); /* this board's tick is 1 ms (display.c sleeps by it too) */
}

/* The codec's start-up for playback on the headphone output, as its vendor's driver does it:
 * register, value, and how long to wait after the write. */
static const struct { uint16_t reg, val, wait_ms; } codec_seq[] = {
	{ 0x0000, 0x0000, 10 },  /* software reset */
	{ 0x0102, 0x0003, 0 }, { 0x0817, 0x0000, 0 }, { 0x0102, 0x0000, 0 }, /* errata work-around */
	{ 0x0039, 0x006C, 0 },   /* VMID soft start, start-up bias */
	{ 0x0001, 0x0003, 50 },  /* bias generator and VMID on */
	{ 0x0005, 0x0303, 0 },   /* timeslot 0 and DAC1 on, left and right */
	{ 0x0601, 0x0001, 0 }, { 0x0602, 0x0001, 0 }, /* timeslot 0 -> DAC1 */
	{ 0x0604, 0x0000, 0 }, { 0x0605, 0x0000, 0 }, /* timeslot 1 -> nothing */
	{ 0x0210, 0x0033, 0 },   /* 16 kHz, master clock = 256 x the sample rate */
	{ 0x0300, 0x4010, 0 },   /* 16-bit words, I2S */
	{ 0x0302, 0x0000, 0 },   /* the codec is the clock slave */
	{ 0x0208, 0x000A, 0 }, { 0x0200, 0x0001, 0 }, /* core clocks on, from the master clock pin */
	{ 0x002D, 0x0100, 0 }, { 0x002E, 0x0100, 0 }, /* DAC1 -> the headphone amplifier */
	{ 0x0110, 0x8100, 325 }, /* the headphone cold start-up sequence */
	{ 0x0420, 0x0000, 0 },
	{ 0x0610, 0x00C0, 0 }, { 0x0611, 0x00C0, 0 }, /* DAC1 unmuted, 0 dB */
	{ 0x0420, 0x0010, 0 },   /* timeslot 0 unmuted */
	{ 0x001C, 0x0140 | HP_VOLUME, 0 }, { 0x001D, 0x0140 | HP_VOLUME, 0 },
};

int audio_init(void) {
	g_ok = 0;
	/* the kernel clock is PLL2_P, which board_can_clock_pins_init starts */
	if ((RCC->CR & RCC_CR_PLL2RDY) == 0u || (RCC->PLLCFGR & RCC_PLLCFGR_DIVP2EN) == 0u) return 0;
	uint8_t reg[2] = { 0, 0 }, id[2] = { 0, 0 };
	if (!i2c4_xfer(CODEC_ADDR, reg, 2, id, 2)) return 0;
	audio_codec_id = ((uint32_t)id[0] << 8) | id[1];
	if (audio_codec_id != CODEC_ID) return 0;

	/* SAI1's kernel clock = PLL2_P; pins PF6..PF9 = AF6 */
	RCC->D2CCIP1R = (RCC->D2CCIP1R & ~RCC_D2CCIP1R_SAI1SEL_Msk) | (1u << RCC_D2CCIP1R_SAI1SEL_Pos);
	RCC->APB2ENR |= RCC_APB2ENR_SAI1EN;
	RCC->AHB1ENR |= RCC_AHB1ENR_DMA2EN;
	RCC->AHB4ENR |= RCC_AHB4ENR_GPIOFEN;
	(void)RCC->AHB4ENR;
	for (uint32_t p = 6; p <= 9; p++) {
		GPIOF->MODER = (GPIOF->MODER & ~(3u << (p * 2u))) | (2u << (p * 2u));
		GPIOF->OTYPER &= ~(1u << p);
		GPIOF->OSPEEDR = (GPIOF->OSPEEDR & ~(3u << (p * 2u))) | (2u << (p * 2u));
		GPIOF->PUPDR &= ~(3u << (p * 2u));
		uint32_t sh = (p & 7u) * 4u;
		GPIOF->AFR[p >> 3] = (GPIOF->AFR[p >> 3] & ~(0xFu << sh)) | (6u << sh);
	}
	/* master transmitter, 16-bit data, mono, master clock = kernel clock / 6, running from here on */
	SAI->CR1 = (4u << SAI_xCR1_DS_Pos) | SAI_xCR1_CKSTR | SAI_xCR1_MONO | SAI_xCR1_OUTDRIV
	         | (6u << SAI_xCR1_MCKDIV_Pos) | SAI_xCR1_MCKEN;
	SAI->CR2 = 4u; /* ask for data whenever the FIFO is not full: 8 samples (0.5 ms) of reserve */
	/* 64-bit frame, 32 of them the left half; frame sync = channel side, low = left, one bit early */
	SAI->FRCR = 63u | (31u << SAI_xFRCR_FSALL_Pos) | SAI_xFRCR_FSDEF | SAI_xFRCR_FSOFF;
	SAI->SLOTR = (2u << SAI_xSLOTR_SLOTSZ_Pos) | (1u << SAI_xSLOTR_NBSLOT_Pos) | (3u << SAI_xSLOTR_SLOTEN_Pos);
	DMA_MUX->CCR = DMA_REQ_SAI1_B;

	for (unsigned i = 0; i < sizeof codec_seq / sizeof codec_seq[0]; i++) {
		if (!codec_write(codec_seq[i].reg, codec_seq[i].val)) return 0;
		if (codec_seq[i].wait_ms) sleep_ms(codec_seq[i].wait_ms);
	}
	codec_note_pm1();
	return g_ok = 1;
}

/* the interface's frame ended and the stream's transfer stopped */
static void sai_stop(void) {
	uint64_t t0 = board_now_us();
	SAI->CR1 &= ~(SAI_xCR1_SAIEN | SAI_xCR1_DMAEN);
	DMA_STREAM->CR &= ~DMA_SxCR_EN;
	while (((SAI->CR1 & SAI_xCR1_SAIEN) || (DMA_STREAM->CR & DMA_SxCR_EN)) && board_now_us() - t0 < STOP_US) {
	}
}

/* The codec's power-down, as its vendor's driver does it: the paths muted, the headphone mix and
 * the DACs off, then the software reset. */
static const struct { uint16_t reg, val; } codec_off_seq[] = {
	{ 0x0420, 0x0200 }, /* timeslot 0 muted */
	{ 0x002D, 0x0000 }, { 0x002E, 0x0000 }, /* DAC1 off the headphone amplifier */
	{ 0x0005, 0x0000 }, /* timeslot 0 and DAC1 off */
	{ 0x0000, 0x0000 }, /* software reset: every block off */
};

int audio_ready(void) {
	return g_ok;
}

int audio_playing(void) {
	return g_ok && (DMA_STREAM->CR & DMA_SxCR_EN) != 0u;
}

int audio_off(void) {
	if (g_ok) sai_stop();
	g_ok = 0;
	for (unsigned i = 0; i < sizeof codec_off_seq / sizeof codec_off_seq[0]; i++) {
		if (!codec_write(codec_off_seq[i].reg, codec_off_seq[i].val)) {
			codec_note_pm1();
			return 0;
		}
	}
	codec_note_pm1();
	/* the master clock last, once the codec is written */
	if (RCC->APB2ENR & RCC_APB2ENR_SAI1EN) {
		SAI->CR1 = 0u;
		RCC->APB2ENR &= ~RCC_APB2ENR_SAI1EN;
		for (uint32_t p = 6; p <= 9; p++) GPIOF->MODER |= 3u << (p * 2u); /* analog: driven by nothing */
	}
	return 1;
}

void audio_chime(const chime_note_t *notes, uint32_t n) {
	if (!g_ok) return;
	sai_stop(); /* what is playing, and the DMA's reads of g_chime with it */
	chime_render(g_chime, CHIME_N, notes, n);
	__DSB(); /* the samples in memory before the DMA is started on them */
	SAI->CR2 |= SAI_xCR2_FFLUSH;
	SAI->CLRFR = 0x77u;
	DMA2->LIFCR = DMA_FLAGS;
	DMA_STREAM->PAR = (uint32_t)(uintptr_t)&SAI->DR;
	DMA_STREAM->M0AR = (uint32_t)(uintptr_t)g_chime;
	DMA_STREAM->NDTR = CHIME_N;
	/* memory to peripheral, 16-bit both sides, the memory address counting up, once */
	DMA_STREAM->CR = (1u << DMA_SxCR_DIR_Pos) | DMA_SxCR_MINC | (1u << DMA_SxCR_PSIZE_Pos)
	               | (1u << DMA_SxCR_MSIZE_Pos) | DMA_SxCR_EN;
	SAI->CR1 |= SAI_xCR1_DMAEN | SAI_xCR1_SAIEN;
}
