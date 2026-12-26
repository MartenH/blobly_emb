/* boards/s32k358frdm/vectors_s32k358.S — the ThreadX vector table of the S32K358 (hal_nxp
 * S32K358_COMMON.h): IRQ0..IRQ232 (GMAC0_SIUC), 233 lines. Every slot holds __tx_BadHandler
 * unless a handler is named for the interrupt there, under the CMSIS name (FlexCAN0_1_IRQn ->
 * FlexCAN0_1_IRQHandler): what CM7_2 raises on CM7_0 (mu2.h; the strong handler is
 * xcore_release.c's) and, for each of FlexCAN0..2, the line its enhanced Rx FIFO interrupts on, whose
 * strong handler is the board's CAN glue's (comm_glue_flexcan.c). Their weak defaults are
 * boards/common/weak_irq.c's.
 * tools/vectab/vectab_test.v checks the table against the
 * part's IRQn_Type enum: the length, each named slot at its IRQn + 16, and every *_IRQHandler
 * the code defines present at its slot.
 *
 * The reset slot is reset.S's board_reset_entry, as in a bare image: the boot ROM takes it from
 * here through the IVT (ivt.S: __vector_table, which threadx.ld sets to this table). It
 * initialises the RAM's ECC and branches to Reset_Handler, which in a ThreadX image is the one
 * instruction below: on to crt0.S's _start. */

  .global board_reset_entry

  .global __tx_NMIHandler
  .global __tx_BadHandler
  .global __tx_SVCallHandler
  .global __tx_DBGHandler
  .global __tx_PendSVHandler
  .global __tx_SysTickHandler

  .syntax unified
  .section .vectors, "ax"
  .code 16
  .align 2
  .global _vectors

