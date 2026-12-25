/* BOARD_ENTRY: the C symbol crt0 jumps to after bss/data init. The hand-written examples
 * use plain main(); a loom2v-generated V image enters at blob_entry (override with
 * -DBOARD_ENTRY=blob_entry in the example Makefile). */
#ifndef BOARD_ENTRY
#define BOARD_ENTRY main
#endif
  .syntax	unified
  .section .init, "ax"
  .code 16
  .align 2
  .thumb_func

 .global _start
_start:
  CPSID   i
  ldr r1, =__stack_end__
  mov sp, r1

  /* Enable the FPU (CP10/CP11 full access) before any C runs. The hard-float ABI and
     the generated COM/DBC f64 path emit VFP instructions that UsageFault otherwise. */
  ldr r0, =0xE000ED88
  ldr r1, [r0]
  orr r1, r1, #(0xF << 20)
  str r1, [r0]
  dsb
  isb

  /* Copy initialised sections into RAM if required. */
  ldr r0, =__data_load_start__
  ldr r1, =__data_start__
  ldr r2, =__data_end__
  bl crt0_memory_copy

  /* Zero bss. */
  ldr r0, =__bss_start__
  ldr r1, =__bss_end__
  mov r2, #0
  bl crt0_memory_set

  /* Memory protection from here on (mpu.c). Not in a bootloader, which writes the application's
     flash and starts it with the MPU off, as after a reset. */
#ifndef BOARD_BOOT_IMAGE
  bl mpu_start
#endif

  /* No heap setup: __HEAPSIZE__ = 0 (no runtime heap; ThreadX uses static memory). */

  /* constructors in case of using C++ */
  ldr r0, =__ctors_start__
  ldr r1, =__ctors_end__
crt0_ctor_loop:
  cmp r0, r1
  beq crt0_ctor_end
  ldr r2, [r0]
  add r0, #4
  push {r0-r1}
  blx r2
  pop {r0-r1}
  b crt0_ctor_loop
crt0_ctor_end:

  /* Setup call frame for main() */
  mov r0, #0
  mov lr, r0
  mov r12, sp

start:
  /* Jump to main() */
  mov r0, #0
  mov r1, #0
  ldr r2, =BOARD_ENTRY
  blx r2
  /*  when main returns, loop forever. */
crt0_exit_loop:
  b crt0_exit_loop

  /* Startup helper functions. */

crt0_memory_copy:
  cmp r1, r2
  beq memory_copy_done   /* dest range empty (no initialised .data) -> nothing to copy */
  cmp r0, r1
  beq memory_copy_done   /* load addr == dest -> already in place */
memory_copy_loop:
  ldrb r3, [r0]
  add r0, r0, #1
  strb r3, [r1]
  add r1, r1, #1
  cmp r1, r2
  bne memory_copy_loop
memory_copy_done:
  bx lr

crt0_memory_set:
  cmp r0, r1
  beq memory_set_done
  strb r2, [r0]
  add r0, r0, #1
  b crt0_memory_set
memory_set_done:
  bx lr

  /* Setup attibutes of stack and heap sections so they don't take up room in the elf file */
  .section .stack, "wa", %nobits
  .section .stack_process, "wa", %nobits
  .section .heap, "wa", %nobits
