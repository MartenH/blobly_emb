/* FRDM-A-S32K358, CM7_2 (the satellite core): the bare-metal image's linker script (plan D3).
 *
 * FLASH: CM7_2's half of code-flash block 0, 0x00480000-0x004FFFFF, the vector table first: CM7_0
 * hands its address to MC_ME (board_core2_start), and CM7_2 takes its stack and entry from it. No
 * IVT: the one at 0x00400000, in CM7_0's image, boots CM7_0 alone, and both images are flashed
 * together (scripts/jlink.sh flash <cm7_0.elf> <cm7_2.elf>).
 *
 * RAM: SRAM_1, 0x20440000-0x2047FFFF, whole. CM7_0's reset.S has initialised its ECC with the rest
 * of SRAM after a destructive reset, and a functional reset keeps it, so CM7_2's entry initialises
 * no SRAM (reset.S). SRAM_2 (0x20480000) is the shared window, claimed by neither image's linker
 * (xcore.h). */
ENTRY(board_reset_entry)

MEMORY
{
    FLASH (rx)  : ORIGIN = 0x00480000, LENGTH = 512K
    RAM   (rwx) : ORIGIN = 0x20440000, LENGTH = 256K
}

_estack = ORIGIN(RAM) + LENGTH(RAM);

SECTIONS
{
    .isr_vector : {
        __vector_table = .;
        KEEP(*(.isr_vector))
    } > FLASH

    .text : {
        *(.text*)
        *(.rodata*)
        . = ALIGN(4);
    } > FLASH

    /* libgcc/newlib unwinding tables: keep the linker happy, never used. */
    .ARM.exidx : { *(.ARM.exidx*) } > FLASH

    /* Reset_Handler copies one range, _sidata to [_sdata, _edata), as in bare.ld. */
    _sidata = LOADADDR(.ramfunc);
    .ramfunc : ALIGN(4) {
        _sdata = .;
        *(.ramfunc .ramfunc.*)
        . = ALIGN(4);
    } > RAM AT> FLASH

    .data : ALIGN(4) {
        *(.data*)
        . = ALIGN(4);
        _edata = .;
    } > RAM AT> FLASH

    .bss (NOLOAD) : ALIGN(8) {
        _sbss = .;
        *(.bss*)
        *(COMMON)
        . = ALIGN(4);
        _ebss = .;
    } > RAM

    .noinit (NOLOAD) : ALIGN(4) {
        KEEP(*(.noinit .noinit.*))
    } > RAM

    /* the rest of RAM is stack headroom */
    . = ALIGN(8);
    PROVIDE(end = .);   /* newlib _sbrk uses `end` if malloc is ever pulled in */
}

ASSERT(__vector_table == 0x00480000, "bare_cm7_2.ld: the vector table is the first thing in CM7_2's flash")
ASSERT(LOADADDR(.data) - LOADADDR(.ramfunc) == ADDR(.data) - ADDR(.ramfunc),
       "bare_cm7_2.ld: Reset_Handler copies .ramfunc and .data as one range")
