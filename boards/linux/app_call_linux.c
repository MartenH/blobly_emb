/* app_call_linux.c — what a service's pool ends call (boards/common/app_sys.h), on the PC's board, where
 * application code has the platform's rights: no system call, and copies that check nothing. */
#include <stdint.h>
#include <string.h>
#include "app_sys.h"
#include "mpu.h"
#include "tx_api.h"

extern TX_THREAD *_tx_thread_current_ptr;
/* comm/bulk/handles.v; weak, as in boards/common/app_call.c */
__attribute__((weak)) uint32_t bulk_serve(uint32_t what, uint32_t off, const uint8_t *p, uint32_t n);

uint32_t app_sys(uint32_t what, uint32_t off, const uint8_t *p, uint32_t n) {
	return bulk_serve(what, off, p, n);
}

void app_read(void *to, const void *from, uint32_t n) {
	memcpy(to, from, n);
}

void app_write(void *to, const void *from, uint32_t n) {
	memcpy(to, from, n);
}

void *app_caller(void) {
	return _tx_thread_current_ptr;
}

void app_refuse(void) {
	__builtin_trap();
}

#ifdef LINUX_FOR_A_BOARD
/* Another board's node, built for this one (`make linux`): its handlers run without privileges there, and
 * here, from the same generated code, with the platform's rights and on the thread's own stack. */
void app_bind(struct app_area *a, void *mem, uint32_t len, uint32_t stack) {
	(void)a, (void)mem, (void)len, (void)stack;
}

void app_gate(void (*f)(void)) {
	f();
}
#else
/* Only a partition without `trusted = true` calls it. The linker drops it from any other image, and refuses
 * this one by the name of what it calls. */
extern void this_board_needs_trusted_true_in_every_partition(void);
void app_bind(struct app_area *a, void *mem, uint32_t len, uint32_t stack) {
	(void)a, (void)mem, (void)len, (void)stack;
	this_board_needs_trusted_true_in_every_partition();
}
#endif
