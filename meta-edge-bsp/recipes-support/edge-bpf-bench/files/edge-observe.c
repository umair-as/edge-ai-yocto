// SPDX-License-Identifier: MIT
/* edge-observe: bounded, read-only capture of what a set of processes does:
 * exec/exit (labelled by systemd unit), openat() paths, and TCP state
 * changes. Prints one line per event and a summary. Exit 0 complete, 1
 * runtime failure, 2 bad usage, 3 attach failure, 4 incomplete (events
 * dropped, a tracking map full, sessions or output truncated, or
 * interrupted). */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <ftw.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <sys/stat.h>
#include <bpf/bpf.h>
#include <bpf/libbpf.h>
#include "observe.h"
#include "observe.skel.h"

#define MAX_SEEDS 8     /* max_entries of the seeds map */
#define MAX_PORTS 8     /* max_entries of the ports map */
#define MAX_DURATION 600
#define MAX_CONNS 64

static const char *tcp_states[] = {
	"?", "ESTABLISHED", "SYN_SENT", "SYN_RECV", "FIN_WAIT1", "FIN_WAIT2",
	"TIME_WAIT", "CLOSE", "CLOSE_WAIT", "LAST_ACK", "LISTEN", "CLOSING",
	"NEW_SYN_RECV",
};

static volatile sig_atomic_t stop;
static __u64 t0_ns;
static long printed, max_events = 2000;
static int truncated, seed_failed, conns_lost;

/* Incoming connections on a watched port, for the session summary. */
struct conn {
	__u64 sk, est_ns, close_ns;      /* est_ns: first state seen */
	char peer[INET6_ADDRSTRLEN + 8];
	char unit[256];
};
static struct conn conns[MAX_CONNS];
static int nconns;
static __u16 watch_ports[MAX_PORTS];
static int nports;

static void on_signal(int sig)
{
	(void)sig;
	stop = 1;
}

static int usage(void)
{
	fprintf(stderr,
		"usage: edge-observe --duration SECONDS [--profile ssh|rauc] [--seed COMM]...\n"
		"                    [--port N]... [--follow] [--opens] [--max-events N]\n"
		"  --profile ssh   seed sshd, sshd-session, sshd-auth; watch TCP port 22\n"
		"  --profile rauc  seed rauc; follow children; report opens and their TCP\n"
		"  SECONDS 1-%d, up to %d seeds and %d ports\n",
		MAX_DURATION, MAX_SEEDS, MAX_PORTS);
	return 2;
}

/* cgroup id -> unit (last path component of the cgroup), found by inode. */
static __u64 want_ino;
static char found[512];

static int match_ino(const char *p, const struct stat *st, int flag, struct FTW *f)
{
	(void)f;
	if (flag == FTW_D && (__u64)st->st_ino == want_ino) {
		snprintf(found, sizeof(found), "%s", p);
		return 1;
	}
	return 0;
}

static struct { __u64 id; char name[256]; } cg_cache[256];
static int ncg, cg_next;

static const char *unit_of(__u64 cgid)
{
	const char *base;
	int i;

	for (i = 0; i < ncg; i++)
		if (cg_cache[i].id == cgid)
			return cg_cache[i].name;
	want_ino = cgid;
	found[0] = '\0';
	nftw("/sys/fs/cgroup", match_ino, 32, FTW_PHYS | FTW_MOUNT);
	if (!found[0])
		return "-";       /* cgroup removed before the lookup */
	base = strrchr(found, '/');
	base = base ? base + 1 : found;
	/* full cache: overwrite the oldest entry, id and name together */
	if (ncg < (int)(sizeof(cg_cache) / sizeof(cg_cache[0])))
		i = ncg++;
	else
		i = cg_next++ % (int)(sizeof(cg_cache) / sizeof(cg_cache[0]));
	cg_cache[i].id = cgid;
	snprintf(cg_cache[i].name, sizeof(cg_cache[i].name), "%s", base);
	return cg_cache[i].name;
}

/* Print an address; an IPv4-mapped IPv6 address prints as IPv4. */
static void addr_str(char *buf, size_t n, __u16 family, const __u8 *a)
{
	static const __u8 mapped[12] = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };

	if (family == AF_INET6 && !memcmp(a, mapped, 12))
		inet_ntop(AF_INET, a + 12, buf, n);
	else
		inet_ntop(family == AF_INET6 ? AF_INET6 : AF_INET, a, buf, n);
}

