// SPDX-License-Identifier: GPL-2.0
/* IPv4 TCP connect() allowlist for one cgroup: an exact address:port pair
 * in the map connects; any other IPv4 TCP connect fails with EPERM. */
#include <linux/bpf.h>
#include <linux/in.h>
#include <bpf/bpf_helpers.h>

struct allow_key {
	__u32 addr;   /* network byte order */
	__u16 port;   /* network byte order */
	__u16 pad;
};

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 64);
	__type(key, struct allow_key);
	__type(value, __u8);
} allow SEC(".maps");

/* 0: allowed, 1: denied, 2: not IPv4 TCP (passed) */
struct {
	__uint(type, BPF_MAP_TYPE_ARRAY);
	__uint(max_entries, 3);
	__type(key, __u32);
	__type(value, __u64);
} stats SEC(".maps");

static __always_inline void count(__u32 slot)
{
	__u64 *v = bpf_map_lookup_elem(&stats, &slot);

	if (v)
		__sync_fetch_and_add(v, 1);
}

SEC("cgroup/connect4")
int netguard_connect4(struct bpf_sock_addr *ctx)
{
	struct allow_key k = {};

	if (ctx->protocol != IPPROTO_TCP) {
		count(2);
		return 1;
	}
	k.addr = ctx->user_ip4;
	k.port = (__u16)ctx->user_port;
	if (bpf_map_lookup_elem(&allow, &k)) {
		count(0);
		return 1;
	}
	count(1);
	return 0;
}

char LICENSE[] SEC("license") = "GPL";
