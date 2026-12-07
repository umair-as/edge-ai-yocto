// SPDX-License-Identifier: MIT
/*
 * edge-netguard-probe connect A.B.C.D PORT [--require PIN]
 *   exit 0 connected, 13 EPERM, 1 other error, 3 setup failure: the pinned
 *   program PIN is not in effect for connect4 on this process's cgroup.
 * edge-netguard-probe listen A.B.C.D PORT
 *   accept and close connections until killed.
 *
 * --require exists because systemd starts a unit whose BPFProgram= pin is
 * missing anyway ("bpf-foreign: ... does not exist, skipping"): without the
 * check, a missing policy reads as "everything allowed".
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <bpf/bpf.h>

static int pin_in_effect(const char *pin)
{
	struct bpf_prog_info info = {};
	__u32 len = sizeof(info), ids[64], n = 64, i;
	char line[4096], path[4200];
	int fd, cg, found = 0;
	FILE *f;

	fd = bpf_obj_get(pin);
	if (fd < 0) {
		fprintf(stderr, "setup failure: no pinned program at %s (%s)\n", pin, strerror(errno));
		return 0;
	}
	if (bpf_prog_get_info_by_fd(fd, &info, &len)) {
		fprintf(stderr, "setup failure: cannot read %s (%s)\n", pin, strerror(errno));
		close(fd);
		return 0;
	}
	close(fd);
	f = fopen("/proc/self/cgroup", "r");
	if (!f || !fgets(line, sizeof(line), f) || strncmp(line, "0::", 3)) {
		fprintf(stderr, "setup failure: no cgroup v2 path for this process\n");
		if (f)
			fclose(f);
		return 0;
	}
	fclose(f);
	line[strcspn(line, "\n")] = '\0';
	snprintf(path, sizeof(path), "/sys/fs/cgroup%s", line + 3);
	cg = open(path, O_RDONLY | O_DIRECTORY);
	if (cg < 0 || bpf_prog_query(cg, BPF_CGROUP_INET4_CONNECT, BPF_F_QUERY_EFFECTIVE, NULL, ids, &n)) {
		fprintf(stderr, "setup failure: cannot query %s (%s)\n", path, strerror(errno));
		if (cg >= 0)
			close(cg);
		return 0;
	}
	close(cg);
	for (i = 0; i < n; i++)
		found |= ids[i] == info.id;
	if (found)
		printf("policy in effect: program %u (%s) on %s\n", info.id, pin, path);
	else
		fprintf(stderr, "setup failure: program %u (%s) is not attached to %s\n", info.id, pin, path);
	return found;
}

int main(int argc, char **argv)
{
	struct sockaddr_in sa = { .sin_family = AF_INET };
	int fd, one = 1, err;
	long port = 0;
	char *end = NULL;

	if (argc == 4 || argc == 6) {
		errno = 0;
		port = strtol(argv[3], &end, 10);
	}
	if ((argc != 4 && argc != 6) || inet_pton(AF_INET, argv[2], &sa.sin_addr) != 1 ||
	    errno || !end || *end || end == argv[3] || port < 1 || port > 65535 ||
	    (argc == 6 && strcmp(argv[4], "--require"))) {
		fprintf(stderr, "usage: edge-netguard-probe connect A.B.C.D PORT [--require PIN]\n"
				"       edge-netguard-probe listen A.B.C.D PORT\n");
		return 2;
	}
	sa.sin_port = htons((unsigned short)port);
	if (!strcmp(argv[1], "connect")) {
		if (argc == 6 && !pin_in_effect(argv[5]))
			return 3;
		fd = socket(AF_INET, SOCK_STREAM, 0);
		if (fd < 0) {
			perror("socket");
			return 1;
		}
		if (connect(fd, (struct sockaddr *)&sa, sizeof(sa)) == 0) {
			printf("connect %s:%s: connected\n", argv[2], argv[3]);
			return 0;
		}
		err = errno;
		printf("connect %s:%s: errno=%d (%s)\n", argv[2], argv[3], err, strerror(err));
		return err == EPERM ? 13 : 1;
	}
	if (!strcmp(argv[1], "listen") && argc == 4) {
		fd = socket(AF_INET, SOCK_STREAM, 0);
		if (fd < 0 || setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one)) ||
		    bind(fd, (struct sockaddr *)&sa, sizeof(sa)) || listen(fd, 16)) {
			perror("listen");
			return 1;
		}
		printf("listening on %s:%s\n", argv[2], argv[3]);
		fflush(stdout);
		for (;;) {
			int c = accept(fd, NULL, NULL);

			if (c >= 0)
				close(c);
		}
	}
	return 2;
}
