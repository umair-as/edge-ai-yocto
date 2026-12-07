# edge-netguard: per-service IPv4 TCP egress allowlist

A `cgroup/connect4` eBPF program that lets a systemd service connect only to
listed IPv4 address:port pairs. It is loaded and pinned once, then attached to
any unit with `BPFProgram=`. Bench tooling: nothing starts it at boot.

## Traffic scope

Covered: `connect()` on IPv4 TCP sockets (`AF_INET`, `IPPROTO_TCP`) by any
process in the unit's cgroup or its child cgroups. A listed pair connects; any
other IPv4 TCP connect fails with `EPERM`. Rules are exact `A.B.C.D:PORT`
pairs: no wildcards, 1-64 rules, duplicates refused before anything loads.

Not covered:
- IPv6, including IPv4-mapped addresses on `AF_INET6` sockets (no `connect6`
  program is attached).
- UDP and other protocols (passed, and counted as "not IPv4 TCP").
- Inbound connections (listen/accept), and connections made before attachment.
- Processes outside the unit, and names: rules are addresses, not hostnames.
- A process with `CAP_SYS_ADMIN`/`CAP_BPF` in the unit can detach the program;
  this is a policy for a cooperating service, not a sandbox against root.

## Setup failure is not a deny

If the `BPFProgram=` pin does not exist, systemd logs
`bpf-foreign: foreign program ... does not exist, skipping` and starts the
unit without the program. Check that the policy is in effect before trusting a
result: `edge-netguard-probe ... --require PIN` exits 3 when the pinned program
is not attached to its own cgroup, before it calls `connect()`; when it is, the
probe prints the matched program ID.

## Demo (run as root)

    edge-netguard-demo

It prints the traffic scope, starts two loopback listeners (18080 allowed,
18081 other) and proves both reachable, pins the allowlist, then shows inside a
transient unit: 18080 connects, 18081 gets `EPERM`; outside the unit both still
connect; a missing pin is reported as a setup failure. Each run uses its own pin
directory and unit names, removes them on success, failure and Ctrl-C, checks
that no `netguard_connect4` program is still loaded (by name, so a second
netguard user on the host fails it), and ends with one `RESULT:` line. Exit 0 all checks passed, 1 a check failed, 2 setup
failure (no policy result), 130/143 interrupted. Other ports:
`--allow-port N --other-port N`; a port already in use is a setup failure.

## Using it for a service

    edge-netguard-ctl load /sys/fs/bpf/myservice 10.0.0.5:443 127.0.0.1:5432
    # in the unit, or a drop-in:
    [Service]
    BPFProgram=connect4:/sys/fs/bpf/myservice/connect4
    # after stopping the service:
    edge-netguard-ctl unload /sys/fs/bpf/myservice

`edge-netguard-ctl stats DIR` prints allowed, denied and passed counts.
Pins live in bpffs (`/sys/fs/bpf`), so they are gone after a reboot.
