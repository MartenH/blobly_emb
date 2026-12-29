/* FRDM-A-S32K358, CM7_0 (the lockstep pair): the bare-metal image's linker script (plan D3).
 *
 * FLASH: CM7_0's half of code-flash block 0, 0x00400000-0x0047FFFF. The IVT first, at the address
 * SBAF searches; the vector table after it on a 1 KB boundary (VTOR needs the table's size rounded
 * up to a power of two: 16 + 233 vectors, 996 bytes); then code and constants. 0x00480000 up is
 * kept for CM7_2's image, and the SBAF/HSE reserve lies above block 0 wherever it is (plan §2.2).
 *
 * RAM: SRAM_0 from 0x20404000 to its end, 0x20440000. The first 16 KB of SRAM_0, ITCM and DTCM
 * are left alone: a J-Link connect fills them with 0xDEADBEEF ([SKB], plan §2.1), so nothing the
 * image keeps may live there. SRAM_1 (0x20440000) is CM7_2's and SRAM_2 (0x20480000) the shared
 * window's (plan D3).
 *
 * reset.S's ECC init reads the __ecc_* symbols below: the whole of SRAM_0..2 after a destructive
 * reset, [__ecc_partial_start, __ecc_partial_end) after a functional one, both 8-byte aligned. The
 * partial range is the whole RAM region: everything Reset_Handler writes (.ramfunc and .data
 * copied, .bss zeroed, with 32-bit stores), reset.S's snapshot and the stack. */
ENTRY(board_reset_entry)

MEMORY
{
    /* the boot manager (boot/boot.mk) passes bootmap.h's BOOT_SIZE, so it cannot outgrow its region */
    FLASH (rx)  : ORIGIN = 0x00400000, LENGTH = DEFINED(__flash_len__) ? __flash_len__ : 512K
    RAM   (rwx) : ORIGIN = 0x20404000, LENGTH = 240K
}

_estack = ORIGIN(RAM) + LENGTH(RAM);

/* SRAM_0..2, 3 x 256 KB, 0x20400000-0x204BFFFF: RTD 3.0.0's memory map and the bounds of its
 * power-on ECC init ([RTD] linker_flash_s32k358.ld:36-38, :269-270). The TCMs' sizes are read
 * from ITCMCR/DTCMCR at run time (reset.S). */
__ecc_sram_start = 0x20400000;
__ecc_sram_end   = 0x204C0000;

SECTIONS
{
    .ivt : { KEEP(*(.ivt)) } > FLASH

    .isr_vector : ALIGN(1024) {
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

    /* Code that must run from RAM (board.c's flash wait-state write), then the initialised data.
     * Reset_Handler copies one range, _sidata to [_sdata, _edata), so the two sections lie back
     * to back in flash as in RAM (asserted below). */
    _sidata = LOADADDR(.ramfunc);
    .ramfunc : ALIGN(256) {
        _sdata = .;
        __ramfunc_start__ = .;   /* 256 bytes: the only RAM that may be executed (mpu_map.h) */
        *(.ramfunc .ramfunc.*)
        . = ALIGN(256);
        __ramfunc_end__ = .;
    } > RAM AT> FLASH

    .data : ALIGN(4) {
        *(.data*)
        . = ALIGN(4);
        _edata = .;
    } > RAM AT> FLASH

    /* What the startup zeroes: each application thread's memory, in an area of its own
     * (gen/app_mem.ld, docs/memory-protection.md "Application memory"), then everything else. */
    .bss_start (NOLOAD) : ALIGN(8) {
        _sbss = .;
    } > RAM

    INCLUDE app_mem.ld

    .bss (NOLOAD) : ALIGN(8) {
        *(.bss*)
        *(COMMON)
        . = ALIGN(4);
        _ebss = .;
    } > RAM

    /* What reset.S stores before the C runtime starts (the boot snapshot): neither copied nor
     * zeroed by Reset_Handler. */
    .noinit (NOLOAD) : ALIGN(4) {
        KEEP(*(.noinit .noinit.*))
    } > RAM

    /* the rest of RAM is stack headroom */
    . = ALIGN(8);
    PROVIDE(end = .);   /* newlib _sbrk uses `end` if malloc is ever pulled in */
    __stack_start__ = .; /* the stack's low end, where mpu.c puts its guard */
}

__ecc_partial_start = ORIGIN(RAM);
__ecc_partial_end   = _estack;

ASSERT(ADDR(.ivt) == 0x00400000, "bare.ld: the IVT must sit at 0x00400000, where SBAF looks")
ASSERT(SIZEOF(.ivt) == 256, "bare.ld: the IVT is 256 bytes")
ASSERT(__ramfunc_start__ % 256 == 0 && __ramfunc_end__ - __ramfunc_start__ == 256,
       "bare.ld: the code that runs from RAM is one MPU region of 256 bytes (mpu_map.h)")
ASSERT(__vector_table % 1024 == 0, "bare.ld: VTOR needs the vector table 1 KB aligned")
ASSERT(LOADADDR(.data) - LOADADDR(.ramfunc) == ADDR(.data) - ADDR(.ramfunc),
       "bare.ld: Reset_Handler copies .ramfunc and .data as one range")
ASSERT(__ecc_partial_start % 8 == 0 && __ecc_partial_end % 8 == 0, "bare.ld: the ECC init stores 8 bytes at a time")
ASSERT(ADDR(.ramfunc) >= __ecc_partial_start && ADDR(.noinit) + SIZEOF(.noinit) <= __ecc_partial_end,
       "bare.ld: what the C runtime writes and the boot snapshot must lie inside what a functional reset's ECC init covers")