static int is_watch_port(__u16 p)
{
	for (int i = 0; i < nports; i++)
		if (watch_ports[i] == p)
			return 1;
	return 0;
}

/* Returns the connection number (1-based) or 0 when not tracked. */
static int note_conn(const struct obs_event *e, const char *peer)
{
	int i;

	for (i = 0; i < nconns; i++)
		if (conns[i].sk == e->sk && !conns[i].close_ns)
			break;
	if ((e->newstate == 3 /* SYN_RECV */ || e->newstate == 1 /* ESTABLISHED */) &&
	    i == nconns) {
		if (nconns == MAX_CONNS) {
			conns_lost++;
			return 0;
		}
		conns[nconns].sk = e->sk;
		conns[nconns].est_ns = e->ts_ns;
		snprintf(conns[nconns].peer, sizeof(conns[nconns].peer), "%s", peer);
		return ++nconns;
	}
	if (i == nconns)
		return 0;
	if (e->newstate == 7 /* CLOSE */)
		conns[i].close_ns = e->ts_ns;
	return i + 1;
}

/* systemd names an Accept=yes instance <prefix>@<n>-<local>:<port>-<peer>:<port>.service;
 * attach the unit to the incoming connection from that peer. */
static void note_unit(const char *unit)
{
	const char *dash = strrchr(unit, '-'), *dot = strrchr(unit, '.');
	char peer[sizeof(conns[0].peer)];
	size_t len;

	if (!strchr(unit, '@') || !dash || !dot || dot < dash)
		return;
	len = (size_t)(dot - dash - 1);
	if (len >= sizeof(peer))
		return;
	memcpy(peer, dash + 1, len);
	peer[len] = '\0';
	for (int i = 0; i < nconns; i++)
		if (!strcmp(conns[i].peer, peer) && !conns[i].unit[0])
			snprintf(conns[i].unit, sizeof(conns[i].unit), "%s", unit);
}

static int on_event(void *ctx, void *data, size_t sz)
{
	const struct obs_event *e = data;
	double t = (double)(e->ts_ns - t0_ns) / 1e9;
	char s[INET6_ADDRSTRLEN], d[INET6_ADDRSTRLEN], peer[sizeof(conns[0].peer)];
	const char *unit;
	int n;

	(void)ctx;
	if (sz < sizeof(*e))
		return 0;
	if (printed >= max_events) {
		truncated = 1;
		return 0;
	}
	printed++;
	switch (e->type) {
	case OBS_EXEC:
		unit = unit_of(e->cgid);
		note_unit(unit);
		printf("%+9.3fs EXEC pid=%u comm=%s unit=%s file=%s%s\n", t, e->tgid,
		       e->comm, unit, e->path, e->flags & OBS_F_SEED ? " [seed]" : "");
		break;
	case OBS_EXIT:
		printf("%+9.3fs EXIT pid=%u comm=%s unit=%s\n", t, e->tgid, e->comm,
		       unit_of(e->cgid));
		break;
	case OBS_OPEN:
		printf("%+9.3fs OPEN pid=%u comm=%s path=%s\n", t, e->tgid, e->comm, e->path);
		break;
	case OBS_TCP:
		addr_str(s, sizeof(s), e->family, e->saddr);
		addr_str(d, sizeof(d), e->family, e->daddr);
		n = 0;
		if (is_watch_port(e->sport)) {
			snprintf(peer, sizeof(peer), "%s:%u", d, e->dport);
			n = note_conn(e, peer);
		}
		printf("%+9.3fs TCP  %s:%u -> %s:%u %s -> %s", t, s, e->sport, d, e->dport,
		       e->oldstate < 13 ? tcp_states[e->oldstate] : "?",
		       e->newstate < 13 ? tcp_states[e->newstate] : "?");
		if (n)
			printf(" conn=#%d\n", n);
		else
			printf("\n");
		break;
	}
	return 0;
}

/* Track already-running processes whose comm is a seed (the daemon may
 * have started before the capture). */
