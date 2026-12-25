/* Minimal Cortex-M startup (M7 and M4F) — vector table + reset.
 * No ST startup file, no CMSIS: init memory and jump to the V main loop. */
#include "mpu.h"
#include <stdint.h>

extern uint32_t _sidata, _sdata, _edata, _sbss, _ebss, _estack;
/* BOARD_ENTRY defaults to blob_entry, the V image's exported entry (main.v), NOT V's
 * `int main(int,char**)` wrapper — that wrapper runs _vinit (arg/global setup for a
 * hosted OS) and pulls in the heap runtime, which faults bare-metal. A plain-C image
 * (e.g. the CM4 heartbeat) overrides with -DBOARD_ENTRY=<fn>. */
#ifndef BOARD_ENTRY
#define BOARD_ENTRY blob_entry
#endif
extern void BOARD_ENTRY(void);

/* A processor fault, or an interrupt nobody handles: recorded, and the ECU restarts (crash.c). A jump
 * that touches no stack, so crash_entry finds what the processor pushed. */
__attribute__((naked)) void Default_Handler(void) {
	__asm__ volatile("b crash_entry");
}

void Reset_Handler(void) {
	/* -mfloat-abi=hard: enable the FPU (CPACR CP10/CP11 full) — same on M7 and M4F. */
	*(volatile uint32_t *)0xE000ED88u |= (0xFu << 20);
	__asm__ volatile("dsb");
	__asm__ volatile("isb");

	/* .data: copy initializers from flash (LMA) to RAM (VMA). */
	uint32_t *src = &_sidata, *dst = &_sdata;
	while (dst < &_edata) {
		*dst++ = *src++;
	}
	/* .bss: zero. */
	for (dst = &_sbss; dst < &_ebss;) {
		*dst++ = 0;
	}

#ifndef BOARD_BOOT_IMAGE
	mpu_start(); /* memory protection from here on; a bootloader runs without (mpu.h) */
#endif
	BOARD_ENTRY();
	for (;;) {
	}
}

/* Vector table: initial SP + the 15 system exceptions + EVERY interrupt line the part has,
 * all on Default_Handler. The FDCAN driver is polled (blob_can_recv drains the Rx FIFO), so no
 * peripheral IRQ is armed — but the table still spans the part's full range, so a line that
 * does fire lands here rather than on whatever follows the table. VECTOR_IRQS is the part's
 * highest IRQn + 1, checked against the part's IRQn_Type enum by tools/vectab/vectab_test.v
 * (the CMSIS device header's for an STM32, hal_nxp's S32K358_COMMON.h for the S32K358). */
#if defined(STM32H723xx) || defined(STM32H725xx) || defined(STM32H730xx) || defined(STM32H733xx) || defined(STM32H735xx)
#define VECTOR_IRQS 163 /* RM0468: IRQ0..IRQ162 (TIM24) */
#elif defined(STM32H745xx) || defined(STM32H755xx)
#define VECTOR_IRQS 150 /* RM0399: IRQ0..IRQ149 (WAKEUP_PIN) */
#elif defined(MPS2_AN500)
#define VECTOR_IRQS 32 /* QEMU hw/arm/mps2.c: IRQ0..IRQ31 (boards/sim_m7/mps2_an500.h) */
#elif defined(S32K358)
#define VECTOR_IRQS 233 /* hal_nxp S32K358_COMMON.h: IRQ0..IRQ232 (GMAC0_SIUC), NUMBER_OF_INT_VECTORS 249 */
#else
#error "startup.c: no VECTOR_IRQS for this part — add it from the IRQn_Type enum of the part's device header"
#endif

/* A board whose bare images do take an interrupt names it: BOARD_BARE_IRQS(X) in its header, an
 * X(number, handler) per interrupt (boards/s32k358frdm/s32k358frdm.h: the doorbell between its two
 * cores). Those slots hold the handlers, and tools/vectab checks each against the part's header. */
#ifdef BOARD_BARE_IRQS
#define BARE_IRQ_DECL(n, handler) void handler(void);
BOARD_BARE_IRQS(BARE_IRQ_DECL)
#define BARE_IRQ_SLOT(n, handler) [16 + (n)] = handler,
#endif

/* The reset slot holds Reset_Handler, or the board's own pre-C entry when its board.mk defines
 * BOARD_RESET_ENTRY=<symbol>. The S32K358's (boards/s32k358frdm/reset.S) initialises the ECC of
 * SRAM and the TCMs with 64-bit stores before anything stores narrower, as RTD's startup does, and
 * then branches to Reset_Handler. It must be a Thumb function symbol, so the slot gets bit 0. */
#ifdef BOARD_RESET_ENTRY
extern void BOARD_RESET_ENTRY(void);
#define RESET_ENTRY BOARD_RESET_ENTRY
#else
#define RESET_ENTRY Reset_Handler
#endif

__attribute__((section(".isr_vector"), used)) void (*const g_pfnVectors[16 + VECTOR_IRQS])(void) = {
    (void (*)(void)) & _estack, /* 0x00 initial SP            */
    RESET_ENTRY,                /* 0x04 reset                 */
    Default_Handler,            /* NMI                        */
    Default_Handler,            /* HardFault                  */
    Default_Handler,            /* MemManage                  */
    Default_Handler,            /* BusFault                   */
    Default_Handler,            /* UsageFault                 */
    0, 0, 0, 0,                 /* reserved                   */
    Default_Handler,            /* SVCall                     */
    Default_Handler,            /* DebugMonitor               */
    0,                          /* reserved                   */
    Default_Handler,            /* PendSV                     */
    Default_Handler,            /* SysTick                    */
    [16 ... 16 + VECTOR_IRQS - 1] = Default_Handler,
#ifdef BOARD_BARE_IRQS
    BOARD_BARE_IRQS(BARE_IRQ_SLOT)
#endif
};
