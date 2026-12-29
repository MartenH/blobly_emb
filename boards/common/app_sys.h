/* app_sys.h — what comm/bulk (handles.v, ends.v) calls of app_call.c: the system call a service's pool
 * ends go through, and copies to and from the memory of whoever made it. */
#ifndef BLOBLY_APP_SYS_H
#define BLOBLY_APP_SYS_H

#include <stdint.h>

/* app_sys(): bulk_serve(what, off, p, n) with the platform's privileges and on its stack, called from
 * application code. The one thing application code can ask the platform for. */
uint32_t app_sys(uint32_t what, uint32_t off, const uint8_t *p, uint32_t n);

/* app_read(), app_write(): n bytes from, and to, memory the application named. They touch it with the
 * application's rights: an address it may not use is its fault, recorded at that address, though the
 * platform makes the access. For a thread whose application code has its privileges they are memcpy. */
void app_read(void *to, const void *from, uint32_t n);
void app_write(void *to, const void *from, uint32_t n);

/* app_caller(): the running thread, a value no other has. */
void *app_caller(void);

/* app_refuse(): application code asked for what it may not have. Recorded as a crash, at an instruction in
 * here, and the ECU restarts. */
void app_refuse(void);

#endif
