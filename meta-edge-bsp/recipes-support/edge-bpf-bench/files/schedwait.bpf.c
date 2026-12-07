// SPDX-License-Identifier: GPL-2.0
/* Run-queue wait for a tracked set of processes: time from a thread becoming
 * runnable (wakeup, or preemption while still runnable) until it is switched
 * in, as a per-thread log2 histogram. task_struct is declared with only the
 * fields read; libbpf relocates them against the running kernel's BTF. */
#include <linux/bpf.h>
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_core_read.h>
#include "schedwait.h"

#define TASK_RUNNING 0

typedef struct {
	int counter;
} atomic_t;

struct signal_struct {
	atomic_t live;
} __attribute__((preserve_access_index));

struct task_struct {
	int pid;
	int tgid;
	char comm[16];
	__u64 start_time;
	struct signal_struct *signal;
} __attribute__((preserve_access_index));

struct start_val {
	__u64 ts;
	__u64 preempted;
};

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 4096);
	__type(key, __u32);             /* tgid; removed when the thread group ends */
	__type(value, __u8);
} targets SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 8);
	__type(key, char[SW_COMM_LEN]);
	__type(value, __u8);
} seeds SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 4096);
	__type(key, __u32);             /* tid */
	__type(value, struct start_val);
} start SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 1024);
	__type(key, struct sw_key);
	__type(value, struct sw_hist);
} hists SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_ARRAY);
	__uint(max_entries, SW_ST__MAX);
	__type(key, __u32);
	__type(value, __u64);
} stats SEC(".maps");

static const struct sw_hist zero;

static __always_inline void count(__u32 slot)
{
	__u64 *v = bpf_map_lookup_elem(&stats, &slot);

	if (v)
		__sync_fetch_and_add(v, 1);
}

static __always_inline void target(__u32 tgid)
{
	__u8 one = 1;

	if (bpf_map_update_elem(&targets, &tgid, &one, BPF_ANY))
		count(SW_ST_TARGET_FULL);
}

static __always_inline int targeted(struct task_struct *p)
{
	__u32 tgid = BPF_CORE_READ(p, tgid);

	return bpf_map_lookup_elem(&targets, &tgid) != 0;
}

static __always_inline void mark(struct task_struct *p, __u64 preempted)
{
	struct start_val v = { .ts = bpf_ktime_get_ns(), .preempted = preempted };
	__u32 tid = BPF_CORE_READ(p, pid);

	if (bpf_map_update_elem(&start, &tid, &v, BPF_ANY))
		count(SW_ST_START_FULL);
}

static __always_inline __u32 log2_us(__u64 ns)
{
	__u64 us = ns / 1000;
	__u32 slot = 0;

	/* bounded loop: slot = floor(log2(us)) + 1, 0 for < 1 us */
	for (int i = 0; i < SW_SLOTS - 1 && us; i++) {
		us >>= 1;
		slot++;
	}
	return slot < SW_SLOTS ? slot : SW_SLOTS - 1;
}

SEC("tp_btf/sched_wakeup")
int sw_wakeup(__u64 *ctx)
{
	struct task_struct *p = (void *)ctx[0];

	if (targeted(p))
		mark(p, 0);
	return 0;
}

SEC("tp_btf/sched_wakeup_new")
int sw_wakeup_new(__u64 *ctx)
{
	struct task_struct *p = (void *)ctx[0];

	if (targeted(p))
		mark(p, 0);
	return 0;
}

SEC("tp_btf/sched_switch")
int sw_switch(__u64 *ctx)
{
	struct task_struct *prev = (void *)ctx[1], *next = (void *)ctx[2];
	unsigned int prev_state = (unsigned int)ctx[3];
	int preempt = (int)ctx[0];
	struct sw_key key = {};
	struct start_val *sv;
	struct sw_hist *h;
	__u64 delta;
	__u32 tid;

	/* A preempted task stays on the run queue even when it had already set a
	 * sleeping state before schedule(). */
	if ((preempt || prev_state == TASK_RUNNING) && targeted(prev))
		mark(prev, 1);
	if (!targeted(next))
		return 0;
	tid = BPF_CORE_READ(next, pid);
	sv = bpf_map_lookup_elem(&start, &tid);
	if (!sv)
		return 0;
	delta = bpf_ktime_get_ns() - sv->ts;
	key.tid = tid;
	key.start_ns = BPF_CORE_READ(next, start_time);
	h = bpf_map_lookup_elem(&hists, &key);
	if (!h) {
		if (bpf_map_update_elem(&hists, &key, &zero, BPF_NOEXIST) &&
		    !bpf_map_lookup_elem(&hists, &key))
			count(SW_ST_HIST_FULL);
		h = bpf_map_lookup_elem(&hists, &key);
		if (!h)
			goto out;
		h->tid = tid;
		h->tgid = BPF_CORE_READ(next, tgid);
	}
	/* latest name: a thread renamed by exec reports the program it became */
	BPF_CORE_READ_STR_INTO(&h->comm, next, comm);
	__sync_fetch_and_add(&h->count, 1);
	__sync_fetch_and_add(&h->sum_ns, delta);
	if (sv->preempted)
		__sync_fetch_and_add(&h->preempted, 1);
	if (delta > h->max_ns)
		h->max_ns = delta;
	__sync_fetch_and_add(&h->slots[log2_us(delta)], 1);
	count(SW_ST_SAMPLES);
out:
	bpf_map_delete_elem(&start, &tid);
	return 0;
}

/* A seeded name starting, or a child of a tracked process, becomes a target. */
SEC("tp_btf/sched_process_exec")
int sw_exec(__u64 *ctx)
{
	struct task_struct *p = (void *)ctx[0];
	char comm[SW_COMM_LEN] = {};

	BPF_CORE_READ_STR_INTO(&comm, p, comm);
	if (!bpf_map_lookup_elem(&seeds, comm))
		return 0;
	target(BPF_CORE_READ(p, tgid));
	return 0;
}

SEC("tp_btf/sched_process_fork")
int sw_fork(__u64 *ctx)
{
	struct task_struct *parent = (void *)ctx[0], *child = (void *)ctx[1];

	if (!targeted(parent))
		return 0;
	/* a new thread shares its parent's tgid, which is already a target */
	target(BPF_CORE_READ(child, tgid));
	return 0;
}

/* do_exit() decrements signal->live before this tracepoint: 0 means the last
 * thread of the group is exiting, so the tgid stops being a target and a
 * later process reusing it is not measured by mistake. */
SEC("tp_btf/sched_process_exit")
int sw_exit(__u64 *ctx)
{
	struct task_struct *p = (void *)ctx[0];
	__u32 tid = BPF_CORE_READ(p, pid), tgid = BPF_CORE_READ(p, tgid);

	bpf_map_delete_elem(&start, &tid);
	if (BPF_CORE_READ(p, signal, live.counter) == 0)
		bpf_map_delete_elem(&targets, &tgid);
	return 0;
}

char LICENSE[] SEC("license") = "GPL";
