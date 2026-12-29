/* excl_probe: does LDREXB/STREXB work on the S32K358's CM7_0, in SRAM and in DTCM? Evidence for
 * plan D18, which keeps every exclusive out of the board's images whatever this finds ("S32K3 does not
 * support the ARM load- and store-exclusive instructions", S32K3xx RM Rev 12 §17.1.1;
 * scripts/check_exclusives.sh). Built by `make excl-probe`, flashed by `make flash-probe`, read
 * over SWD: every result is in the one global g_probe (README.md lays it out).
 *
 * Per region, SRAM_0 then DTCM, three stages:
 *   1. single: one LDREXB/STREXB pair with nothing in between; status 0 means it stored.
 *   2. clrex: LDREXB, CLREX, STREXB; status 1 means CLREX cleared the local monitor.
 *   3. contended: 262144 increments of one byte through LDREXB/STREXB, retried on status 1, while
 *      SysTick increments the same byte with a plain load and store every 997 cycles. Each run of
 *      64 increments is checked against the byte with interrupts masked: an increment missing is
 *      `lost` (a STREXB stored over a SysTick write it never saw), one too many is `extra` (a
 *      STREXB that reported failure and stored anyway). `window` counts the ticks that landed
 *      between the flag set before an LDREXB and the flag cleared after its STREXB, so a run with
 *      no loss can be told from one where the contender never hit a window.
 * A fault in any stage is recorded with the stage it hit and the fault registers; the probe then
 * goes on with the next region, so one region faulting still lets the other answer.
 *
 * Linked with the bring-up image's own board files and bare.ld (Makefile PROBE_CMD): reset.S's ECC
 * init, IVT and VTOR, startup.c's .data/.bss, board.c's clock tree; entered as excl_probe_main
 * (startup.c BOARD_ENTRY). startup.c's table sends HardFault and SysTick to Default_Handler, and a
 * table section of its own under examples/ is one tools/vectab cannot check, so the probe copies
 * the table into RAM, puts its two handlers in it and points VTOR there.
 *
 * Sources: [HAL] hal_nxp@76ba66a6 s32/drivers/s32k3/BaseNXP/header; [CMSIS] cmsis_core's
 * core_cm7.h and cmsis_gcc.h (SCB, SysTick, __disable_irq); [ARM] ARMv7-M Architecture Reference
 * Manual (LDREXB/STREXB/CLREX, the exception stack frame, VTOR); [ST0] the step-0 bench reads
 * (docs/s32k358.md): DTCMCR 0x43, DTCM 128 KB enabled; a J-Link connect fills DTCM from 0x20000010
 * for 32 KB with 0xDEADBEEF. */
#include "S32K358.h"
/* as board.c: hal_nxp states the core's features but not its revision; CPUID 0x411FC272 is r1p2 */
#define __CM7_REV 0x0102U
#include "core_cm7.h"

/* board.c */
void board_clock_init(void);

enum { REGION_SRAM, REGION_DTCM, REGIONS };

/* g_probe.stage: 1 + region * 3 + step (step 0 single, 1 clrex, 2 contended), then STAGE_DONE */
#define STAGE(region, step) (1u + (uint32_t)(region) * 3u + (step))
#define STAGE_DONE 7u
#define PROBE_MAGIC 0x45584350u /* "EXCP": the probe image ran up to its first stage */
#define NOT_RUN 0xFFFFFFFFu     /* a single or clrex status no stage wrote */

#define PROBE_CHUNK 64u        /* increments between two checks of the byte: fewer than 256 can go astray */
#define PROBE_CHUNKS 4096u     /* 262144 increments a region, ~0.1 s at 240 MHz */
#define PROBE_SPIN_MAX 64u     /* register-only delay turns inside one window, varied 1..64 */
#define PROBE_TICK 997u        /* SysTick period in core cycles: prime, so it walks across the windows */
#define PROBE_RETRY_MAX 100000u /* status 1 this many times in a row: STREXB never stores here */

struct probe_region {
	uint32_t single;      /* stage 1: STREXB's status, 0 = stored */
	uint32_t after_clrex; /* stage 2: STREXB's status after CLREX, 1 = refused */
	uint32_t ok;          /* stage 3: STREXB status 0 */
	uint32_t refused;     /* stage 3: status 1 */
	uint32_t other;       /* stage 3: any other status (the architecture defines only 0 and 1) */
	uint32_t lost;        /* stage 3: increments lost */
	uint32_t extra;       /* stage 3: increments that happened though STREXB said they did not */
	uint32_t ticks;       /* stage 3: SysTick increments of the byte */
	uint32_t window;      /* stage 3: ticks that landed inside an LDREXB..STREXB window */
	uint32_t stuck;       /* stage 3: 1 when STREXB refused PROBE_RETRY_MAX times in a row; the run
	                       * stopped, and lost/extra leave that last chunk out */
};

