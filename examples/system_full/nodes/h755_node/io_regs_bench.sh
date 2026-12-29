#!/usr/bin/env bash
# h755_node's analog input and one of its PWM outputs, on the chip's own registers, over SWD with nothing
# wired (docs/io.md). bench_test.sh runs this last, against the running image.
#
#   PWM (REQ-IO-021), FanDuty on PE9: TIM1_CH1 enabled with MOE, its 20 kHz carrier worked out from the
#     clock tree as it is set, and the duty PowertrainCtrl writes (a triangle) reaching CCR1.
#   ADC (REQ-IO-018), Pot on PA3: ADC1's scan and its circular DMA enabled, a scan COMPLETING, the DMA
#     writing g_adc_dma, and the count the io thread publishes following that array.
#   And the io thread's pass goes on (g_io_exec_us), which is no claim about REQ-IO-024.
#
# What proves something runs is a flag, not two readings that differ: a timer's count and a steady
# input can read the same twice. The timer's update flag and the DMA's transfer-complete flag are
# cleared, and 1.2 s later both are set again. The duty is read three times 0.6 s apart: a triangle of
# 2 s cannot give one value at all three. FanDuty's init duty is 0, which is also where the triangle
# starts, so this says nothing about an output holding its init value (REQ-IO-009).
#
# Reading halts the CM7 (never the CM4) three times, for a few ms each.
#
# Usage: io_regs_bench.sh <ST-LINK serial>     (from this directory, after a build)
# Needs OpenOCD and arm-none-eabi-nm. Exit: 0 pass, 1 a check or the tooling failed.
set -uo pipefail
SERIAL=${1:?usage: io_regs_bench.sh <ST-LINK serial>}
ELF=build/h755_node.elf
GEN=gen/loom_gen.v

command -v openocd >/dev/null 2>&1 || { echo "  FAIL: openocd not found (infrastructure)"; exit 1; }
[ -f "$ELF" ] && [ -f "$GEN" ] || { echo "  FAIL: $ELF or $GEN missing (build first)"; exit 1; }

# --- addresses, from the ELF and the generated code, never written here ---------------
sym() { arm-none-eabi-nm "$ELF" | awk -v s="$1" '$3==s {print "0x"$1; exit}'; }
hex() { printf '0x%08x' "$1"; }
for s in g_io_exec_us g_adc_dma g_ioc_word g_ioc_set g_cpu_mhz; do
  [ -n "$(sym $s)" ] || { echo "  FAIL: no symbol $s in $ELF"; exit 1; }
done
IOEXEC=$(hex "$(sym g_io_exec_us)"); DMABUF=$(hex "$(sym g_adc_dma)"); GCPU=$(hex "$(sym g_cpu_mhz)")
# Pot is one word: entry CELL of g_ioc_word, and byte CELL of g_ioc_set says it was ever published
# (boards/common/ioc_pool.c). The io thread's publish names the cell.
CELL=$(sed -nE 's/^\t+C\.ioc_pub\(([0-9]+), pot_v, .*/\1/p' "$GEN")
[[ "$CELL" =~ ^[0-9]+$ ]] || { echo "  FAIL: no one cell for Pot in $GEN (got '$CELL')"; exit 1; }
POT=$(hex $(( $(sym g_ioc_word) + 4 * CELL )))
SETB=$(( $(sym g_ioc_set) + CELL )); SETW=$(hex $(( SETB & ~3 ))) # read as the word that holds it

TIM1_CR1=0x40010000; TIM1_SR=0x40010010; TIM1_CCER=0x40010020; TIM1_PSC=0x40010028
TIM1_ARR=0x4001002c; TIM1_CCR1=0x40010034; TIM1_BDTR=0x40010044
ADC1_CR=0x40022008; DMA1_LISR=0x40020000; DMA1_LIFCR=0x40020008; DMA1_S0CR=0x40020010; DMA1_S0M0AR=0x4002001c
RCC_CFGR=0x58024410; RCC_D1CFGR=0x58024418; RCC_D2CFGR=0x5802441c

# Three halts, a SPLIT line between their readings (OpenOCD stops on an echo of several words, and
# prints what mdw reads only through this pipe).
cmds=(-c init -c halt)
rd() { for a in "$@"; do cmds+=(-c "mdw $a 1"); done; }
run() { cmds+=(-c resume -c "sleep 600" -c halt -c "echo SPLIT"); }
rd $TIM1_CR1 $TIM1_BDTR $TIM1_CCER $TIM1_PSC $TIM1_ARR $TIM1_CCR1 $ADC1_CR $DMA1_S0CR
rd "$IOEXEC" "$GCPU" $RCC_D1CFGR $RCC_D2CFGR $RCC_CFGR
cmds+=(-c "mww $TIM1_SR 0" -c "mww $DMA1_LIFCR 0x20") # the update flag, and stream 0's TCIF
run; rd $TIM1_CCR1
run; rd $TIM1_SR $DMA1_LISR $TIM1_CCR1 "$IOEXEC" $DMA1_S0M0AR "$DMABUF" "$POT" "$SETW"
cmds+=(-c resume -c shutdown)
ocd() { timeout 30 openocd -c "adapter serial $SERIAL" -f interface/stlink.cfg -f target/stm32h7x.cfg "$@" 2>&1; }
OUT=$(ocd "${cmds[@]}")

