/* FRDM-A-S32K358, CM7_2 (the satellite core): the ThreadX image's linker script (plan D3), in the
 * section layout the ThreadX bring-up triad reads (threadx.ld, CM7_0's).
 *
 * FLASH: CM7_2's half of code-flash block 0, 0x00480000-0x004FFFFF, the vector table first: CM7_0
 * hands its address to MC_ME (board_core2_start), and CM7_2 takes its stack and entry from it. No
 * IVT: the one at 0x00400000, in CM7_0's image, boots CM7_0 alone, and both images are flashed
 * together (scripts/jlink.sh flash <cm7_0.elf> <cm7_2.elf>).
 *
 * RAM: SRAM_1, 0x20440000-0x2047FFFF, whole. CM7_0's reset.S has initialised its ECC with the rest
 * of SRAM after a destructive reset, and a functional reset keeps it, so CM7_2's entry (reset.S
 * built with BOARD_SATELLITE, the reset slot of vectors_s32k358.S) fills this core's TCMs and no
 * SRAM. SRAM_2 (0x20480000) is the shared window, claimed by neither image's linker (xcore.h). */
ENTRY(board_reset_entry)

MEMORY
{
  FLASH (rx)  : ORIGIN = 0x00480000, LENGTH = 512K
  RAM   (rwx) : ORIGIN = 0x20440000, LENGTH = 256K
}

__STACKSIZE__ = 2048; /* the system stack: the generated boot, then every ISR */
__STACKSIZE_PROCESS__ = 0;
__HEAPSIZE__ = 0;   /* no runtime heap (AGENTS.md hard invariant) — ThreadX uses static memory */

SECTIONS
{
  .vectors :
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

ASSERT(__vector_table == 0x00480000, "threadx_cm7_2.ld: the vector table is the first thing in CM7_2's flash")
