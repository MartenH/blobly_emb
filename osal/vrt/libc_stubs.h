/* libc_stubs.h — the C library calls V's runtime names on a -freestanding image, defined here
 * (vrt_d_freestanding.v #includes it into the one generated translation unit). newlib's own would
 * link what they depend on: its exit the stdio teardown (fflush, and so _write, _read, _lseek and
 * _close, which do not exist here — the link warns that they "will always fail"), its setenv the
 * allocator. The target has no environment and never exits. Written in C, not V, because their
 * parameters are const char * and an exported V function cannot say const. */
#ifndef BLOBLY_VRT_LIBC_STUBS_H
#define BLOBLY_VRT_LIBC_STUBS_H

#include <stdlib.h>

/* vrt_trap: an instruction the processor refuses, so what V cannot go on from ends as a processor
 * fault does (boards/common/crash.c): UDF, or what the compiler has for it on boards/linux's x86 */
static inline __attribute__((noreturn, always_inline)) void vrt_trap(void) {
#ifdef __arm__
	__asm__ volatile("udf #0");
	__builtin_unreachable();
#else
	__builtin_trap();
#endif
}

/* exit ends the image as bare_panic does */
void exit(int status) {
	(void)status;
	vrt_trap();
}

char *getenv(const char *name) {
	(void)name;
	return 0;
}

int setenv(const char *name, const char *value, int overwrite) {
	(void)name;
	(void)value;
	(void)overwrite;
	return -1;
}

#endif