declare -A P=() # "halt:address" -> value
n=0
while read -r addr val; do
  [ "$addr" = SPLIT ] && { n=$(( n + 1 )); continue; }
  P["$n:$addr"]=$(( 16#$val ))
done < <(sed -nE 's/^SPLIT$/SPLIT x/p; s/^(0x[0-9a-f]{8}): ([0-9a-f]{8}).*/\1 \2/p' <<<"$OUT")
if [ "$n" != 2 ] || [ "${#P[@]}" != 22 ]; then
  echo "  FAIL: OpenOCD did not read the target (${#P[@]} of 22 words; attached? powered?)"
  grep -iE 'error|halt' <<<"$OUT" | tail -3
  # OpenOCD stops at the first command that fails, which can be between a halt and its resume
  ocd -c init -c resume -c shutdown >/dev/null || echo "  the CM7 may still be halted: reset the board"
  exit 1
fi

rc=0
ck() { # <what> <1 when it holds> <what was read>
  if [ "$2" = 1 ]; then echo "  ok: $1 ($3)"; else echo "  FAIL: $1 ($3)"; rc=1; fi
}
bit() { echo $(( ($1 >> $2) & 1 )); }

# The timer's clock, from the RCC as it is set (RM0399): HCLK = SYSCLK / HPRE (D1CFGR[3:0]), PCLK2 =
# HCLK / D2PPRE2 (D2CFGR[10:8]), the timer's clock PCLK2 where that divides by 1, else twice it, or
# four times with TIMPRE (CFGR[15]).
mhz=${P[0:$GCPU]}
hpre=$(( P[0:$RCC_D1CFGR] & 0xF )); ppre2=$(( (P[0:$RCC_D2CFGR] >> 8) & 7 ))
pclk2=$(( mhz * 1000000 / (hpre >= 8 ? 1 << (hpre - 7) : 1) / (ppre2 >= 4 ? 1 << (ppre2 - 3) : 1) ))
tclk=$(( ppre2 < 4 ? pclk2 : ((P[0:$RCC_CFGR] >> 15) & 1 ? 4 * pclk2 : 2 * pclk2) ))
freq=$(( tclk / ((P[0:$TIM1_PSC] + 1) * (P[0:$TIM1_ARR] + 1)) ))
a=${P[0:$TIM1_CCR1]}; b=${P[1:$TIM1_CCR1]}; c=${P[2:$TIM1_CCR1]}
ck "TIM1 runs" "$(bit "${P[0:$TIM1_CR1]}" 0)" "CR1 $(hex "${P[0:$TIM1_CR1]}")"
ck "its outputs are on (MOE)" "$(bit "${P[0:$TIM1_BDTR]}" 15)" "BDTR $(hex "${P[0:$TIM1_BDTR]}")"
ck "channel 1 drives PE9 (CC1E)" "$(bit "${P[0:$TIM1_CCER]}" 0)" "CCER $(hex "${P[0:$TIM1_CCER]}")"
ck "the carrier is 20 kHz" "$(( freq >= 19800 && freq <= 20200 ))" "$freq Hz, from a $(( tclk / 1000000 )) MHz timer clock"
ck "the timer wraps" "$(bit "${P[2:$TIM1_SR]}" 0)" "SR $(hex "${P[2:$TIM1_SR]}") after a clear"
ck "FanDuty's triangle reaches CCR1" "$(( a != b || b != c ))" "$a, $b, $c"

ck "ADC1 is enabled (ADEN)" "$(bit "${P[0:$ADC1_CR]}" 0)" "CR $(hex "${P[0:$ADC1_CR]}")"
ck "and converting (ADSTART)" "$(bit "${P[0:$ADC1_CR]}" 2)" "CR $(hex "${P[0:$ADC1_CR]}")"
ck "its DMA stream is enabled" "$(bit "${P[0:$DMA1_S0CR]}" 0)" "S0CR $(hex "${P[0:$DMA1_S0CR]}")"
ck "a scan completes (TCIF0)" "$(bit "${P[2:$DMA1_LISR]}" 5)" "LISR $(hex "${P[2:$DMA1_LISR]}") after a clear"
ck "the DMA writes g_adc_dma" "$(( P[2:$DMA1_S0M0AR] == DMABUF ))" "M0AR $(hex "${P[2:$DMA1_S0M0AR]}"), g_adc_dma $DMABUF"
# Close, not equal: the DMA goes on while the CM7 stands. A steady input also passes if the io thread
# stopped reading after its first sample; what it does with a changing one is the PC's to test
# (examples/io).
raw=$(( P[2:$DMABUF] & 0xFFFF )); pub=${P[2:$POT]}; d=$(( pub > raw ? pub - raw : raw - pub ))
ever=$(( ((P[2:$SETW] >> (8 * (SETB & 3))) & 0xFF) != 0 ))
ck "Pot's cell follows it" "$(( ever && d <= 256 ))" "cell $CELL holds $pub (published: $ever), the DMA $raw"
# modulo 2^32: the counter wraps
spent=$(( (P[2:$IOEXEC] - P[0:$IOEXEC] + 4294967296) % 4294967296 ))
ck "the io thread goes on" "$(( spent > 0 ))" "+$spent us in 1.2 s"
exit $rc
