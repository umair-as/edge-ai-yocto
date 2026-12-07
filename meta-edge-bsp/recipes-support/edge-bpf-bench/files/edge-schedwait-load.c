// SPDX-License-Identifier: MIT
/* edge-schedwait-load: test load for edge-schedwait-validate, pinned to one
 * CPU at a given nice value. "sleeper" sleeps 1 ms and spins 0.3 ms in a
 * loop; "hog" spins. Both stop after SECONDS. Exit 0 done, 1 setup failure,
 * 2 bad usage. */
#define _GNU_SOURCE
#include <errno.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/resource.h>

static double now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static int usage(void)
{
	fprintf(stderr, "usage: edge-schedwait-load sleeper|hog CPU SECONDS [NICE]\n");
	return 2;
}

int main(int argc, char **argv)
{
	struct timespec nap = { 0, 1000 * 1000 };
	long cpu, secs, nice_val = 0;
	volatile unsigned long spin = 0;
	double end, t;
	cpu_set_t set;
	char *e;
	int hog;

	if (argc < 4 || argc > 5)
		return usage();
	if (!strcmp(argv[1], "hog"))
		hog = 1;
	else if (!strcmp(argv[1], "sleeper"))
		hog = 0;
	else
		return usage();
	cpu = strtol(argv[2], &e, 10);
	if (*e || cpu < 0 || cpu >= CPU_SETSIZE)
		return usage();
	secs = strtol(argv[3], &e, 10);
	if (*e || secs < 1 || secs > 600)
		return usage();
	if (argc == 5) {
		nice_val = strtol(argv[4], &e, 10);
		if (*e || nice_val < -20 || nice_val > 19)
			return usage();
	}
	CPU_ZERO(&set);
	CPU_SET((int)cpu, &set);
	if (sched_setaffinity(0, sizeof(set), &set) ||
	    setpriority(PRIO_PROCESS, 0, (int)nice_val)) {
		fprintf(stderr, "edge-schedwait-load: CPU %ld nice %ld: %s\n", cpu, nice_val,
			strerror(errno));
		return 1;
	}
	end = now() + (double)secs;
	while ((t = now()) < end) {
		if (hog) {
			spin++;
			continue;
		}
		nanosleep(&nap, NULL);
		t = now() + 0.0003;
		while (now() < t)
			spin++;
	}
	return 0;
}