_vectors:
  .word __stack_end__
  .word board_reset_entry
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
  .word __tx_BadHandler       // IRQ0
  .word __tx_BadHandler       // IRQ1
  .word __tx_BadHandler       // IRQ2
  .word __tx_BadHandler       // IRQ3
  .word __tx_BadHandler       // IRQ4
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
  .word __tx_BadHandler       // IRQ32
  .word __tx_BadHandler       // IRQ33
  .word __tx_BadHandler       // IRQ34
  .word __tx_BadHandler       // IRQ35
  .word __tx_BadHandler       // IRQ36
  .word __tx_BadHandler       // IRQ37
  .word __tx_BadHandler       // IRQ38
  .word __tx_BadHandler       // IRQ39
  .word __tx_BadHandler       // IRQ40
  .word __tx_BadHandler       // IRQ41
  .word __tx_BadHandler       // IRQ42
  .word __tx_BadHandler       // IRQ43
  .word __tx_BadHandler       // IRQ44
  .word __tx_BadHandler       // IRQ45
  .word __tx_BadHandler       // IRQ46
  .word __tx_BadHandler       // IRQ47
  .word __tx_BadHandler       // IRQ48
  .word __tx_BadHandler       // IRQ49
  .word __tx_BadHandler       // IRQ50
  .word __tx_BadHandler       // IRQ51
  .word __tx_BadHandler       // IRQ52
  .word __tx_BadHandler       // IRQ53
  .word __tx_BadHandler       // IRQ54
  .word __tx_BadHandler       // IRQ55
  .word __tx_BadHandler       // IRQ56
  .word __tx_BadHandler       // IRQ57
  .word __tx_BadHandler       // IRQ58
  .word __tx_BadHandler       // IRQ59
  .word __tx_BadHandler       // IRQ60
  .word __tx_BadHandler       // IRQ61
  .word __tx_BadHandler       // IRQ62
  .word __tx_BadHandler       // IRQ63
  .word __tx_BadHandler       // IRQ64
  .word __tx_BadHandler       // IRQ65
  .word __tx_BadHandler       // IRQ66
  .word __tx_BadHandler       // IRQ67
  .word __tx_BadHandler       // IRQ68
  .word __tx_BadHandler       // IRQ69
  .word __tx_BadHandler       // IRQ70
  .word __tx_BadHandler       // IRQ71
  .word __tx_BadHandler       // IRQ72
  .word __tx_BadHandler       // IRQ73
  .word __tx_BadHandler       // IRQ74
  .word __tx_BadHandler       // IRQ75
  .word __tx_BadHandler       // IRQ76
  .word __tx_BadHandler       // IRQ77
  .word __tx_BadHandler       // IRQ78
  .word __tx_BadHandler       // IRQ79
  .word __tx_BadHandler       // IRQ80
  .word __tx_BadHandler       // IRQ81
  .word __tx_BadHandler       // IRQ82
  .word __tx_BadHandler       // IRQ83
  .word __tx_BadHandler       // IRQ84
  .word __tx_BadHandler       // IRQ85
  .word __tx_BadHandler       // IRQ86
  .word __tx_BadHandler       // IRQ87
  .word __tx_BadHandler       // IRQ88
  .word __tx_BadHandler       // IRQ89
  .word __tx_BadHandler       // IRQ90
  .word __tx_BadHandler       // IRQ91
  .word __tx_BadHandler       // IRQ92
  .word __tx_BadHandler       // IRQ93
  .word __tx_BadHandler       // IRQ94
  .word __tx_BadHandler       // IRQ95
  .word __tx_BadHandler       // IRQ96
  .word __tx_BadHandler       // IRQ97
  .word __tx_BadHandler       // IRQ98
  .word __tx_BadHandler       // IRQ99
  .word __tx_BadHandler       // IRQ100
  .word __tx_BadHandler       // IRQ101
  .word __tx_BadHandler       // IRQ102
  .word __tx_BadHandler       // IRQ103
  .word __tx_BadHandler       // IRQ104
  .word __tx_BadHandler       // IRQ105
  .word __tx_BadHandler       // IRQ106
  .word __tx_BadHandler       // IRQ107
  .word __tx_BadHandler       // IRQ108
  .word __tx_BadHandler       // IRQ109
  .word FlexCAN0_1_IRQHandler // IRQ110
  .word __tx_BadHandler       // IRQ111
  .word __tx_BadHandler       // IRQ112
  .word __tx_BadHandler       // IRQ113
  .word FlexCAN1_1_IRQHandler // IRQ114
  .word __tx_BadHandler       // IRQ115
  .word __tx_BadHandler       // IRQ116
  .word FlexCAN2_1_IRQHandler // IRQ117
  .word __tx_BadHandler       // IRQ118
  .word __tx_BadHandler       // IRQ119
  .word __tx_BadHandler       // IRQ120
  .word __tx_BadHandler       // IRQ121
  .word __tx_BadHandler       // IRQ122
  .word __tx_BadHandler       // IRQ123
  .word __tx_BadHandler       // IRQ124
  .word __tx_BadHandler       // IRQ125
  .word __tx_BadHandler       // IRQ126
  .word __tx_BadHandler       // IRQ127
  .word __tx_BadHandler       // IRQ128
  .word __tx_BadHandler       // IRQ129
  .word __tx_BadHandler       // IRQ130
  .word __tx_BadHandler       // IRQ131
  .word __tx_BadHandler       // IRQ132
  .word __tx_BadHandler       // IRQ133
  .word __tx_BadHandler       // IRQ134
  .word __tx_BadHandler       // IRQ135
  .word __tx_BadHandler       // IRQ136
  .word __tx_BadHandler       // IRQ137
  .word __tx_BadHandler       // IRQ138
  .word __tx_BadHandler       // IRQ139
  .word __tx_BadHandler       // IRQ140
  .word __tx_BadHandler       // IRQ141
  .word __tx_BadHandler       // IRQ142
  .word __tx_BadHandler       // IRQ143
  .word __tx_BadHandler       // IRQ144
  .word __tx_BadHandler       // IRQ145
  .word __tx_BadHandler       // IRQ146
  .word __tx_BadHandler       // IRQ147
  .word __tx_BadHandler       // IRQ148
  .word __tx_BadHandler       // IRQ149
  .word __tx_BadHandler       // IRQ150
  .word __tx_BadHandler       // IRQ151
  .word __tx_BadHandler       // IRQ152
  .word __tx_BadHandler       // IRQ153
  .word __tx_BadHandler       // IRQ154
  .word __tx_BadHandler       // IRQ155
  .word __tx_BadHandler       // IRQ156
  .word __tx_BadHandler       // IRQ157
  .word __tx_BadHandler       // IRQ158
  .word __tx_BadHandler       // IRQ159
  .word __tx_BadHandler       // IRQ160
  .word __tx_BadHandler       // IRQ161
  .word __tx_BadHandler       // IRQ162
  .word __tx_BadHandler       // IRQ163
  .word __tx_BadHandler       // IRQ164
  .word __tx_BadHandler       // IRQ165
  .word __tx_BadHandler       // IRQ166
  .word __tx_BadHandler       // IRQ167
  .word __tx_BadHandler       // IRQ168
  .word __tx_BadHandler       // IRQ169
  .word __tx_BadHandler       // IRQ170
  .word __tx_BadHandler       // IRQ171
  .word __tx_BadHandler       // IRQ172
  .word __tx_BadHandler       // IRQ173
  .word __tx_BadHandler       // IRQ174
  .word __tx_BadHandler       // IRQ175
  .word __tx_BadHandler       // IRQ176
  .word __tx_BadHandler       // IRQ177
  .word __tx_BadHandler       // IRQ178
  .word __tx_BadHandler       // IRQ179
  .word __tx_BadHandler       // IRQ180
  .word __tx_BadHandler       // IRQ181
  .word __tx_BadHandler       // IRQ182
  .word __tx_BadHandler       // IRQ183
  .word __tx_BadHandler       // IRQ184
  .word __tx_BadHandler       // IRQ185
  .word __tx_BadHandler       // IRQ186
  .word __tx_BadHandler       // IRQ187
  .word __tx_BadHandler       // IRQ188
  .word __tx_BadHandler       // IRQ189
  .word __tx_BadHandler       // IRQ190
  .word __tx_BadHandler       // IRQ191
  .word __tx_BadHandler       // IRQ192
  .word __tx_BadHandler       // IRQ193
  .word __tx_BadHandler       // IRQ194
  .word __tx_BadHandler       // IRQ195
  .word __tx_BadHandler       // IRQ196
  .word __tx_BadHandler       // IRQ197
  .word __tx_BadHandler       // IRQ198
  .word __tx_BadHandler       // IRQ199
  .word __tx_BadHandler       // IRQ200
  .word __tx_BadHandler       // IRQ201
  .word __tx_BadHandler       // IRQ202
  .word __tx_BadHandler       // IRQ203
  .word MU_A_2_IRQHandler     // IRQ204
  .word __tx_BadHandler       // IRQ205
  .word __tx_BadHandler       // IRQ206
  .word __tx_BadHandler       // IRQ207
  .word __tx_BadHandler       // IRQ208
  .word __tx_BadHandler       // IRQ209
  .word __tx_BadHandler       // IRQ210
  .word __tx_BadHandler       // IRQ211
  .word __tx_BadHandler       // IRQ212
  .word __tx_BadHandler       // IRQ213
  .word __tx_BadHandler       // IRQ214
  .word __tx_BadHandler       // IRQ215
  .word __tx_BadHandler       // IRQ216
  .word __tx_BadHandler       // IRQ217
  .word __tx_BadHandler       // IRQ218
  .word __tx_BadHandler       // IRQ219
  .word __tx_BadHandler       // IRQ220
  .word __tx_BadHandler       // IRQ221
  .word __tx_BadHandler       // IRQ222
  .word __tx_BadHandler       // IRQ223
  .word __tx_BadHandler       // IRQ224
  .word __tx_BadHandler       // IRQ225
  .word __tx_BadHandler       // IRQ226
  .word __tx_BadHandler       // IRQ227
  .word __tx_BadHandler       // IRQ228
  .word __tx_BadHandler       // IRQ229
  .word __tx_BadHandler       // IRQ230
  .word __tx_BadHandler       // IRQ231
  .word __tx_BadHandler       // IRQ232 GMAC0_SIUC, the highest

  .section .init, "ax"
  .thumb_func
  .global Reset_Handler
Reset_Handler:
  b _start
