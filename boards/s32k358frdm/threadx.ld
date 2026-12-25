/* FRDM-A-S32K358, CM7_0 (the lockstep pair): the ThreadX image's linker script. bare.ld's memory
 * map and its reasons (the IVT first, where SBAF looks; RAM above what a J-Link connect fills;
 * CM7_2's flash and SRAM_1 and the shared window left alone), in the section layout the ThreadX
 * bring-up triad reads (boards/h723/threadx.ld: crt0.S, the vector table, tx_initialize_low_level.S
 * need __stack_end__, __data_*, __bss_* and __RAM_segment_used_end__).
 *
 * reset.S runs first here too (the reset slot of vectors_s32k358.S): it reads _estack,
 * __vector_table, the __ecc_* bounds and the boot snapshot's .noinit globals. After a functional
 * reset its ECC init covers the whole RAM region, so everything crt0.S then writes a byte at a
 * time (.data, with board.c's .ramfunc inside it, and .bss) and every stack lies inside it. */
ENTRY(board_reset_entry)

MEMORY
{
  /* a [boot] node's application (boot/boot.mk) is linked into its slot: the vector table at
   * bootmap.h's APP_VECTORS, no IVT (ivt.S) */
  FLASH (rx)  : ORIGIN = DEFINED(__flash_base__) ? __flash_base__ : 0x00400000,
                LENGTH = DEFINED(__flash_len__)  ? __flash_len__  : 512K
  RAM   (rwx) : ORIGIN = 0x20404000, LENGTH = 240K
}

__STACKSIZE__ = 2048; /* the system stack: main.v's board bring-up, then every ISR */
__STACKSIZE_PROCESS__ = 0;
__HEAPSIZE__ = 0;   /* no runtime heap (AGENTS.md hard invariant) — ThreadX uses static memory */

/* SRAM_0..2, as bare.ld states them */
__ecc_sram_start = 0x20400000;
__ecc_sram_end   = 0x204C0000;
__ecc_partial_start = ORIGIN(RAM);
__ecc_partial_end   = ORIGIN(RAM) + LENGTH(RAM);

