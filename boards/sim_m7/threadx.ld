/* The simulated board's ThreadX image: boards/h723/threadx.ld's layout and sizes on QEMU's
 * mps2-an500 — the 768 KB below the journal at 0 (RAM standing in for flash, flash_sim.c) and 128 KB of the
 * machine's data RAM, so an image that would not fit the H723 does not link here either. A [boot]
 * node's application is linked at its slot by boot/boot.mk, as on the boards. */
MEMORY
{
  RAM   (wx) : ORIGIN = 0x20000000, LENGTH = 0x00020000
  FLASH (rx) : ORIGIN = DEFINED(__flash_base__) ? __flash_base__ : 0x00000000,
               LENGTH = DEFINED(__flash_len__)  ? __flash_len__  : 0x000C0000
}

__STACKSIZE__ = 1024;
__STACKSIZE_PROCESS__ = 0;
__HEAPSIZE__ = 0;   /* no runtime heap (AGENTS.md hard invariant) — ThreadX uses static memory */

SECTIONS
{
  .vectors :
  {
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

  __RAM_segment_used_end__ = .; /* ThreadX first_unused_memory — captured while . is in RAM */
}