static int seed_running(int map_fd, char seeds[][OBS_COMM_LEN], int nseeds)
{
	DIR *dir = opendir("/proc");
	struct dirent *de;
	int n = 0;

	if (!dir)
		return 0;
	while ((de = readdir(dir))) {
		char p[64], comm[OBS_COMM_LEN + 2] = {};
		__u32 pid;
		__u8 one = 1;
		FILE *f;

		if (de->d_name[0] < '1' || de->d_name[0] > '9')
			continue;
		pid = (__u32)strtoul(de->d_name, NULL, 10);
		snprintf(p, sizeof(p), "/proc/%u/comm", pid);
		f = fopen(p, "r");
		if (!f)
			continue;
		if (fgets(comm, sizeof(comm), f)) {
			comm[strcspn(comm, "\n")] = '\0';
			for (int i = 0; i < nseeds; i++)
				if (!strncmp(comm, seeds[i], OBS_COMM_LEN)) {
					if (bpf_map_update_elem(map_fd, &pid, &one, BPF_ANY)) {
						fprintf(stderr, "edge-observe: cannot track pid %u: %s\n",
							pid, strerror(errno));
						seed_failed = 1;
						continue;
					}
					printf("# tracking running pid=%u comm=%s\n", pid, comm);
					n++;
				}
		}
		fclose(f);
	}
	closedir(dir);
	return n;
}

static int add_seed(char seeds[][OBS_COMM_LEN], int *n, const char *name)
{
	if (*n >= MAX_SEEDS || strlen(name) >= OBS_COMM_LEN || !*name)
		return -1;
	memset(seeds[*n], 0, OBS_COMM_LEN);
	memcpy(seeds[(*n)++], name, strlen(name));
	return 0;
}

static __u64 now_ns(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (__u64)ts.tv_sec * 1000000000ull + (__u64)ts.tv_nsec;
}

