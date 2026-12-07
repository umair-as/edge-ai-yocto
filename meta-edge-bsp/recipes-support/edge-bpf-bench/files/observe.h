/* SPDX-License-Identifier: MIT */
/* Event record shared by observe.bpf.c and edge-observe.c. */
#ifndef OBSERVE_H
#define OBSERVE_H

#include <linux/types.h>

#define OBS_COMM_LEN 16
#define OBS_PATH_LEN 160

enum obs_type { OBS_EXEC = 1, OBS_EXIT, OBS_OPEN, OBS_TCP };

#define OBS_F_SEED 0x1          /* exec matched a seed name */

/* config flags (rodata) */
#define OBS_CFG_FOLLOW 0x1      /* track children of seeded processes */
#define OBS_CFG_OPENS  0x2      /* report openat() by tracked processes */

/* stats slots */
enum { OBS_ST_EVENTS, OBS_ST_DROPS, OBS_ST_TRACKED, OBS_ST_TRACK_FULL, OBS_ST_SOCK_FULL,
       OBS_ST__MAX };

struct obs_event {
	__u64 ts_ns;
	__u64 cgid;
	__u64 sk;
	__u32 type;
	__u32 flags;
	__u32 pid;
	__u32 tgid;
	__u16 family;
	__u16 sport;            /* host order */
	__u16 dport;            /* host order */
	__u8 oldstate;
	__u8 newstate;
	__u8 saddr[16];         /* v4 in the first 4 bytes when family is AF_INET */
	__u8 daddr[16];
	char comm[OBS_COMM_LEN];
	char path[OBS_PATH_LEN];
};

#endif
