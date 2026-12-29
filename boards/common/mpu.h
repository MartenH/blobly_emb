/* mpu.h — the memory map each image runs under (docs/memory-protection.md "The map"): what may be
 * executed, what may be written, and the guard under each stack. mpu.c programs it at the start.
 *
 * A board's mpu_map.h is a table of regions, lowest first: where two overlap, the later one decides.
 * What no region covers keeps the processor's default map, so a peripheral needs no row. A map that says
 * MPU_FENCE closes it instead, to the platform too: what the table lists is all that core can reach. No map
 * holds for the processor's own registers (SysTick, the interrupt controller, the MPU itself). */
#ifndef BLOBLY_MPU_H
#define BLOBLY_MPU_H

#include <stdint.h>

/* The part's MPU regions, stated by its board.mk like MCU_EXCLUSIVES (mcu_features.h). There is no
 * default, and mpu.c holds the statement against the processor at every start. The Linux board has none:
 * its page tables do this (boards/linux/board.c). */
#if !defined(BLOB_LINUX) && (!defined(MCU_MPU_REGIONS) || (MCU_MPU_REGIONS != 8 && MCU_MPU_REGIONS != 16))
#error "MCU_MPU_REGIONS is 8 or 16: set it in the board's board.mk (boards/common/mpu.h)"
#endif

struct mpu_region {
	uint32_t base; /* a multiple of the size */
	uint32_t rasr;
};

/* 2^n bytes, n = 5 (32 bytes) .. 32 (4 GB) */
#define MPU_SIZE(n) ((((uint32_t)(n) - 1u) << 1) | 1u)
#define MPU_256B MPU_SIZE(8)
#define MPU_16KB MPU_SIZE(14)
#define MPU_32KB MPU_SIZE(15)
#define MPU_64KB MPU_SIZE(16)
#define MPU_128KB MPU_SIZE(17)
#define MPU_256KB MPU_SIZE(18)
#define MPU_512KB MPU_SIZE(19)
#define MPU_1MB MPU_SIZE(20)
#define MPU_2MB MPU_SIZE(21)
#define MPU_512MB MPU_SIZE(29)
#define MPU_4GB MPU_SIZE(32)

/* a region is eight equal parts, and leaves out those whose bit is set (bit 0 the lowest). From 256 bytes on */
#define MPU_WITHOUT(parts) ((uint32_t)(parts) << 8)

/* what an access may do. Application code runs without privileges (app_call.c) and gets the second half
 * of each line; the platform has privileges and gets the first */
#define MPU_CLOSED ((1u << 28) | (0u << 24)) /* no access at all */
#define MPU_DATA ((1u << 28) | (1u << 24))   /* read and write, never executed; the application: nothing */
#define MPU_APP ((1u << 28) | (3u << 24))    /* read and write, never executed; the application too */
#define MPU_CONST ((1u << 28) | (5u << 24))  /* read only, never executed; the application: nothing */
#define MPU_CODE (6u << 24)                  /* read only, executed; the application too */

/* the memory type, the one the default map has at that address: the map changes what an access may do,
 * never how it is done */
#define MPU_WT (1u << 17)               /* normal, write-through: 0x00000000, 0x80000000 */
#define MPU_WB ((1u << 19) | (3u << 16)) /* normal, write-back: 0x20000000, 0x60000000 */
#define MPU_DEV (1u << 16)              /* device: the peripherals, 0x40000000 */

/* The guard under a stack: the first 128 aligned bytes of it may be read (the shell's high-water mark)
 * and not written. A frame larger than that can still step over it. */
#define MPU_GUARD 128u
/* what a thread's stack is enlarged by, so the guard takes none of the room it had: the guard, and what
 * aligning it can lose at the buffer's low end */
#define MPU_GUARD_ROOM (2u * MPU_GUARD)
#define MPU_GUARD_AT(low) (((uint32_t)(low) + MPU_GUARD - 1u) & ~(MPU_GUARD - 1u))

/* mpu_start(): the board's map and the guard under the main stack, called by crt0.S and startup.c once
 * memory is initialised. Every image but a bootloader's, which writes the application's flash and
 * starts it with the MPU off, as after a reset. */
void mpu_start(void);

/* mpu_thread(): the thread about to run, by the low end of its stack: the guard moves there. */
void mpu_thread(const void *stack_low);

/* An application thread's memory (gen_app.v): the one place its FBs' code may write. Four words, in
 * storage the generated code reserves. */
struct app_area {
	uint32_t rbar; /* the region that opens it, as the MPU's two registers take it */
	uint32_t rasr;
	uint32_t top; /* where the application's stack starts, which grows down to the area's low end */
	uint32_t sp;  /* the platform's stack pointer while application code runs, else 0 */
};

/* the running thread's, 0 where it has none (tx_switch.c) */
extern struct app_area *g_app_now;

/* mpu_area(): fills in the region over `len` bytes at `base`, which gen/app_mem.ld placed so that one can
 * open them and no others. */
void mpu_area(struct app_area *a, uint32_t base, uint32_t len);
/* mpu_app(): opens that region for the thread that runs, in place of the last thread's. */
void mpu_app(const struct app_area *a);
/* app_thread(): the thread about to run, by its application memory. */
void app_thread(struct app_area *a);

#endif
