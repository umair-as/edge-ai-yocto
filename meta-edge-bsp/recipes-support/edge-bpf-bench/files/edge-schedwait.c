// SPDX-License-Identifier: MIT
/* edge-schedwait: run-queue wait (runnable -> on CPU) per thread of a chosen
 * process set, for a fixed time or for the lifetime of a command. Prints the
 * run identity, a per-thread table and a log2 histogram over all threads;
 * --tsv writes the per-thread table as TSV. Exit 0 complete, 1 runtime
 * failure, 2 bad usage, 3 load or attach failure, 4 incomplete (map full,
 * a target not added, interrupted or command still running at the time
 * limit), 5 the command exited non-zero. The command runs in its own process
 * group, which is terminated at the limit and when the command exits. */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <bpf/bpf.h>
#include <bpf/libbpf.h>
#include "schedwait.h"
#include "schedwait.skel.h"

#define MAX_SEEDS 8     /* max_entries of the seeds map */
#define MAX_DURATION 600
#define MAX_ROWS 1024   /* max_entries of the hists map */

static volatile sig_atomic_t stop;
static int target_failed;

static void on_signal(int sig)
{
	(void)sig;
	stop = 1;
}

static int usage(void)
{
	fprintf(stderr,
		"usage: edge-schedwait [--duration SECONDS] [--profile dxm1] [--seed COMM]...\n"
		"                      [--pid TGID]... [--tsv FILE] [-- COMMAND [ARG]...]\n"
		"  --profile dxm1  seed dxrun and dxrtd (DX-M1 client and runtime daemon)\n"
		"  -- COMMAND      run COMMAND and track it and its children until it exits\n"
		"  SECONDS 1-%d; required without a command, the time limit with one\n",
		MAX_DURATION);
	return 2;
}

static __u64 now_ns(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (__u64)ts.tv_sec * 1000000000ull + (__u64)ts.tv_nsec;
}

static int add_seed(char seeds[][SW_COMM_LEN], int *n, const char *name)
{
	if (*n >= MAX_SEEDS || !*name || strlen(name) >= SW_COMM_LEN)
		return -1;
	memset(seeds[*n], 0, SW_COMM_LEN);
	memcpy(seeds[(*n)++], name, strlen(name));
	return 0;
}

static void target(int fd, __u32 tgid)
{
	__u8 one = 1;

	if (bpf_map_update_elem(fd, &tgid, &one, BPF_ANY)) {
		fprintf(stderr, "edge-schedwait: cannot track pid %u: %s\n", tgid, strerror(errno));
		target_failed = 1;
	}
}

static pid_t reap(pid_t pid, int *status, int block)
{
	pid_t r;

	do
		r = waitpid(pid, status, block ? 0 : WNOHANG);
	while (r < 0 && errno == EINTR);
	return r;
}

/* SIGTERM the command's process group, SIGKILL whatever is left after 2 s.
 * Returns 1 when the group still had members. */
static int end_group(pid_t pgid, pid_t child, int *status, int *reaped)
{
	struct timespec ts = { 0, 50 * 1000 * 1000 };
	int had = kill(-pgid, 0) == 0;

	if (had)
		kill(-pgid, SIGTERM);
	for (int i = 0; i < 40; i++) {
		if (!*reaped && reap(child, status, 0) == child)
			*reaped = 1;
		if (*reaped && kill(-pgid, 0))
			return had;
		nanosleep(&ts, NULL);
	}
	kill(-pgid, SIGKILL);
	if (!*reaped && reap(child, status, 1) == child)
		*reaped = 1;
	return had;
}

static int seed_running(int fd, char seeds[][SW_COMM_LEN], int nseeds)
{
	DIR *dir = opendir("/proc");
	struct dirent *de;
	int n = 0;

	if (!dir)
		return 0;
	while ((de = readdir(dir))) {
		char p[288], comm[SW_COMM_LEN + 2] = {};
		FILE *f;

		if (de->d_name[0] < '1' || de->d_name[0] > '9')
			continue;
		snprintf(p, sizeof(p), "/proc/%s/comm", de->d_name);
		f = fopen(p, "r");
		if (!f)
			continue;
		if (fgets(comm, sizeof(comm), f)) {
			comm[strcspn(comm, "\n")] = '\0';
			for (int i = 0; i < nseeds; i++)
				if (!strncmp(comm, seeds[i], SW_COMM_LEN)) {
					target(fd, (__u32)strtoul(de->d_name, NULL, 10));
					printf("# tracking running pid=%s comm=%s\n", de->d_name, comm);
					n++;
				}
		}
		fclose(f);
	}
	closedir(dir);
	return n;
}