int main(int argc, char **argv)
{
	char seeds[MAX_SEEDS][OBS_COMM_LEN];
	int nseeds = 0, duration = 0, follow = 0, opens = 0, err, ret = 0, i;
	const char *profile = "custom";
	struct ring_buffer *rb = NULL;
	struct observe_bpf *skel;
	__u64 st[OBS_ST__MAX] = {}, deadline;
	__u8 one = 1;
	char *end;
	long lv;

	for (i = 1; i < argc; i++) {
		const char *a = argv[i], *v = i + 1 < argc ? argv[i + 1] : NULL;

		if (!strcmp(a, "--follow")) {
			follow = 1;
		} else if (!strcmp(a, "--opens")) {
			opens = 1;
		} else if (!v) {
			return usage();
		} else if (!strcmp(a, "--duration")) {
			errno = 0;
			lv = strtol(v, &end, 10);
			if (errno || end == v || *end || lv < 1 || lv > MAX_DURATION)
				return usage();
			duration = (int)lv;
			i++;
		} else if (!strcmp(a, "--max-events")) {
			errno = 0;
			max_events = strtol(v, &end, 10);
			if (errno || end == v || *end || max_events < 1)
				return usage();
			i++;
		} else if (!strcmp(a, "--seed")) {
			if (add_seed(seeds, &nseeds, v))
				return usage();
			i++;
		} else if (!strcmp(a, "--port")) {
			long p;

			errno = 0;
			p = strtol(v, &end, 10);
			if (errno || end == v || *end || p < 1 || p > 65535 || nports >= MAX_PORTS)
				return usage();
			watch_ports[nports++] = (__u16)p;
			i++;
		} else if (!strcmp(a, "--profile")) {
			profile = v;
			if (!strcmp(v, "ssh")) {
				if (add_seed(seeds, &nseeds, "sshd") ||
				    add_seed(seeds, &nseeds, "sshd-session") ||
				    add_seed(seeds, &nseeds, "sshd-auth") || nports >= MAX_PORTS)
					return usage();
				watch_ports[nports++] = 22;
			} else if (!strcmp(v, "rauc")) {
				if (add_seed(seeds, &nseeds, "rauc"))
					return usage();
				follow = opens = 1;
			} else {
				return usage();
			}
			i++;
		} else {
			return usage();
		}
	}
	if (!duration || (!nseeds && !nports))
		return usage();

	skel = observe_bpf__open();
	if (!skel) {
		fprintf(stderr, "edge-observe: open BPF object: %s\n", strerror(errno));
		return 1;
	}
	skel->rodata->cfg_flags = (follow ? OBS_CFG_FOLLOW : 0) | (opens ? OBS_CFG_OPENS : 0);
	err = observe_bpf__load(skel);
	if (err) {
		fprintf(stderr, "edge-observe: load BPF programs: %s (needs root and kernel BTF)\n",
			strerror(-err));
		ret = 3;
		goto out;
	}
	for (i = 0; i < nseeds; i++)
		if (bpf_map__update_elem(skel->maps.seeds, seeds[i], OBS_COMM_LEN, &one, 1, BPF_ANY)) {
			fprintf(stderr, "edge-observe: seed %s: %s\n", seeds[i], strerror(errno));
			ret = 1;
			goto out;
		}
	for (i = 0; i < nports; i++)
		if (bpf_map__update_elem(skel->maps.ports, &watch_ports[i], 2, &one, 1, BPF_ANY)) {
			fprintf(stderr, "edge-observe: port %u: %s\n", watch_ports[i], strerror(errno));
			ret = 1;
			goto out;
		}

	printf("# edge-observe profile=%s duration=%ds follow=%d opens=%d seeds=", profile,
	       duration, follow, opens);
	for (i = 0; i < nseeds; i++)
		printf("%s%s", i ? "," : "", seeds[i]);
	printf(" ports=");
	for (i = 0; i < nports; i++)
		printf("%s%u", i ? "," : "", watch_ports[i]);
	printf("\n");

	/* Attach first, then add running processes: one that execs during the
	 * /proc scan is caught by the exec hook instead of being missed. */
	err = observe_bpf__attach(skel);
	if (err) {
		fprintf(stderr, "edge-observe: attach: %s\n", strerror(-err));
		ret = 3;
		goto out;
	}
	if (nseeds)
		seed_running(bpf_map__fd(skel->maps.tracked), seeds, nseeds);
	rb = ring_buffer__new(bpf_map__fd(skel->maps.events), on_event, NULL, NULL);
	if (!rb) {
		fprintf(stderr, "edge-observe: ring buffer: %s\n", strerror(errno));
		ret = 1;
		goto out;
	}
	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);
	t0_ns = now_ns();
	deadline = t0_ns + (__u64)duration * 1000000000ull;
	printf("# attached; capturing\n");
	fflush(stdout);
	while (!stop && now_ns() < deadline) {
		err = ring_buffer__poll(rb, 200);
		if (err < 0 && err != -EINTR) {
			fprintf(stderr, "edge-observe: poll: %s\n", strerror(-err));
			ret = 1;
			break;
		}
		fflush(stdout);
	}
	observe_bpf__detach(skel);
	ring_buffer__consume(rb);

	for (i = 0; i < OBS_ST__MAX; i++) {
		__u32 k = (__u32)i;

		bpf_map__lookup_elem(skel->maps.stats, &k, sizeof(k), &st[i], sizeof(st[i]), 0);
	}
	for (i = 0; i < nconns; i++) {
		if (conns[i].close_ns)
			printf("# conn=#%d peer=%s unit=%s duration=%.3fs\n", i + 1, conns[i].peer,
			       conns[i].unit[0] ? conns[i].unit : "-",
			       (double)(conns[i].close_ns - conns[i].est_ns) / 1e9);
		else
			printf("# conn=#%d peer=%s unit=%s open-at-end\n", i + 1, conns[i].peer,
			       conns[i].unit[0] ? conns[i].unit : "-");
	}
	{
		int lost = st[OBS_ST_DROPS] || st[OBS_ST_TRACK_FULL] || st[OBS_ST_SOCK_FULL] ||
			   truncated || seed_failed || conns_lost;

		printf("# summary events=%llu printed=%ld drops=%llu tracked=%llu sessions=%d "
		       "track_full=%llu sock_full=%llu sessions_lost=%d status=%s\n",
		       (unsigned long long)st[OBS_ST_EVENTS], printed,
		       (unsigned long long)st[OBS_ST_DROPS], (unsigned long long)st[OBS_ST_TRACKED],
		       nconns, (unsigned long long)st[OBS_ST_TRACK_FULL] + (unsigned long long)seed_failed,
		       (unsigned long long)st[OBS_ST_SOCK_FULL], conns_lost,
		       ret ? "error" : stop ? "interrupted" : lost ? "incomplete" : "complete");
		if (fflush(stdout) || ferror(stdout))
			ret = 1;
		if (!ret && (stop || lost))
			ret = 4;
	}
out:
	ring_buffer__free(rb);
	observe_bpf__destroy(skel);
	return ret;
}