struct probe {
	uint32_t magic;       /* PROBE_MAGIC */
	uint32_t stage;       /* the stage running, STAGE_DONE once every stage has run or faulted */
	uint32_t vtor;        /* VTOR as read back after pointing it at the RAM table */
	uint32_t faults;      /* faults taken */
	uint32_t fault_stage; /* the stage the first fault hit, 0 for none */
	uint32_t cfsr;        /* the first fault's CFSR, HFSR, BFAR, MMFAR and stacked PC */
	uint32_t hfsr;
	uint32_t bfar;
	uint32_t mmfar;
	uint32_t fault_pc;
	struct probe_region region[REGIONS]; /* [0] SRAM_0, [1] DTCM */
};

volatile struct probe g_probe;

/* The bytes contended for, each the first byte of a 64-bit word written whole before use, so its
 * ECC is defined whatever a reset left (boards/s32k358frdm/reset.S says why stores narrower than
 * 64 bits need that). SRAM_0's is in .bss; DTCM's sits 32 KB in, above what a J-Link connect fills
 * ([ST0]), so a read after the run sees the probe's value, inside the 128 KB DTCMCR reports. */
static uint64_t sram_cell __attribute__((aligned(8)));
#define DTCM_CELL ((volatile uint64_t *)0x20008000u)

/* The RAM vector table: startup.c's, with HardFault and SysTick replaced. NUMBER_OF_INT_VECTORS is
 * every slot, the 16 system ones included ([HAL] S32K358_COMMON.h:148: 249). VTOR wants the table
 * aligned to its size rounded up to a power of two ([ARM]): 249 words -> 1 KB. */
#define RAM_VECTORS 256u
static uint32_t ram_vectors[RAM_VECTORS] __attribute__((aligned(1024)));
_Static_assert(NUMBER_OF_INT_VECTORS <= RAM_VECTORS, "the RAM vector table is too small for the part");

/* what the SysTick contender works on */
static volatile uint8_t *volatile g_contended;
static volatile uint32_t g_ticks;
static volatile uint32_t g_in_window;
static volatile uint32_t g_region;

/* LDREXB, `spin` turns of a register-only loop, STREXB of the value + 1. One asm block, so the
 * compiler puts nothing (a spill, a store) between the two exclusives. spin >= 1. */
static inline uint32_t excl_increment(volatile uint8_t *cell, uint32_t spin) {
	uint32_t v, t, st;
	__asm__ volatile("ldrexb %[v], [%[a]]\n"
	                 "1:\tsubs %[n], %[n], #1\n\t"
	                 "bne 1b\n\t"
	                 "add %[t], %[v], #1\n\t"
	                 "strexb %[st], %[t], [%[a]]"
	                 : [v] "=&r"(v), [t] "=&r"(t), [st] "=&r"(st), [n] "+r"(spin)
	                 : [a] "r"(cell)
	                 : "cc", "memory");
	return st;
}

/* LDREXB, CLREX, STREXB of the value + 1: the status STREXB gives once CLREX has run */
static inline uint32_t excl_after_clrex(volatile uint8_t *cell) {
	uint32_t v, t, st;
	__asm__ volatile("ldrexb %[v], [%[a]]\n\t"
	                 "clrex\n\t"
	                 "add %[t], %[v], #1\n\t"
	                 "strexb %[st], %[t], [%[a]]"
	                 : [v] "=&r"(v), [t] "=&r"(t), [st] "=&r"(st)
	                 : [a] "r"(cell)
	                 : "cc", "memory");
	return st;
}

/* SysTick: a plain read-modify-write of the contended byte, which an exception cannot interleave
 * with on this core */
static void probe_systick(void) {
	volatile uint8_t *c = g_contended;
	*c = (uint8_t)(*c + 1u);
	g_ticks++;
	if (g_in_window) g_probe.region[g_region].window++;
}

static void probe_resume(void);

/* The HardFault handler's C half: the first fault's registers, then the return redirected to
 * probe_resume in thread mode. frame is the basic exception frame, R0-R3, R12, LR, the return
 * address and xPSR ([ARM]); exc_return the handler's LR. A fault taken in handler mode (the
 * contender itself) is recorded and stops here, where a debugger finds it. */
__attribute__((used)) void probe_fault(uint32_t *frame, uint32_t exc_return) {
	g_probe.faults++;
	if (g_probe.fault_stage == 0u) {
		g_probe.fault_stage = g_probe.stage;
		g_probe.cfsr = SCB->CFSR;
		g_probe.hfsr = SCB->HFSR;
		g_probe.bfar = SCB->BFAR;
		g_probe.mmfar = SCB->MMFAR;
		g_probe.fault_pc = frame[6];
	}
	/* write-one-to-clear ([CMSIS] SCB CFSR/HFSR), so a later fault's bits are its own */
	SCB->CFSR = SCB->CFSR;
	SCB->HFSR = SCB->HFSR;
	if ((exc_return & 0x8u) == 0u) { /* EXC_RETURN bit 3 clear: back to handler mode */
		for (;;) {
		}
	}
	frame[6] = (uint32_t)&probe_resume & ~1u; /* the return address, Thumb bit clear */
	frame[7] = 1u << 24;                       /* xPSR: Thumb, no IT state */
}

/* HardFault: the frame is on whichever stack EXC_RETURN bit 2 names; LR is left as EXC_RETURN, so
 * probe_fault's return is the exception return */
