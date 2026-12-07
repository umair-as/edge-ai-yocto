# edge-observe: bounded activity capture by systemd unit

A read-only eBPF capture of what a chosen set of processes does: program
starts and exits (labelled with the systemd unit, the cgroup, they ran in),
files they open, and TCP state changes. It runs for a fixed time, prints one line
per event and a summary, and leaves nothing loaded afterwards.

It hooks only kernel tracepoints (`sched_process_exec`, `sched_process_fork`,
`sched_process_exit`, `syscalls:sys_enter_openat`, `sock:inet_sock_set_state`).
Their record layout differs between kernel versions, so libbpf relocates the
fields against the running kernel's BTF when it loads the program
(`/sys/kernel/btf/vmlinux`, present in images built with `BPF=1`).

## What is tracked

- **Seeds**: processes whose command name matches a `--seed`, when they start
  during the capture or are already running when it starts.
- **Children** (`--follow`): processes a tracked process forks.
- **Opens** (`--opens`): `openat()` paths of tracked processes.
- **TCP**: state changes on the `--port` ports, and on sockets a tracked
  process opened.

Never captured: packet payloads, command-line arguments, environment, file
contents. The `ssh` profile does not follow children, so the shell and the
commands of a login are not traced.

## Profiles (run as root)

    edge-observe --profile ssh --duration 60

Seeds `sshd`, `sshd-session` and `sshd-auth`, and watches TCP port 22. With
socket-activated sshd (`sshd.socket`, `Accept=yes`) every connection gets its
own `sshd@<n>-<local>-<peer>.service` unit; the summary pairs each connection
with that unit by peer address and port. Whether the login succeeded comes
from the client and the journal (`journalctl -u 'sshd@*'`), not from this
tool.

    edge-observe --profile rauc --duration 600

Seeds `rauc` (the CLI and the running service), follows children and reports
their opens and the TCP connections they make, for example a streamed bundle
download. Update outcomes come from `rauc status` and the journal; the capture
explains the activity along the way.

Custom: `--seed COMM` (up to 8), `--port N` (up to 8), `--follow`, `--opens`,
`--max-events N` (default 2000). `--duration` is required, 1-600 seconds.

## Example (ssh profile, one login running `true`)

    # edge-observe profile=ssh duration=15s follow=0 opens=0 seeds=sshd,sshd-session,sshd-auth ports=22
    # attached; capturing
       +3.950s TCP  192.0.2.10:22 -> 198.51.100.7:58172 LISTEN -> SYN_RECV conn=#1
       +3.951s TCP  192.0.2.10:22 -> 198.51.100.7:58172 SYN_RECV -> ESTABLISHED conn=#1
       +3.973s EXEC pid=8400 comm=sshd unit=sshd@54-18-192.0.2.10:22-198.51.100.7:58172.service file=/usr/sbin/sshd [seed]
       +3.980s EXEC pid=8400 comm=sshd-session unit=sshd@54-18-192.0.2.10:22-198.51.100.7:58172.service file=/usr/libexec/sshd-session [seed]
       +3.986s EXEC pid=8402 comm=sshd-auth unit=sshd@54-18-192.0.2.10:22-198.51.100.7:58172.service file=/usr/libexec/sshd-auth [seed]
       +4.726s EXIT pid=8402 comm=sshd-auth unit=sshd@54-18-192.0.2.10:22-198.51.100.7:58172.service
       +4.771s TCP  192.0.2.10:22 -> 198.51.100.7:58172 ESTABLISHED -> CLOSE_WAIT conn=#1
       +4.773s EXIT pid=8400 comm=sshd-session unit=session-c54.scope
       +4.775s TCP  192.0.2.10:22 -> 198.51.100.7:58172 CLOSE_WAIT -> LAST_ACK conn=#1
       +4.776s TCP  192.0.2.10:22 -> 198.51.100.7:58172 LAST_ACK -> CLOSE conn=#1
    # conn=#1 peer=198.51.100.7:58172 unit=sshd@54-18-192.0.2.10:22-198.51.100.7:58172.service duration=0.825s
    # summary events=10 printed=10 drops=0 tracked=2 sessions=1 track_full=0 sock_full=0 sessions_lost=0 status=complete

`sshd-session` ends in `session-c54.scope` because PAM moves the session into
a logind scope after authentication. `unit=-` means the cgroup was already gone
when the event was printed.

## Exit status and limits

Exit 0 complete, 1 runtime failure, 2 bad usage, 3 load or attach failure
(not root, or no kernel BTF), 4 incomplete: events were dropped
(`drops=` in the summary), a tracking map filled (`track_full=`, 4096
processes; `sock_full=`, 4096 sockets), more than 64 sessions arrived
(`sessions_lost=`), output hit `--max-events`, or the capture was
interrupted. Only exit 0 means the event list is the whole story.

- Seeds match the 15-character command name, which a process can set itself:
  this is a bench diagnostic, not a security audit trail.
- A TCP state change that happens in interrupt context (for example the
  handshake completing) carries no process; it is attributed by port or by the
  socket's tracked owner.
- Program names are those after `exec`; an `openat()` between `fork` and
  `exec` can print an empty path.

Nothing is pinned. After exit, `bpftool prog show` lists no `obs_*` programs.
