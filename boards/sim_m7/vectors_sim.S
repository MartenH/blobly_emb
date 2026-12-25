/* boards/sim_m7/vectors_sim.S — the ThreadX vector table of the simulated board: the 32 interrupt
 * lines QEMU gives the mps2-an500 (mps2_an500.h). The same rules as the chips' tables
 * (boards/common/vectors_h72x.S); tools/vectab/vectab_test.v checks it with them. */

  .global reset_handler

  .syntax unified
  .section .vectors, "ax"
  .code 16
  .align 0
  .global _vectors

_vectors:
  .word __stack_end__
  .word reset_handler
  .word __tx_NMIHandler
  .word __tx_HardfaultHandler
  .word __tx_BadHandler
  .word __tx_BadHandler
  .word __tx_BadHandler
  .word 0 // Reserved
  .word 0 // Reserved
  .word 0 // Reserved
  .word 0 // Reserved
  .word __tx_SVCallHandler    //_SVC_Handler - used by Threadx scheduler //
  .word __tx_DBGHandler
  .word 0 // Reserved
  .word __tx_PendSVHandler
  .word __tx_SysTickHandler   // Used by Threadx timer functionality
  .word UARTRX0_IRQHandler    // IRQ0
  .word __tx_BadHandler       // IRQ1
  .word UARTRX1_IRQHandler    // IRQ2
  .word __tx_BadHandler       // IRQ3
  .word UARTRX2_IRQHandler    // IRQ4
  .word __tx_BadHandler       // IRQ5
  .word __tx_BadHandler       // IRQ6
  .word __tx_BadHandler       // IRQ7
  .word __tx_BadHandler       // IRQ8
  .word __tx_BadHandler       // IRQ9
  .word __tx_BadHandler       // IRQ10
  .word __tx_BadHandler       // IRQ11
  .word __tx_BadHandler       // IRQ12
  .word __tx_BadHandler       // IRQ13
  .word __tx_BadHandler       // IRQ14
  .word __tx_BadHandler       // IRQ15
  .word __tx_BadHandler       // IRQ16
  .word __tx_BadHandler       // IRQ17
  .word __tx_BadHandler       // IRQ18
  .word __tx_BadHandler       // IRQ19
  .word __tx_BadHandler       // IRQ20
  .word __tx_BadHandler       // IRQ21
  .word __tx_BadHandler       // IRQ22
  .word __tx_BadHandler       // IRQ23
  .word __tx_BadHandler       // IRQ24
  .word __tx_BadHandler       // IRQ25
  .word __tx_BadHandler       // IRQ26
  .word __tx_BadHandler       // IRQ27
  .word __tx_BadHandler       // IRQ28
  .word __tx_BadHandler       // IRQ29
  .word __tx_BadHandler       // IRQ30
  .word __tx_BadHandler       // IRQ31

  .section .init, "ax"
  .thumb_func
reset_handler:
  b _start
