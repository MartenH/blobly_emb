/* app_call.c — application code runs without privileges (docs/memory-protection.md "The call").
 *
 * The platform calls a handler through app_gate (loom.app_call): it moves to the application's own stack,
 * gives up its privileges and calls. The way back is a system call, taken from the one instruction below
 * that makes it, since code without privileges cannot give itself any. In between the application reaches
 * its thread's area (mpu.h struct app_area), constants and code. Anything else is a processor fault, which
 * crash.c records before it resets the ECU.
 *
 * The thread's record holds the platform's stack pointer meanwhile. That one word is also what a thread
 * switch goes by (tx_switch.c): with it set, the thread goes on without privileges. So app_gate sets it
 * only once it is on the application's stack, and the system call clears it as it gives them back. */
#include <stddef.h>
#include "mpu.h"
#include "tx_api.h"

#if MCU_MPU_REGIONS < 16
#error "app_call.c: this core has no region to spare for application memory. Say `trusted = true` in its partitions' [[partition]]"
#endif

/* what the assembly below and the generated code go by */
_Static_assert(offsetof(struct app_area, top) == 8 && offsetof(struct app_area, sp) == 12, "app_gate reads these");
_Static_assert(sizeof(struct app_area) == 4 * 4, "gen_app.v reserves four words");
_Static_assert(sizeof(TX_THREAD) <= 32 * 8, "the generated code reserves 32 double words for a control block");

extern TX_THREAD *_tx_thread_current_ptr;

/* app_bind: the running thread's application memory, once, before its first handler. `stack` bytes of it at
 * the low end are the application's stack. */
void app_bind(struct app_area *a, void *mem, uint32_t len, uint32_t stack) {
	mpu_area(a, (uint32_t)mem, len);
	a->top = (uint32_t)mem + stack;
	a->sp = 0;
	for (uint32_t *w = mem; w < (uint32_t *)a->top; w++) *w = TX_STACK_FILL; /* the shell's high-water mark */
	TX_INTERRUPT_SAVE_AREA
	TX_DISABLE
	_tx_thread_current_ptr->tx_thread_app = a;
	app_thread(a);
	TX_RESTORE
}

/* app_gate: calls f without privileges, on the running thread's application stack. The application may
 * leave any register as it likes, so every one the caller counts on is kept here, on the platform's. */
__attribute__((naked)) void app_gate(void (*f)(void) __attribute__((unused))) {
	__asm__ volatile("push  {r3-r11, lr}\n"
	                 "vpush {d8-d15}\n"
	                 "vmrs  r3, fpscr\n"
	                 "push  {r2, r3}\n" /* two, so the stack stays a multiple of 8 */
	                 "ldr   r5, =g_app_now\n"
	                 "ldr   r5, [r5]\n" /* 0 with no application memory: a fault at the next line, address 0 is closed */
	                 "ldr   r7, [r5, #8]\n"
	                 "mov   r6, sp\n"
	                 "mov   sp, r7\n"
	                 "str   r6, [r5, #12]\n" /* from here a thread switch comes back without privileges */
	                 "mrs   r4, control\n"
	                 "orr   r4, r4, #1\n"
	                 "msr   control, r4\n"
	                 "isb\n"
	                 "blx   r0\n"
	                 "svc   #0\n"
	                 "app_gate_back:\n"
	                 "mov   sp, r0\n" /* the platform's, from the system call */
	                 "pop   {r2, r3}\n"
	                 "vmsr  fpscr, r3\n"
	                 "vpop  {d8-d15}\n"
	                 "pop   {r3-r11, pc}\n"
	                 ".ltorg\n");
}

/* The system call: the end of app_gate's call, or a violation. Nothing the application wrote decides
 * anything here but the address it came from, which the processor pushed without privileges. */
__attribute__((naked, used)) void __tx_SVCallHandler(void) {
	__asm__ volatile("tst   lr, #8\n" /* EXC_RETURN bit 3 and 2: from a thread, on its own stack */
	                 "it    ne\n"
	                 "tstne lr, #4\n"
	                 "beq   1f\n"
	                 "ldr   r1, =g_app_now\n"
	                 "ldr   r1, [r1]\n"
	                 "cbz   r1, 1f\n"
	                 "ldr   r2, [r1, #12]\n"
	                 "cbz   r2, 1f\n" /* no application code is running */
	                 "mrs   r0, psp\n"
	                 "ldr   r3, [r0, #24]\n" /* the frame's PC */
	                 "ldr   r12, =app_gate_back\n"
	                 "cmp   r3, r12\n"
	                 "bne   1f\n"
	                 "str   r2, [r0]\n" /* its r0 */
	                 "movs  r2, #0\n"
	                 "str   r2, [r1, #12]\n"
	                 "mrs   r3, control\n"
	                 "bic   r3, r3, #1\n"
	                 "msr   control, r3\n"
	                 "isb\n"
	                 "bx    lr\n"
	                 "1:\n"
	                 "b     crash_entry\n" /* with LR and both stacks as they came */
	                 ".ltorg\n");
}
