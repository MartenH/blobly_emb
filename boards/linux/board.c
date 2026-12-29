/* board.c — a core of the PC's board (docs/threadx-linux-port.md): the process chip.c started, which
 * puts the chip's memory at its addresses and enters the image.
 *
 * MEMORY PROTECTION. Each core's own RAM is its process's, which no other core can reach. The window the
 * cores share is two halves with one writing core each (xcore_map.h), and the other core has it read-only:
 * a write there is a crash of the core that made it (crash_signal.c).
 * What the boards' MPU map does (boards/common/mpu.h) Linux does for any program: no write to code, no
 * execution from data, nothing at address 0. */
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <time.h>
#include <unistd.h>
#include "bootmap.h"
#include "mpu.h"
#include "tx_api.h"
#include "tx_linux.h"
#include "xcore.h"

extern void blob_entry(void);

static struct timespec g_t0;

static void stop(const char *what) {
	dprintf(2, "board: %s: %s\n", what, strerror(errno));
	_exit(1);
}

static void map(uint32_t at, uint32_t size, int prot, int flags, int fd, uint32_t off, const char *what) {
	void *want = (void *)(uintptr_t)at;
	if (mmap(want, size, prot, flags | MAP_FIXED_NOREPLACE, fd, (off_t)off) != want) stop(what);
}

static void memory(void) {
	const int rw = PROT_READ | PROT_WRITE;
	map(XCORE_BASE, XCORE_SIZE, rw, MAP_SHARED, CHIP_FD_RAM, 0, "the shared RAM");
	map(CRASH_ADDR, CRASH_SIZE, rw, MAP_SHARED, CHIP_FD_RAM, XCORE_SIZE + TX_LINUX_LINES_SIZE, "the crash records");
#ifdef BOARD_SATELLITE
	const uint32_t others = XCORE_BASE;
#else
	const uint32_t others = XCORE_SAT_BASE;
	map(NVM_A_ADDR, 2u * NVM_SIZE, rw, MAP_SHARED, CHIP_FD_FLASH, 0, "the data flash");
#endif
	if (mprotect((void *)(uintptr_t)others, XCORE_HALF, PROT_READ) != 0) stop("mprotect");
	void *lines = mmap(NULL, TX_LINUX_LINES_SIZE, rw, MAP_SHARED, CHIP_FD_RAM, (off_t)XCORE_SIZE);
	if (lines == MAP_FAILED) stop("the interrupt lines");
	tx_linux_cores_at(lines);
}

/* What crt0.S is on a board. `main` is the V program's name in here (board.mk). */
#undef main
int main(int argc, char **argv) {
	prctl(PR_SET_PDEATHSIG, SIGKILL);
	if (argc != 2 || fcntl(CHIP_FD_RAM, F_GETFD) < 0) {
		dprintf(2, "%s is one core's image: boards/linux/chip starts it\n", argv[0]);
		return 2;
	}
	int core = argv[1][0] - '0';
	cpu_set_t cpu;
	CPU_ZERO(&cpu);
	CPU_SET(core, &cpu);
	if (sched_setaffinity(0, sizeof(cpu), &cpu) != 0) dprintf(2, "board: core %d shares a CPU: %s\n", core, strerror(errno));
	memory();
	crash_signals(core);
	tx_linux_core_set(core);
	blob_entry();
	return 0;
}

/* the guard does not move: the port put one under each thread's stack (tx_linux.c) */
void mpu_thread(const void *stack_low) {
	(void)stack_low;
}

#ifndef TRACE_SWITCHES /* the port tells of each interrupt too, and trace_hooks.c, which records them, is not in this image */
void _tx_execution_isr_enter(void) {
}

void _tx_execution_isr_exit(void) {
}
#endif

static uint64_t now_ns(void) {
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (uint64_t)(t.tv_sec - g_t0.tv_sec) * 1000000000u + (uint64_t)t.tv_nsec - (uint64_t)g_t0.tv_nsec;
}

/* the PC's clocks run, and its buses have no pins: for a program that starts any board (examples/system_full/main.v) */
void board_clock_init(void) {
}

void board_can_clock_pins_init(void) {
}

void board_timebase_init(void) {
	clock_gettime(CLOCK_MONOTONIC, &g_t0);
}

uint64_t board_now_us(void) {
	return now_ns() / 1000u;
}

uint32_t board_clock_ns(void) {
	return (uint32_t)now_ns();
}
