/* app_call.c — application code runs without privileges (docs/memory-protection.md "The call").
 *
 * The platform calls a handler through app_gate (loom.app_call): it moves to the application's own stack,
 * gives up its privileges and calls. The way back is a system call, since code without privileges cannot
 * give itself any. In between the application reaches its thread's area (mpu.h struct app_area), constants
 * and code. Anything else is a processor fault, which crash.c records before it resets the ECU.
 *
 * A service may also ask for the ends of its buffer pools (app_sys, comm/bulk/handles.v): the same system
 * call, answered on the platform's stack and followed by the application's code again. The two
 * instructions below that make it are the only ones it is taken from.
 *
 * The thread's record holds the platform's stack pointer meanwhile. That one word is also what a thread
 * switch goes by (tx_switch.c): with it set, the thread goes on without privileges. So app_gate sets it
 * only once it is on the application's stack, and the system call clears it as it gives them back. */
#include <stddef.h>
#include <string.h>
#include "app_sys.h"
#include "mpu.h"

#if MCU_MPU_REGIONS < 16
#error "app_call.c: this core has no region to spare for application memory. Say `trusted = true` in its partitions' [[partition]]"
#endif
#include "tx_api.h"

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

/* app_sys: the service's call, on its own stack and without privileges until the system call, which leaves
 * the platform's stack pointer in r0. Its answer goes back the way app_gate goes in. Application code that
 * has its privileges (`trusted = true`) just calls. bulk_serve is weak: a node can have application code
 * and no pool, and this section is linked for its address. */
__attribute__((naked)) uint32_t app_sys(uint32_t what __attribute__((unused)), uint32_t off __attribute__((unused)),
                                        const uint8_t *p __attribute__((unused)), uint32_t n __attribute__((unused))) {
	__asm__ volatile(".weak  bulk_serve\n"
	                 "mrs   r12, control\n"
	                 "tst   r12, #1\n"
	                 "beq   1f\n"
	                 "mov   r12, r0\n"
	                 "svc   #0\n"
	                 "app_sys_back:\n"
	                 "stmdb r0!, {r4, lr}\n"
	                 "mov   r4, sp\n"
	                 "mov   sp, r0\n"
	                 "mov   r0, r12\n"
	                 "bl    bulk_serve\n"
	                 "mov   r12, r4\n"
	                 "pop   {r4, lr}\n"
	                 "ldr   r3, =g_app_now\n"
	                 "ldr   r3, [r3]\n"
	                 "mov   r2, sp\n"
	                 "mov   sp, r12\n"
	                 "str   r2, [r3, #12]\n" /* from here a thread switch comes back without privileges */
	                 "mrs   r3, control\n"
	                 "orr   r3, r3, #1\n"
	                 "msr   control, r3\n"
	                 "isb\n"
	                 "bx    lr\n"
	                 "1:\n"
	                 "b.w   bulk_serve\n"
	                 ".ltorg\n");
}

/* The system call: the end of app_gate's call, app_sys, or a violation. Nothing the application wrote
 * decides anything here but the address it came from, which the processor pushed without privileges. */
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
	                 "beq   2f\n"
	                 "ldr   r12, =app_sys_back\n"
	                 "cmp   r3, r12\n"
	                 "bne   1f\n"
	                 "2:\n"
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

/* one access with the application's rights, whatever the processor's are now */
static inline uint32_t ldr_app(const uint8_t *p) {
	uint32_t v;
	__asm__ volatile("ldrt %0, [%1]" : "=r"(v) : "r"(p) : "memory");
	return v;
}

static inline uint8_t ldrb_app(const uint8_t *p) {
	uint32_t v;
	__asm__ volatile("ldrbt %0, [%1]" : "=r"(v) : "r"(p) : "memory");
	return (uint8_t)v;
}

static inline void str_app(uint8_t *p, uint32_t v) {
	__asm__ volatile("strt %0, [%1]" ::"r"(v), "r"(p) : "memory");
}

static inline void strb_app(uint8_t *p, uint8_t v) {
	__asm__ volatile("strbt %0, [%1]" ::"r"((uint32_t)v), "r"(p) : "memory");
}

/* The words are aligned on the pool's side, whose memory may be of a type that has to be. The application's
 * is normal memory and need not be. */
void app_read(void *to, const void *from, uint32_t n) {
	uint8_t *d = to;
	const uint8_t *s = from;
	if (g_app_now == 0) {
		memcpy(to, from, n);
		return;
	}
	for (; n > 0 && ((uint32_t)d & 3u) != 0; n--) *d++ = ldrb_app(s++);
	for (; n >= 4; n -= 4, d += 4, s += 4) *(volatile uint32_t *)d = ldr_app(s);
	for (; n > 0; n--) *d++ = ldrb_app(s++);
}

void app_write(void *to, const void *from, uint32_t n) {
	uint8_t *d = to;
	const uint8_t *s = from;
	if (g_app_now == 0) {
		memcpy(to, from, n);
		return;
	}
	for (; n > 0 && ((uint32_t)s & 3u) != 0; n--) strb_app(d++, *s++);
	for (; n >= 4; n -= 4, d += 4, s += 4) str_app(d, *(const volatile uint32_t *)s);
	for (; n > 0; n--) strb_app(d++, *s++);
}

void *app_caller(void) { return _tx_thread_current_ptr; }

void app_refuse(void) { __asm__ volatile("udf #0"); }
