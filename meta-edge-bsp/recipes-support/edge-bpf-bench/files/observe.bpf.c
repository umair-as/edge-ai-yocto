// SPDX-License-Identifier: GPL-2.0
/* Read-only activity capture on stable tracepoints: process exec/exit and
 * openat() for a tracked process set, and TCP state changes for chosen ports
 * or for sockets a tracked process opened. Tracepoint records are declared
 * here with preserve_access_index, so libbpf relocates the field offsets
 * against the running kernel's BTF (their layout differs between kernels). */
#include <linux/bpf.h>
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_core_read.h>
#include "observe.h"

#define AF_INET 2
#define AF_INET6 10
#define IPPROTO_TCP 6
#define TCP_SYN_SENT 2
#define TCP_CLOSE 7

struct trace_entry {
	unsigned short type;
	unsigned char flags;
	unsigned char preempt_count;
	int pid;
} __attribute__((preserve_access_index));

struct trace_event_raw_sched_process_exec {
	struct trace_entry ent;
	__u32 __data_loc_filename;
	int pid;
	int old_pid;
} __attribute__((preserve_access_index));

typedef struct {
	int counter;
} atomic_t;

struct signal_struct {
	atomic_t live;
} __attribute__((preserve_access_index));

struct task_struct {
	int pid;
	int tgid;
	struct signal_struct *signal;
} __attribute__((preserve_access_index));

struct trace_event_raw_inet_sock_set_state {
	struct trace_entry ent;
	const void *skaddr;
	int oldstate;
	int newstate;
	__u16 sport;
	__u16 dport;
	__u16 family;
	__u16 protocol;
	__u8 saddr[4];
	__u8 daddr[4];
	__u8 saddr_v6[16];
	__u8 daddr_v6[16];
} __attribute__((preserve_access_index));

/* Per-syscall enter record: common header, syscall nr, then six args. */
struct trace_event_raw_sys_enter {
	struct trace_entry ent;
	long id;
	unsigned long args[6];
} __attribute__((preserve_access_index));

const volatile __u32 cfg_flags = 0;

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 8);
	__type(key, char[OBS_COMM_LEN]);
	__type(value, __u8);
} seeds SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 8);
	__type(key, __u16);
	__type(value, __u8);
} ports SEC(".maps");

/* Plain hash maps: a full map fails the insert, which is counted and makes
 * the capture incomplete; an LRU map would evict an entry silently. */
struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 4096);
	__type(key, __u32);             /* tgid; removed when the thread group ends */
	__type(value, __u8);
} tracked SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 4096);
	__type(key, __u64);             /* socket; removed at TCP_CLOSE */
	__type(value, __u8);
} socks SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_ARRAY);
	__uint(max_entries, OBS_ST__MAX);
	__type(key, __u32);
	__type(value, __u64);
} stats SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_RINGBUF);
	__uint(max_entries, 256 * 1024);
} events SEC(".maps");

static __always_inline void count(__u32 slot)
{
	__u64 *v = bpf_map_lookup_elem(&stats, &slot);

	if (v)
		__sync_fetch_and_add(v, 1);
}

static __always_inline struct obs_event *start(__u32 type)
{
	struct obs_event *e = bpf_ringbuf_reserve(&events, sizeof(*e), 0);
	__u64 id = bpf_get_current_pid_tgid();

	if (!e) {
		count(OBS_ST_DROPS);
		return 0;
	}
	__builtin_memset(e, 0, sizeof(*e));
	e->ts_ns = bpf_ktime_get_ns();
	e->cgid = bpf_get_current_cgroup_id();
	e->type = type;
	e->pid = (__u32)id;
	e->tgid = id >> 32;
	bpf_get_current_comm(e->comm, sizeof(e->comm));
	return e;
}

static __always_inline void submit(struct obs_event *e)
{
	count(OBS_ST_EVENTS);
	bpf_ringbuf_submit(e, 0);
}

static __always_inline int is_tracked(__u32 tgid)
{
	return bpf_map_lookup_elem(&tracked, &tgid) != 0;
}

static __always_inline void track(__u32 tgid)
{
	__u8 one = 1;

	if (is_tracked(tgid))
		return;
	if (bpf_map_update_elem(&tracked, &tgid, &one, BPF_NOEXIST) == 0)
		count(OBS_ST_TRACKED);
	else if (!is_tracked(tgid))
		count(OBS_ST_TRACK_FULL);
}

