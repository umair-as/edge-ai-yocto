/* SPDX-License-Identifier: MIT */
/* Per-thread record shared by schedwait.bpf.c and edge-schedwait.c. */
#ifndef SCHEDWAIT_H
#define SCHEDWAIT_H

#include <linux/types.h>

#define SW_COMM_LEN 16
#define SW_SLOTS 32             /* log2(microseconds) buckets */

enum { SW_ST_SAMPLES, SW_ST_START_FULL, SW_ST_HIST_FULL, SW_ST_TARGET_FULL, SW_ST__MAX };

/* A thread is its tid plus its start time, so a reused tid gets its own row. */
struct sw_key {
	__u32 tid;
	__u32 pad;
	__u64 start_ns;
};

struct sw_hist {
	__u32 tgid;
	__u32 tid;
	__u64 count;
	__u64 sum_ns;
	__u64 max_ns;
	__u64 preempted;        /* waits that started at a switch-out while runnable */
	char comm[SW_COMM_LEN];
	__u32 slots[SW_SLOTS];
};

#endif