__attribute__((naked)) static void probe_hardfault(void) {
	__asm__ volatile("tst lr, #4\n\t"
	                 "ite eq\n\t"
	                 "mrseq r0, msp\n\t"
	                 "mrsne r0, psp\n\t"
	                 "mov r1, lr\n\t"
	                 "b probe_fault");
}

static void systick_off(void) {
	SysTick->CTRL = 0u;
	g_in_window = 0u;
}

/* stage 3: the contended increments, checked a chunk at a time with interrupts masked */
static void contend(uint32_t r, volatile uint8_t *cell) {
	volatile struct probe_region *pr = &g_probe.region[r];
	uint32_t spin = 1u;
	g_contended = cell;
	g_region = r;
	g_ticks = 0u;
	SysTick->LOAD = PROBE_TICK - 1u;
	SysTick->VAL = 0u;
	SysTick->CTRL = SysTick_CTRL_CLKSOURCE_Msk | SysTick_CTRL_TICKINT_Msk | SysTick_CTRL_ENABLE_Msk;
	for (uint32_t chunk = 0u; chunk < PROBE_CHUNKS && !pr->stuck; chunk++) {
		__disable_irq();
		uint8_t base = *cell;
		uint32_t t0 = g_ticks;
		__enable_irq();
		uint32_t done = 0u;
		for (; done < PROBE_CHUNK; done++) {
			uint32_t refused_in_a_row = 0u;
			uint32_t st;
			do {
				g_in_window = 1u;
				st = excl_increment(cell, spin);
				g_in_window = 0u;
				spin = spin % PROBE_SPIN_MAX + 1u;
				if (st == 1u) {
					pr->refused++;
				} else if (st != 0u) {
					pr->other++;
				}
			} while (st != 0u && ++refused_in_a_row < PROBE_RETRY_MAX);
			if (st != 0u) {
				pr->stuck = 1u;
				break;
			}
			pr->ok++;
		}
		/* a stuck chunk spent up to PROBE_RETRY_MAX tries: thousands of ticks, past what one
		 * byte can account for */
		if (pr->stuck) break;
		__disable_irq();
		uint8_t now = *cell;
		uint32_t t1 = g_ticks;
		__enable_irq();
		/* what the byte should hold against what it holds; under 256 increments in all, so the
		 * difference is exact as a signed byte */
		int8_t diff = (int8_t)(uint8_t)(base + done + (t1 - t0) - now);
		if (diff > 0) {
			pr->lost += (uint32_t)diff;
		} else {
			pr->extra += (uint32_t)-diff;
		}
	}
	systick_off();
	__disable_irq();
	pr->ticks = g_ticks;
}

static volatile uint8_t *region_cell(uint32_t r) {
	volatile uint64_t *word = r == REGION_SRAM ? (volatile uint64_t *)&sram_cell : DTCM_CELL;
	*word = 0u; /* the whole word first: STRD */
	return (volatile uint8_t *)word;
}

/* every stage of every region from `first` on; reached from excl_probe_main and, after a fault,
 * from probe_resume with the next region */
static void run_from(uint32_t first) {
	for (uint32_t r = first; r < REGIONS; r++) {
		volatile uint8_t *cell = region_cell(r);
		g_probe.stage = STAGE(r, 0u);
		g_probe.region[r].single = excl_increment(cell, 1u);
		g_probe.stage = STAGE(r, 1u);
		g_probe.region[r].after_clrex = excl_after_clrex(cell);
		g_probe.stage = STAGE(r, 2u);
		contend(r, cell);
	}
	g_probe.stage = STAGE_DONE;
	/* D16: green when no stage faulted, red when one did */
	board_led_set(0, g_probe.faults == 0u ? 2 : 1);
	for (;;) {
	}
}

/* where a fault in thread mode returns to: the contender stopped, the region that faulted left
 * behind */
static void probe_resume(void) {
	systick_off();
	__disable_irq();
	uint32_t stage = g_probe.stage;
	run_from(stage >= STAGE(0u, 0u) && stage < STAGE_DONE ? (stage - 1u) / 3u + 1u : REGIONS);
}

void excl_probe_main(void) {
	for (uint32_t r = 0u; r < REGIONS; r++) {
		g_probe.region[r].single = NOT_RUN;
		g_probe.region[r].after_clrex = NOT_RUN;
	}
	board_clock_init(); /* the conditions every later image runs under: 240 MHz, I-cache on */
	const uint32_t *flash_vectors = (const uint32_t *)SCB->VTOR; /* reset.S: __vector_table */
	for (uint32_t i = 0u; i < NUMBER_OF_INT_VECTORS; i++) ram_vectors[i] = flash_vectors[i];
	ram_vectors[3] = (uint32_t)&probe_hardfault;
	ram_vectors[15] = (uint32_t)&probe_systick;
	__DSB();
	SCB->VTOR = (uint32_t)ram_vectors;
	__DSB();
	__ISB();
	g_probe.vtor = SCB->VTOR;
	g_probe.magic = PROBE_MAGIC;
	run_from(REGION_SRAM);
}
