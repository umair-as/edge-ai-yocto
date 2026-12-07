// SPDX-License-Identifier: MIT
/* edge-netguard-ctl: validate an allowlist, load and pin the connect4 program
 * with it, print its counters, or remove the pins. Attaching is left to
 * systemd (BPFProgram=). Exit 0 ok, 1 runtime failure, 2 bad usage or policy. */
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <sys/stat.h>
#include <bpf/bpf.h>
#include <bpf/libbpf.h>
#include "netguard.skel.h"

/* Must match max_entries of the allow map in netguard.bpf.c. */
#define MAX_RULES 64

struct allow_key { __u32 addr; __u16 port; __u16 pad; };

static int usage(void)
{
	fprintf(stderr,
		"usage: edge-netguard-ctl load DIR A.B.C.D:PORT [...]   (1-%d rules, PORT 1-65535)\n"
		"       edge-netguard-ctl stats DIR\n"
		"       edge-netguard-ctl unload DIR\n", MAX_RULES);
	return 2;
}

static int path(char *buf, size_t n, const char *dir, const char *name)
{
	return snprintf(buf, n, "%s/%s", dir, name) >= (int)n ? -1 : 0;
}

static int parse_rule(const char *rule, struct allow_key *k)
{
	char ip[64], *colon, *end;
	long port;

	memset(k, 0, sizeof(*k));
	if (snprintf(ip, sizeof(ip), "%s", rule) >= (int)sizeof(ip))
		return -1;
	colon = strrchr(ip, ':');
	if (!colon || !colon[1])
		return -1;
	*colon = '\0';
	errno = 0;
	port = strtol(colon + 1, &end, 10);
	if (errno || *end || port < 1 || port > 65535 || inet_pton(AF_INET, ip, &k->addr) != 1)
		return -1;
	k->port = htons((unsigned short)port);
	return 0;
}

static int unload(const char *dir);

static int load(const char *dir, int n, char **rules)
{
	struct allow_key keys[MAX_RULES];
	struct bpf_prog_info info = {};
	__u32 len = sizeof(info);
	struct netguard_bpf *skel;
	char p[4096];
	__u8 one = 1;
	int i, j;

	if (n < 1 || n > MAX_RULES) {
		fprintf(stderr, "edge-netguard-ctl: policy has %d rules; allowed 1-%d\n", n, MAX_RULES);
		return 2;
	}
	for (i = 0; i < n; i++) {
		if (parse_rule(rules[i], &keys[i])) {
			fprintf(stderr, "edge-netguard-ctl: bad rule '%s' (want A.B.C.D:PORT)\n", rules[i]);
			return 2;
		}
		for (j = 0; j < i; j++)
			if (!memcmp(&keys[i], &keys[j], sizeof(keys[i]))) {
				fprintf(stderr, "edge-netguard-ctl: duplicate rule '%s'\n", rules[i]);
				return 2;
			}
	}
	if (access(dir, F_OK) == 0) {
		fprintf(stderr, "edge-netguard-ctl: %s exists; unload it first\n", dir);
		return 1;
	}
	skel = netguard_bpf__open_and_load();
	if (!skel) {
		fprintf(stderr, "edge-netguard-ctl: load failed: %s\n", strerror(errno));
		return 1;
	}
	for (i = 0; i < n; i++)
		if (bpf_map__update_elem(skel->maps.allow, &keys[i], sizeof(keys[i]), &one, sizeof(one), BPF_NOEXIST)) {
			fprintf(stderr, "edge-netguard-ctl: map update failed for %s\n", rules[i]);
			goto fail;
		}
	if (mkdir(dir, 0700)) {
		fprintf(stderr, "edge-netguard-ctl: mkdir %s: %s\n", dir, strerror(errno));
		goto fail;
	}
	if (path(p, sizeof(p), dir, "connect4") || bpf_program__pin(skel->progs.netguard_connect4, p) ||
	    path(p, sizeof(p), dir, "allow") || bpf_map__pin(skel->maps.allow, p) ||
	    path(p, sizeof(p), dir, "stats") || bpf_map__pin(skel->maps.stats, p)) {
		fprintf(stderr, "edge-netguard-ctl: pin under %s failed\n", dir);
		/* remove the pins this call made, or the program outlives the failure */
		unload(dir);
		netguard_bpf__destroy(skel);
		return 1;
	}
	bpf_prog_get_info_by_fd(bpf_program__fd(skel->progs.netguard_connect4), &info, &len);
	for (i = 0; i < n; i++)
		printf("allow %s\n", rules[i]);
	printf("pinned program id %u at %s/connect4\n", info.id, dir);
	netguard_bpf__destroy(skel);
	return 0;
fail:
	netguard_bpf__destroy(skel);
	return 1;
}

static int stats(const char *dir)
{
	static const char *names[] = { "allowed", "denied", "passed (not IPv4 TCP)" };
	char p[4096];
	int fd;
	__u32 i;

	if (path(p, sizeof(p), dir, "stats") || (fd = bpf_obj_get(p)) < 0) {
		fprintf(stderr, "edge-netguard-ctl: no stats pin under %s\n", dir);
		return 1;
	}
	for (i = 0; i < 3; i++) {
		__u64 v = 0;

		bpf_map_lookup_elem(fd, &i, &v);
		printf("%s: %llu\n", names[i], (unsigned long long)v);
	}
	close(fd);
	return 0;
}

static int unload(const char *dir)
{
	static const char *pins[] = { "connect4", "allow", "stats" };
	char p[4096];
	int i, rc = 0;

	for (i = 0; i < 3; i++)
		if (!path(p, sizeof(p), dir, pins[i]) && unlink(p) && errno != ENOENT) {
			fprintf(stderr, "edge-netguard-ctl: unlink %s: %s\n", p, strerror(errno));
			rc = 1;
		}
	if (rmdir(dir) && errno != ENOENT) {
		fprintf(stderr, "edge-netguard-ctl: rmdir %s: %s\n", dir, strerror(errno));
		rc = 1;
	}
	return rc;
}

int main(int argc, char **argv)
{
	if (argc >= 3 && !strcmp(argv[1], "load"))
		return load(argv[2], argc - 3, argv + 3);
	if (argc == 3 && !strcmp(argv[1], "stats"))
		return stats(argv[2]);
	if (argc == 3 && !strcmp(argv[1], "unload"))
		return unload(argv[2]);
	return usage();
}