/* Upper bound of the log2 bucket in microseconds: slot 0 is < 1 us,
 * slot k (k >= 1) is [2^(k-1), 2^k) us. */
static unsigned long long slot_hi(int s)
{
	return s == 0 ? 1 : 1ull << s;
}

static unsigned long long pct(const __u32 *slots, __u64 count, double q)
{
	__u64 want = (__u64)(q * (double)count + 0.999999), acc = 0;

	for (int s = 0; s < SW_SLOTS; s++) {
		acc += slots[s];
		if (acc >= want)
			return slot_hi(s);
	}
	return slot_hi(SW_SLOTS - 1);
}

static void identity(int argc, char **argv)
{
	char line[256], pretty[128] = "unknown";
	struct utsname u;
	FILE *f = fopen("/etc/os-release", "r");

	if (f) {
		while (fgets(line, sizeof(line), f))
			if (!strncmp(line, "PRETTY_NAME=", 12)) {
				snprintf(pretty, sizeof(pretty), "%.120s", line + 12);
				pretty[strcspn(pretty, "\n")] = '\0';
			}
		fclose(f);
	}
	uname(&u);
	printf("# edge-schedwait kernel=%s os=%s cpus=%ld\n# cmdline:", u.release, pretty,
	       sysconf(_SC_NPROCESSORS_ONLN));
	for (int i = 0; i < argc; i++)
		printf(" %s", argv[i]);
	printf("\n");
}

static int cmp_rows(const void *a, const void *b)
{
	const struct sw_hist *x = a, *y = b;

	return x->count < y->count ? 1 : x->count > y->count ? -1 : 0;
}

