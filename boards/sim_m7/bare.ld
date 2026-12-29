/* The simulated board's bare image (the boot manager): code at 0, 128 KB of data RAM, as
 * threadx.ld. boot/boot.mk passes __flash_len__, the boot sector's size. */
ENTRY(Reset_Handler)

MEMORY
{
    FLASH (rx) : ORIGIN = 0x00000000,
                 LENGTH = DEFINED(__flash_len__) ? __flash_len__ : 768K
    RAM  (rwx) : ORIGIN = 0x20000000, LENGTH = 128K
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

    . = ALIGN(8);
    PROVIDE(end = .);   /* newlib _sbrk uses `end` if malloc is ever pulled in */
    __stack_start__ = .; /* the stack's low end, where mpu.c puts its guard */
}
