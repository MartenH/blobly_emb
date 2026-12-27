/* tools/crash/bootmap.h — where boards/common/crash.c keeps its records in crash_test.v: crash_host.c's memory */
#include <stdint.h>
extern uint32_t host_records[];
#define CRASH_ADDR host_records