SEC("tracepoint/sched/sched_process_exec")
int obs_exec(struct trace_event_raw_sched_process_exec *ctx)
{
	__u32 tgid = bpf_get_current_pid_tgid() >> 32;
	char comm[OBS_COMM_LEN] = {};
	struct obs_event *e;
	__u32 flags = 0;
	__u16 off;

	bpf_get_current_comm(comm, sizeof(comm));
	if (bpf_map_lookup_elem(&seeds, comm)) {
		track(tgid);
		flags = OBS_F_SEED;
	} else if (!((cfg_flags & OBS_CFG_FOLLOW) && is_tracked(tgid))) {
		return 0;
	}
	e = start(OBS_EXEC);
	if (!e)
		return 0;
	e->flags = flags;
	off = BPF_CORE_READ(ctx, __data_loc_filename) & 0xffff;
	bpf_probe_read_kernel_str(e->path, sizeof(e->path), (void *)ctx + off);
	submit(e);
	return 0;
}

/* BTF-typed, to read the child task: a new thread shares the parent's tgid
 * and adds nothing to track; only a new process does. */
SEC("tp_btf/sched_process_fork")
int obs_fork(__u64 *ctx)
{
	struct task_struct *child = (void *)ctx[1];
	__u32 parent = bpf_get_current_pid_tgid() >> 32;
	__u32 tgid;

	if (!(cfg_flags & OBS_CFG_FOLLOW) || !is_tracked(parent))
		return 0;
	tgid = BPF_CORE_READ(child, tgid);
	if (tgid != parent)
		track(tgid);
	return 0;
}

/* EXIT is reported when the leader exits. do_exit() decrements signal->live
 * before this tracepoint, so 0 means the last thread is exiting: only then is
 * the tgid dropped, keeping surviving threads tracked and a later process
 * reusing the tgid untracked. */
SEC("tracepoint/sched/sched_process_exit")
int obs_exit(void *ctx)
{
	struct task_struct *task = (void *)bpf_get_current_task();
	__u64 id = bpf_get_current_pid_tgid();
	__u32 tgid = id >> 32;
	struct obs_event *e;

	if (!is_tracked(tgid))
		return 0;
	if ((__u32)id == tgid) {
		e = start(OBS_EXIT);
		if (e)
			submit(e);
	}
	if (BPF_CORE_READ(task, signal, live.counter) == 0)
		bpf_map_delete_elem(&tracked, &tgid);
	return 0;
}

SEC("tracepoint/syscalls/sys_enter_openat")
int obs_openat(struct trace_event_raw_sys_enter *ctx)
{
	__u32 tgid = bpf_get_current_pid_tgid() >> 32;
	struct obs_event *e;

	if (!(cfg_flags & OBS_CFG_OPENS) || !is_tracked(tgid))
		return 0;
	e = start(OBS_OPEN);
	if (!e)
		return 0;
	bpf_probe_read_user_str(e->path, sizeof(e->path),
				(const char *)BPF_CORE_READ(ctx, args[1]));
	submit(e);
	return 0;
}

SEC("tracepoint/sock/inet_sock_set_state")
int obs_tcp(struct trace_event_raw_inet_sock_set_state *ctx)
{
	__u64 sk = (__u64)BPF_CORE_READ(ctx, skaddr);
	__u16 sport = BPF_CORE_READ(ctx, sport);
	__u16 dport = BPF_CORE_READ(ctx, dport);
	int newstate = BPF_CORE_READ(ctx, newstate);
	__u32 tgid = bpf_get_current_pid_tgid() >> 32;
	struct obs_event *e;
	__u8 one = 1;

	if (BPF_CORE_READ(ctx, protocol) != IPPROTO_TCP)
		return 0;
	if (bpf_map_lookup_elem(&ports, &sport) || bpf_map_lookup_elem(&ports, &dport)) {
		/* listened-for port */
	} else if (bpf_map_lookup_elem(&socks, &sk)) {
		/* socket a tracked process opened */
	} else if (newstate == TCP_SYN_SENT && is_tracked(tgid)) {
		if (bpf_map_update_elem(&socks, &sk, &one, BPF_ANY))
			count(OBS_ST_SOCK_FULL);
	} else {
		return 0;
	}
	if (newstate == TCP_CLOSE)
		bpf_map_delete_elem(&socks, &sk);
	e = start(OBS_TCP);
	if (!e)
		return 0;
	e->sk = sk;
	e->family = BPF_CORE_READ(ctx, family);
	e->sport = sport;
	e->dport = dport;
	e->oldstate = BPF_CORE_READ(ctx, oldstate);
	e->newstate = newstate;
	if (e->family == AF_INET6) {
		BPF_CORE_READ_INTO(&e->saddr, ctx, saddr_v6);
		BPF_CORE_READ_INTO(&e->daddr, ctx, daddr_v6);
	} else {
		BPF_CORE_READ_INTO(&e->saddr[0], ctx, saddr);
		BPF_CORE_READ_INTO(&e->daddr[0], ctx, daddr);
	}
	submit(e);
	return 0;
}

char LICENSE[] SEC("license") = "GPL";