SECTIONS
{
  .ivt : { KEEP(*(.ivt)) } > FLASH

  .vectors : ALIGN(1024)
  {
    __vector_table = .;
    KEEP(*(.vectors .vectors.*))
  } > FLASH

	.text :
	{
		*(.text*)

		KEEP(*(.init))
		KEEP(*(.fini))

		/* .ctors */
		*crtbegin.o(.ctors)
		*crtbegin?.o(.ctors)
		*(EXCLUDE_FILE(*crtend?.o *crtend.o) .ctors)
    __ctors_start__ = ALIGN(4);
		*(SORT(.ctors.*))
		*(.ctors)
    __ctors_end__ = ALIGN(4);

		/* .dtors */
		*crtbegin.o(.dtors)
		*crtbegin?.o(.dtors)
		*(EXCLUDE_FILE(*crtend?.o *crtend.o) .dtors)
    __dtors_start__ = ALIGN(4);
		*(SORT(.dtors.*))
		*(.dtors)
    __dtors_end__ = ALIGN(4);

		*(.rodata*)

		KEEP(*(.eh_frame*))
	} > FLASH

	.ARM.extab :
	{
		*(.ARM.extab* .gnu.linkonce.armextab.*)
	} > FLASH

	__exidx_start = .;
	.ARM.exidx :
	{
		*(.ARM.exidx* .gnu.linkonce.armexidx.*)
	} > FLASH
	__exidx_end = .;

	__data_load_start__ = ALIGN (4);

	.data : AT (__data_load_start__)
	{
		__data_start__ = .;

		/* code that must run from RAM (board.c's flash wait-state write): copied with .data. Nothing
		 * else in RAM may be executed, and these 256 bytes may not be written (mpu_map.h) */
		__ramfunc_start__ = .;
		*(.ramfunc .ramfunc.*)
		. = ALIGN(256);
		__ramfunc_end__ = .;

		*(vtable)
		*(.data*)

		. = ALIGN(4);
		/* preinit data */
		PROVIDE_HIDDEN (__preinit_array_start = .);
		KEEP(*(.preinit_array))
		PROVIDE_HIDDEN (__preinit_array_end = .);

		. = ALIGN(4);
		/* init data */
		PROVIDE_HIDDEN (__init_array_start = .);
		KEEP(*(SORT(.init_array.*)))
		KEEP(*(.init_array))
		PROVIDE_HIDDEN (__init_array_end = .);

		. = ALIGN(4);
		/* finit data */
		PROVIDE_HIDDEN (__fini_array_start = .);
		KEEP(*(SORT(.fini_array.*)))
		KEEP(*(.fini_array))
		PROVIDE_HIDDEN (__fini_array_end = .);

		KEEP(*(.jcr*))
		. = ALIGN(4);
		/* All data end */

    __data_end__ = .;

	} > RAM

	/* What the startup zeroes: each application thread's memory, in an area of its own
	 * (gen/app_mem.ld, docs/memory-protection.md "Application memory"), then everything else. */
	.bss_start :
	{
		. = ALIGN(4);
		__bss_start__ = .;
	} > RAM

	INCLUDE app_mem.ld

	.bss :
	{
		*(.bss*)
		*(COMMON)
		. = ALIGN(4);
		__bss_end__ = .;

	} > RAM

  /* What reset.S stores before the C runtime starts (the boot snapshot): neither copied nor
   * zeroed by crt0.S. */
  .noinit (NOLOAD) : ALIGN(4)
  {
    KEEP(*(.noinit .noinit.*))
  } > RAM

	.heap (COPY):
	{
    __heap_start__ = ALIGN(4);
    *(.heap)
    . = ALIGN(. + __HEAPSIZE__, 4);
    __heap_end__ = ALIGN(4);
	} > RAM

  /* 8-byte aligned so the initial MSP (= __stack_end__, loaded by _start) meets the
     AAPCS 8-byte stack alignment the hard-float ABI requires. */
  .stack ALIGN(128) (NOLOAD) :
  {
    __stack_start__ = .; /* 128 bytes nothing may write: the guard, MPU_GUARD (mpu.h) */
    *(.stack)
    . = ALIGN(. + 128 + __STACKSIZE__, 8);
    __stack_end__ = ALIGN(8);
  } > RAM

  __RAM_segment_used_end__ = .; /* ThreadX first_unused_memory */
}

/* reset.S's name for the initial stack pointer */
_estack = __stack_end__;

ASSERT(SIZEOF(.ivt) == 0 || ADDR(.ivt) == 0x00400000, "threadx.ld: the IVT must sit at 0x00400000, where SBAF looks")
ASSERT(SIZEOF(.ivt) == (DEFINED(__flash_base__) ? 0 : 256), "threadx.ld: the IVT is 256 bytes, and absent from an image linked into a boot manager's slot")
ASSERT(__ramfunc_start__ % 256 == 0 && __ramfunc_end__ - __ramfunc_start__ == 256,
       "threadx.ld: the code that runs from RAM is one MPU region of 256 bytes (mpu_map.h)")
ASSERT(__vector_table % 1024 == 0, "threadx.ld: VTOR needs the vector table 1 KB aligned")
ASSERT(__data_load_start__ + SIZEOF(.data) <= ORIGIN(FLASH) + LENGTH(FLASH), "threadx.ld: .data's initial values run past the flash region (a [boot] node's application slot)")
ASSERT(__ecc_partial_start % 8 == 0 && __ecc_partial_end % 8 == 0, "threadx.ld: the ECC init stores 8 bytes at a time")
ASSERT(__RAM_segment_used_end__ <= __ecc_partial_end, "threadx.ld: the image's RAM must lie inside what a functional reset's ECC init covers")
