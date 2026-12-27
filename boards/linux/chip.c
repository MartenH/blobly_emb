/* chip.c — the chip of the PC's board: `chip [-f flash-file] <core 0's image> [<core 1's image> ...]`.
 *
 * It makes the RAM the cores share and opens the data flash, starts each core's image as a process,
 * and does what the chip does when one stops: a reset asked for by an image (0x11, or a crash it has
 * recorded) restarts them all, the shared RAM kept as a system reset keeps it, and so does its watchdog when core 0
 * stops feeding it (watchdog.c). Any other end of a core ends the program, with status 1.
 * SIGINT and SIGTERM switch it off. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "bootmap.h"
#include "linux_board.h"
#include "tx_linux.h"
#include "xcore.h"

static int die(const char *what) {
	perror(what);
	return 1;
}

static int stop_all(pid_t *pid, int n) {
	for (int i = 0; i < n; i++)
		if (pid[i] > 0) kill(pid[i], SIGKILL);
	for (int i = 0; i < n; i++)
		if (pid[i] > 0) while (waitpid(pid[i], NULL, 0) < 0 && errno == EINTR) {}
	return 0;
}

static uint64_t now_ms(void) {
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (uint64_t)t.tv_sec * 1000u + (uint64_t)t.tv_nsec / 1000000u;
}

/* a process that a debugger, or Ctrl-Z, holds: its state follows the program's name in parentheses */
static int held(pid_t pid) {
	char path[32], line[256] = "";
	snprintf(path, sizeof(path), "/proc/%d/stat", (int)pid);
	FILE *f = fopen(path, "r");
	if (f == NULL) return 0;
	char *got = fgets(line, sizeof(line), f);
	fclose(f);
	char *end = got != NULL ? strrchr(line, ')') : NULL;
	return end != NULL && end[1] == ' ' && (end[2] == 't' || end[2] == 'T');
}

/* The watchdog's counter: 1 = core 0 has not fed it for too long. */
static int unfed(const struct chip_watchdog *w, pid_t core0, uint32_t *seen, uint64_t *since) {
	uint64_t now = now_ms();
	uint32_t fed = w->fed;
	if (w->ms == 0 || fed != *seen || held(core0)) {
		*seen = fed;
		*since = now;
	}
	return now - *since > w->ms && w->ms != 0;
}

int main(int argc, char **argv) {
	const char *file = NULL;
	int opt;
	while ((opt = getopt(argc, argv, "+f:")) != -1) {
		if (opt != 'f') return 2;
		file = optarg;
	}
	char **image = argv + optind;
	int cores = argc - optind;
	if (cores < 1 || cores > TX_LINUX_CORES) {
		fprintf(stderr, "usage: chip [-f flash-file] <core 0's image> [<core 1's image> ...]\n");
		return 2;
	}

	int ram = memfd_create("chip-ram", 0);
	if (ram < 0 || ftruncate(ram, XCORE_SIZE + TX_LINUX_LINES_SIZE + CRASH_SIZE) != 0) return die("chip: RAM");
	int flash = file ? open(file, O_RDWR | O_CREAT, 0644) : memfd_create("chip-flash", 0);
	struct stat st;
	if (flash < 0 || fstat(flash, &st) != 0) return die(file ? file : "chip: flash");
	unsigned char erased[1024];
	memset(erased, 0xFF, sizeof(erased));
	if (st.st_size == 0) {
		for (unsigned i = 0; i < 2u * NVM_SIZE; i += sizeof(erased))
			if (write(flash, erased, sizeof(erased)) != (ssize_t)sizeof(erased)) return die("chip: flash");
	} else if (st.st_size != (off_t)(2u * NVM_SIZE)) {
		fprintf(stderr, "chip: %s is not this board's data flash (%u bytes): delete it for an erased one\n", file, 2u * NVM_SIZE);
		return 2;
	}
	if (dup2(ram, CHIP_FD_RAM) < 0 || dup2(flash, CHIP_FD_FLASH) < 0) return die("chip: dup2");
	close(ram);
	close(flash);
	void *lines = mmap(NULL, TX_LINUX_LINES_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, CHIP_FD_RAM, XCORE_SIZE);
	unsigned char *kept = mmap(NULL, CRASH_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, CHIP_FD_RAM, XCORE_SIZE + TX_LINUX_LINES_SIZE);
	if (lines == MAP_FAILED || kept == MAP_FAILED) return die("chip: mmap");
	struct chip_watchdog *watchdog = (struct chip_watchdog *)(void *)(kept + CHIP_WATCHDOG_OFF);

	/* blocked and waited for, so one that comes while the cores are started is not missed */
	sigset_t events, before;
	sigemptyset(&events);
	sigaddset(&events, SIGINT);
	sigaddset(&events, SIGTERM);
	sigaddset(&events, SIGCHLD);
	sigprocmask(SIG_BLOCK, &events, &before);

	for (;;) {
		pid_t pid[TX_LINUX_CORES] = {0};
		memset(lines, 0, TX_LINUX_LINES_SIZE); /* no core has started: no interrupt goes anywhere */
		watchdog->ms = 0;
		for (int i = 0; i < cores; i++) {
			pid[i] = fork();
			if (pid[i] < 0) return stop_all(pid, cores), die("chip: fork");
			if (pid[i] == 0) {
				sigprocmask(SIG_SETMASK, &before, NULL);
				char core[2] = {(char)('0' + i), 0};
				execl(image[i], image[i], core, (char *)NULL);
				perror(image[i]);
				_exit(1);
			}
		}
		int status = 0, sig, fired = 0;
		pid_t ended;
		uint32_t seen = 0;
		uint64_t since = now_ms();
		const struct timespec look = {0, 100000000};
		while ((ended = waitpid(-1, &status, WNOHANG)) == 0 && !fired) {
			sig = sigtimedwait(&events, NULL, &look);
			if (sig == SIGINT || sig == SIGTERM) return stop_all(pid, cores);
			fired = unfed(watchdog, pid[0], &seen, &since);
		}
		watchdog->reset = (uint32_t)fired;
		if (fired) {
			stop_all(pid, cores);
			fprintf(stderr, "chip: reset by the watchdog\n");
			continue;
		}
		int core = 0;
		while (core < cores && pid[core] != ended) core++;
		if (core < cores) pid[core] = 0;
		stop_all(pid, cores);
		if (!WIFEXITED(status) || WEXITSTATUS(status) != CHIP_RESET) {
			if (WIFSIGNALED(status)) fprintf(stderr, "chip: core %d stopped: %s\n", core, strsignal(WTERMSIG(status)));
			else fprintf(stderr, "chip: core %d stopped, status %d\n", core, WEXITSTATUS(status));
			return 1;
		}
		fprintf(stderr, "chip: reset by core %d\n", core);
	}
}
