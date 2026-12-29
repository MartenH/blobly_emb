/* STM32H755 (CM7, flash bank 1)IG: 1 MB flash @ 0x08000000, 128 KB DTCM @ 0x20000000.
 * The minimal bare-metal script. The FDCAN message RAM (SRAMCAN) is a fixed
 * peripheral address the driver writes directly, so it is NOT placed here — this
 * script only covers our code (flash) and .data/.bss/stack (DTCM). */
ENTRY(Reset_Handler)

/* The bootloader (boot/boot.mk) passes -Wl,--defsym,__flash_len__=<BOOT_SIZE> so the linker
 * ENFORCES the boot/app boundary: a boot that outgrows its sector fails to link instead of
 * overflowing into APP_BASE when flashed. Standalone bare apps omit it and get the full 1 MB. */

MEMORY
{
    FLASH (rx) : ORIGIN = 0x08000000,
                 LENGTH = DEFINED(__flash_len__) ? __flash_len__ : 1024K
    RAM  (rwx) : ORIGIN = 0x20000000, LENGTH = 128K
    D2SRAM (wx) : ORIGIN = 0x30000000, LENGTH = 0x00008000   /* D2 SRAM3: DMA-reachable, clear of the CM4 AMP image's SRAM1 (codex emb#152) */
}

_estack = ORIGIN(RAM) + LENGTH(RAM);

SECTIONS
{
    .isr_vector : { KEEP(*(.isr_vector)) } > FLASH

    .text : {
        *(.text*)
        *(.rodata*)
        . = ALIGN(4);
    } > FLASH

    /* libgcc/newlib unwinding tables — keep the linker happy, never used. */
    .ARM.exidx : { *(.ARM.exidx*) } > FLASH

    _sidata = LOADADDR(.data);
    .data : {
        . = ALIGN(4);
        _sdata = .;
        *(.data*)
        . = ALIGN(4);
        _edata = .;
    } > RAM AT> FLASH

    /* What the startup zeroes: each application thread's memory, in an area of its own
     * (gen/app_mem.ld, docs/memory-protection.md "Application memory"), then everything else. */
    .bss_start : {
        . = ALIGN(4);
        _sbss = .;
    } > RAM

    INCLUDE app_mem.ld

    .bss : {
        *(.bss*)
        *(COMMON)
        . = ALIGN(4);
        _ebss = .;
    } > RAM

    /* remaining DTCM is heap/stack headroom */
    . = ALIGN(8);
    PROVIDE(end = .);   /* newlib _sbrk uses `end` if malloc is ever pulled in */
    __stack_start__ = .; /* the stack's low end, where mpu.c puts its guard */

    .dma_buf (NOLOAD) : {
        *(.dma_buf .dma_buf.*)   /* ADC/DMA latest-value buffers: DMA cannot reach DTCM */
    } > D2SRAM
}
