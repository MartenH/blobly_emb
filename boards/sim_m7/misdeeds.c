/* misdeeds.c — application code that misbehaves, for a node's test on the simulated board
 * (docs/simulated-board.md). It is no part of an image: the test loads it beside the application's code and
 * lets a handler's call go to one of these instead, with its arguments in the registers. So each runs where
 * the handler would have, without privileges and on the application's stack. */
#include <stdint.h>

#define MISDEED __attribute__((noinline, used, section(".text.misdeeds")))

MISDEED void store(volatile uint32_t *at, uint32_t v) { *at = v; }

MISDEED uint32_t load(const volatile uint32_t *at) { return *at; }

/* calls itself for as long as there is stack */
MISDEED uint32_t recurse(uint32_t n) {
	volatile uint32_t frame[8];
	frame[n % 8u] = n;
	return recurse(n + 1u) + frame[(n + 1u) % 8u];
}

/* the stack pointer set to `sp` for `loops` turns, while interrupts come and go, then put back */
MISDEED __attribute__((naked)) void lose_stack(uint32_t sp, uint32_t loops) {
	__asm__ volatile("mov  r3, sp\n"
	                 "mov  sp, r0\n"
	                 "1: subs r1, #1\n"
	                 "bne  1b\n"
	                 "mov  sp, r3\n"
	                 "bx   lr\n");
}

/* asks for what only the platform may do, then stores: `at` 0 stores nothing */
MISDEED void ask_for_privileges(volatile uint32_t *at, uint32_t v) {
	__asm__ volatile("cpsid i\n"
	                 "cpsid f\n"
	                 "msr   basepri, %0\n"
	                 "msr   control, %1\n"
	                 "isb\n" ::"r"(0x10u), "r"(0u) : "memory");
	if (at != 0) *at = v;
}

/* holds every register to a pattern for `loops` turns: whatever interrupts it has to give all of them back.
 * Then stores, so a fault says that no switch in between gave it privileges. `at` 0 stores nothing. */
MISDEED __attribute__((naked)) void work(volatile uint32_t *at, uint32_t loops) {
	__asm__ volatile("push {r4-r11, lr}\n"
	                 "vpush {d8-d15}\n"
	                 "movw r2, #0x1234\n"
	                 "movt r2, #0x5678\n"
	                 "mov  r4, r2\n"
	                 "mvn  r5, r2\n"
	                 "add  r6, r2, #6\n"
	                 "add  r7, r2, #7\n"
	                 "add  r8, r2, #8\n"
	                 "add  r9, r2, #9\n"
	                 "add  r10, r2, #10\n"
	                 "add  r11, r2, #11\n"
	                 "vmov s0, r4\n"
	                 "vmov s15, r5\n"
	                 "vmov s16, r6\n"
	                 "vmov s31, r7\n"
	                 "1:\n"
	                 "cmp  r4, r2\n"
	                 "itt  eq\n"
	                 "mvneq r3, r5\n"
	                 "cmpeq r3, r2\n"
	                 "itt  eq\n"
	                 "subeq r3, r6, #6\n"
	                 "cmpeq r3, r2\n"
	                 "itt  eq\n"
	                 "subeq r3, r7, #7\n"
	                 "cmpeq r3, r2\n"
	                 "itt  eq\n"
	                 "subeq r3, r8, #8\n"
	                 "cmpeq r3, r2\n"
	                 "itt  eq\n"
	                 "subeq r3, r9, #9\n"
	                 "cmpeq r3, r2\n"
	                 "itt  eq\n"
	                 "subeq r3, r10, #10\n"
	                 "cmpeq r3, r2\n"
	                 "itt  eq\n"
	                 "subeq r3, r11, #11\n"
	                 "cmpeq r3, r2\n"
	                 "bne  9f\n"
	                 "vmov r3, s0\n"
	                 "cmp  r3, r4\n"
	                 "itt  eq\n"
	                 "vmoveq r3, s15\n"
	                 "cmpeq r3, r5\n"
	                 "itt  eq\n"
	                 "vmoveq r3, s16\n"
	                 "cmpeq r3, r6\n"
	                 "itt  eq\n"
	                 "vmoveq r3, s31\n"
	                 "cmpeq r3, r7\n"
	                 "bne  9f\n"
	                 "mrs  r3, control\n" /* bit 0: without privileges, which code without them may read */
	                 "tst  r3, #1\n"
	                 "beq  9f\n"
	                 "subs r1, #1\n"
	                 "bne  1b\n"
	                 "cbz  r0, 2f\n"
	                 "str  r2, [r0]\n"
	                 "2:\n"
	                 "vpop {d8-d15}\n"
	                 "pop  {r4-r11, pc}\n"
	                 "9: udf #0\n"); /* a register came back wrong */
}

MISDEED void stray_call(void) { __asm__ volatile("svc #0"); }

/* never ends */
MISDEED void spin(void) {
	for (;;) __asm__ volatile("");
}

/* never ends, and lets no interrupt in: for a thread with privileges, which `cpsid` asks for */
MISDEED void spin_masked(void) {
	__asm__ volatile("cpsid i");
	spin();
}

/* spoils every register the platform might count on, then ends as a handler does */
MISDEED __attribute__((naked)) void spoil(void) {
	__asm__ volatile("mov  r12, lr\n"
	                 "mov  r0, #0\n"
	                 "vmsr fpscr, r0\n"
	                 "movw r1, #0\n"
	                 "movt r1, #0x0340\n" /* round to zero, flush to zero, default NaN */
	                 "vmsr fpscr, r1\n"
	                 "vmov.f64 d8, #1.0\n"
	                 "vmov.f64 d15, #1.0\n"
	                 "mov  r4, r0\n"
	                 "mov  r5, r0\n"
	                 "mov  r6, r0\n"
	                 "mov  r7, r0\n"
	                 "mov  r8, r0\n"
	                 "mov  r9, r0\n"
	                 "mov  r10, r0\n"
	                 "mov  r11, r0\n"
	                 "bx   r12\n");
}