int main(int argc, char **argv)
{
	static struct sw_hist rows[MAX_ROWS];
	char seeds[MAX_SEEDS][SW_COMM_LEN];
	int nseeds = 0, duration = 0, ret = 0, err, i, nrows = 0, cmd_at = 0;
	int status = 0, cmd_done = 0, reaped = 0, gate[2] = { -1, -1 };
	const char *profile = "custom", *tsv = NULL;
	__u32 pids[64], npids = 0, slots[SW_SLOTS] = {};
	__u64 st[SW_ST__MAX] = {}, t0, deadline, total = 0, sum = 0, maxv = 0, pre = 0;
	struct schedwait_bpf *skel;
	pid_t child = -1;
	struct sw_key key, next;
	char *end;
	long lv;
	__u8 one = 1;

	for (i = 1; i < argc; i++) {
		const char *a = argv[i], *v = i + 1 < argc ? argv[i + 1] : NULL;

		if (!strcmp(a, "--")) {
			cmd_at = i + 1;
			break;
		} else if (!v) {
			return usage();
		} else if (!strcmp(a, "--duration")) {
			errno = 0;
			lv = strtol(v, &end, 10);
			if (errno || end == v || *end || lv < 1 || lv > MAX_DURATION)
				return usage();
			duration = (int)lv;
		} else if (!strcmp(a, "--seed")) {
			if (add_seed(seeds, &nseeds, v))
				return usage();
		} else if (!strcmp(a, "--pid")) {
			long p;

			errno = 0;
			p = strtol(v, &end, 10);
			if (errno || end == v || *end || p < 1 || p > 0x7fffffff || npids >= 64)
				return usage();
			pids[npids++] = (__u32)p;
		} else if (!strcmp(a, "--tsv")) {
			tsv = v;
		} else if (!strcmp(a, "--profile")) {
			profile = v;
			if (strcmp(v, "dxm1") || add_seed(seeds, &nseeds, "dxrun") ||
			    add_seed(seeds, &nseeds, "dxrtd"))
				return usage();
		} else {
			return usage();
		}
		i++;
	}
	if (cmd_at && cmd_at >= argc)
		return usage();
	if (!cmd_at && !duration)
		return usage();
	if (!duration)
		duration = MAX_DURATION;
	if (!cmd_at && !nseeds && !npids)
		return usage();

	identity(argc, argv);
	skel = schedwait_bpf__open_and_load();
	if (!skel) {
		fprintf(stderr, "edge-schedwait: load BPF programs: %s (needs root and kernel BTF)\n",
			strerror(errno));
		return 3;
	}
	for (i = 0; i < nseeds; i++)
		if (bpf_map__update_elem(skel->maps.seeds, seeds[i], SW_COMM_LEN, &one, 1, BPF_ANY)) {
			fprintf(stderr, "edge-schedwait: seed %s: %s\n", seeds[i], strerror(errno));
			ret = 1;
			goto out;
		}
	/* Attach first, then add running processes: one that execs during the
	 * /proc scan is caught by the exec hook instead of being missed. */
	err = schedwait_bpf__attach(skel);
	if (err) {
		fprintf(stderr, "edge-schedwait: attach: %s\n", strerror(-err));
		ret = 3;
		goto out;
	}
	for (i = 0; i < (int)npids; i++)
		target(bpf_map__fd(skel->maps.targets), pids[i]);
	if (nseeds)
		seed_running(bpf_map__fd(skel->maps.targets), seeds, nseeds);
	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);

	if (cmd_at) {
		/* The child waits on the gate until its pid is a target, so its
		 * whole run is measured. */
		if (pipe(gate)) {
			ret = 1;
			goto out;
		}
		child = fork();
		if (child < 0) {
			ret = 1;
			goto out;
		}
		if (child == 0) {
			char c;

			setpgid(0, 0);
			close(gate[1]);
			if (read(gate[0], &c, 1) != 1)
				_exit(127);
			execvp(argv[cmd_at], &argv[cmd_at]);
			fprintf(stderr, "edge-schedwait: exec %s: %s\n", argv[cmd_at], strerror(errno));
			_exit(127);
		}
		close(gate[0]);
		setpgid(child, child);
		target(bpf_map__fd(skel->maps.targets), (__u32)child);
	}
	printf("# profile=%s limit=%ds seeds=", profile, duration);
	for (i = 0; i < nseeds; i++)
		printf("%s%s", i ? "," : "", seeds[i]);
	printf(" command=%s\n# attached; capturing\n", cmd_at ? argv[cmd_at] : "-");
	fflush(stdout);
	t0 = now_ns();
	deadline = t0 + (__u64)duration * 1000000000ull;
	if (cmd_at && write(gate[1], "g", 1) != 1) {
		ret = 1;
		goto out;
	}
	while (!stop && now_ns() < deadline) {
		struct timespec ts = { 0, 50 * 1000 * 1000 };

		if (child > 0 && reap(child, &status, 0) == child) {
			cmd_done = reaped = 1;
			break;
		}
		nanosleep(&ts, NULL);
	}
	schedwait_bpf__detach(skel);
	if (child > 0 && end_group(child, child, &status, &reaped) && cmd_done)
		printf("# command left processes in its group; terminated\n");

	for (i = 0; i < SW_ST__MAX; i++) {
		__u32 k = (__u32)i;

		bpf_map__lookup_elem(skel->maps.stats, &k, sizeof(k), &st[i], sizeof(st[i]), 0);
	}
	for (err = bpf_map__get_next_key(skel->maps.hists, NULL, &next, sizeof(next));
	     !err && nrows < MAX_ROWS;
	     err = bpf_map__get_next_key(skel->maps.hists, &key, &next, sizeof(next))) {
		key = next;
		if (!bpf_map__lookup_elem(skel->maps.hists, &key, sizeof(key), &rows[nrows],
					  sizeof(rows[nrows]), 0)) {
			nrows++;
		}
	}
	qsort(rows, (size_t)nrows, sizeof(rows[0]), cmp_rows);

	printf("# elapsed=%.3fs\n", (double)(now_ns() - t0) / 1e9);
	printf("%-8s %-8s %-16s %9s %9s %10s %10s %10s %10s\n", "tid", "tgid", "comm", "waits",
	       "preempt", "mean_us", "p50<=us", "p99<=us", "max_us");
	for (i = 0; i < nrows; i++) {
		struct sw_hist *h = &rows[i];

		printf("%-8u %-8u %-16.16s %9llu %9llu %10.1f %10llu %10llu %10.1f\n", h->tid,
		       h->tgid, h->comm, (unsigned long long)h->count,
		       (unsigned long long)h->preempted,
		       h->count ? (double)h->sum_ns / (double)h->count / 1e3 : 0.0,
		       pct(h->slots, h->count, 0.50), pct(h->slots, h->count, 0.99),
		       (double)h->max_ns / 1e3);
		for (int s = 0; s < SW_SLOTS; s++)
			slots[s] += h->slots[s];
		total += h->count;
		sum += h->sum_ns;
		pre += h->preempted;
		if (h->max_ns > maxv)
			maxv = h->max_ns;
	}
	printf("# all threads: waits=%llu preempt=%llu mean=%.1fus p50<=%lluus p99<=%lluus max=%.1fus\n",
	       (unsigned long long)total, (unsigned long long)pre,
	       total ? (double)sum / (double)total / 1e3 : 0.0, pct(slots, total, 0.50),
	       pct(slots, total, 0.99), (double)maxv / 1e3);
	printf("# histogram (all threads), wait in us:\n");
	{
		int last = 0;
		__u32 peak = 0;

		for (int s = 0; s < SW_SLOTS; s++) {
			if (slots[s])
				last = s;
			if (slots[s] > peak)
				peak = slots[s];
		}
		for (int s = 0; total && s <= last; s++) {
			int bar = peak ? (int)(40ull * slots[s] / peak) : 0;

			printf("#  %8llu -> %-8llu %9u |%.*s\n", s ? slot_hi(s - 1) : 0ull,
			       slot_hi(s), slots[s], bar,
			       "########################################");
		}
	}
	if (tsv) {
		FILE *f = fopen(tsv, "w");

		if (!f) {
			fprintf(stderr, "edge-schedwait: %s: %s\n", tsv, strerror(errno));
			ret = 1;
		} else {
			fprintf(f, "tid\ttgid\tcomm\twaits\tpreempt\tsum_ns\tmax_ns");
			for (int s = 0; s < SW_SLOTS; s++)
				fprintf(f, "\tlt_%llu_us", slot_hi(s));
			fprintf(f, "\n");
			for (i = 0; i < nrows; i++) {
				fprintf(f, "%u\t%u\t%.16s\t%llu\t%llu\t%llu\t%llu", rows[i].tid,
					rows[i].tgid, rows[i].comm,
					(unsigned long long)rows[i].count,
					(unsigned long long)rows[i].preempted,
					(unsigned long long)rows[i].sum_ns,
					(unsigned long long)rows[i].max_ns);
				for (int s = 0; s < SW_SLOTS; s++)
					fprintf(f, "\t%u", rows[i].slots[s]);
				fprintf(f, "\n");
			}
			if (ferror(f) | fclose(f)) {
				fprintf(stderr, "edge-schedwait: write %s failed\n", tsv);
				ret = 1;
			}
		}
	}
	if (cmd_at)
		printf("# command %s status=%d\n", cmd_done ? "exited" : "stopped at limit",
		       WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status));
	{
		int lost = st[SW_ST_START_FULL] || st[SW_ST_HIST_FULL] || st[SW_ST_TARGET_FULL] ||
			   target_failed;

		printf("# summary samples=%llu start_map_full=%llu hist_map_full=%llu "
		       "target_map_full=%llu status=%s\n",
		       (unsigned long long)st[SW_ST_SAMPLES], (unsigned long long)st[SW_ST_START_FULL],
		       (unsigned long long)st[SW_ST_HIST_FULL],
		       (unsigned long long)st[SW_ST_TARGET_FULL] + (unsigned long long)target_failed,
		       ret ? "error" : stop ? "interrupted" : (cmd_at && !cmd_done) ? "limit" :
		       lost ? "incomplete" : "complete");
		if (fflush(stdout) || ferror(stdout))
			ret = 1;
		if (!ret && (stop || (cmd_at && !cmd_done) || lost))
			ret = 4;
		else if (!ret && cmd_at && !(WIFEXITED(status) && WEXITSTATUS(status) == 0))
			ret = 5;
	}
out:
	if (gate[1] >= 0)
		close(gate[1]);
	if (child > 0 && !reaped)
		end_group(child, child, &status, &reaped);
	schedwait_bpf__destroy(skel);
	return ret;
}
