/* chip.c — the chip of the PC's board: `chip [-f flash-file] <core 0's image> [<core 1's image> ...]`.
 *
 * It makes the RAM the cores share and opens the data flash, starts each core's image as a process,
 * and does what the chip does when one stops: a reset asked for by an image (0x11, or a crash it has
 * recorded) restarts them all, the shared RAM kept as a system reset keeps it. Any other end of a core ends the program, with status 1.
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
	if (lines == MAP_FAILED) return die("chip: mmap");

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
		int status = 0, sig;
		pid_t ended;
		while ((ended = waitpid(-1, &status, WNOHANG)) == 0) {
			sig = sigwaitinfo(&events, NULL);
			if (sig == SIGINT || sig == SIGTERM) return stop_all(pid, cores);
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
