/* mps2_an500.h — what the simulated board uses of QEMU's `mps2-an500` machine (Arm application note
 * AN500, a Cortex-M7 on the MPS2 board; QEMU hw/arm/mps2.c). */
#ifndef BLOBLY_MPS2_AN500_H
#define BLOBLY_MPS2_AN500_H

#include <stdint.h>

/* the interrupt lines the machine wires (QEMU gives the AN500 32), and the tick, which CMSIS names */
typedef enum {
	SysTick_IRQn = -1,
	UARTRX0_IRQn = 0,
	UARTTX0_IRQn = 1,
	UARTRX1_IRQn = 2,
	UARTTX1_IRQn = 3,
	UARTRX2_IRQn = 4,
	UARTTX2_IRQn = 5,
	SPARE31_IRQn = 31
} IRQn_Type;

/* the core as QEMU has it, for core_cm7.h (board_mcu.h) */
#define __CM7_REV 0x0000U
#define __FPU_PRESENT 1U
#define __FPU_DP 1U
#define __MPU_PRESENT 1U
#define __NVIC_PRIO_BITS 8U
#define __Vendor_SysTickConfig 0U

/* CMSDK APB UART: one byte in each direction; QEMU holds the sender while RXFULL is set, so none is
 * lost however slowly it is read */
typedef struct {
	volatile uint32_t DATA;
	volatile uint32_t STATE;   /* bit 0 TXFULL, bit 1 RXFULL */
	volatile uint32_t CTRL;    /* bit 0 TX enable, 1 RX enable, 2 TX interrupt, 3 RX interrupt */
	volatile uint32_t INT;     /* write 1 to clear: bit 0 TX, 1 RX */
	volatile uint32_t BAUDDIV; /* >= 16, or the UART is off */
} sim_uart_t;

#define SIM_UART_TXFULL 1u
#define SIM_UART_RXFULL 2u
#define SIM_UART_INT_RX 2u
#define SIM_UART_CTRL_RXINT 8u

#define SIM_UARTS 3
/* CAN bus 0..2 -> UART 0..2, QEMU's first three -serial options */
static inline sim_uart_t *sim_uart(int bus) {
	return (sim_uart_t *)(uintptr_t)(0x40004000u + 0x1000u * (uint32_t)bus);
}

/* FPGAIO COUNTER: 25 MHz, free running, 32 bits (171 s); board.mk names it to the trace */
#define SIM_COUNTER (*(volatile uint32_t *)0x40028018u)
#define SIM_COUNTER_MHZ 25u

#endif
