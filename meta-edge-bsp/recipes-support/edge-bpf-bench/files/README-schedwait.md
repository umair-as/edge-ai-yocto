# edge-schedwait: run-queue wait per thread

Measures how long the threads of chosen processes wait for a CPU: the time
from becoming runnable (woken up, or preempted while still runnable) until
they are switched in. This is run-queue latency, the time a ready thread spends
waiting rather than running. Results are per thread: wait count, how many
waits began with a preemption, mean, median and 99th percentile (upper bound
of the log2 microsecond bucket), and maximum, plus a histogram over all
threads.

It uses the BTF tracepoints `sched_wakeup`, `sched_wakeup_new`, `sched_switch`,
`sched_process_exec` and `sched_process_fork`. The few `task_struct` fields it
reads are relocated against the running kernel's BTF
(`/sys/kernel/btf/vmlinux`, present in images built with `BPF=1`).

## Choosing the threads (run as root)

    edge-schedwait --duration 30 --seed myapp        # processes named myapp, running or started
    edge-schedwait --duration 30 --pid 1234          # one process and its threads
    edge-schedwait -- myapp --args                   # a command, its threads and children,
                                                     # until it exits (limit 600 s)
    edge-schedwait --profile dxm1 -- dxrun -m MODEL ...  # DX-M1 client and runtime daemon

`--profile dxm1` adds the DX-M1 client (`dxrun`) and runtime daemon (`dxrtd`)
as seeds. `dxrun` reaches the daemon through `DXRT_DYNAMIC_IPC_ENDPOINT`,
which must be set in the environment (`/run/dxrt/ipc.sock` on this image).
`--tsv FILE` also writes the per-thread table and every histogram bucket.

## Checking the tool first

    edge-schedwait-validate [--cpu N] [--seconds N]

Runs a sleeper (1 ms sleep, 0.3 ms spin) at nice 19 pinned to one CPU, alone
and then beside a nice-0 CPU hog on the same CPU. It passes when the median
wait is at most 64 us alone and at least 1024 us beside the hog. Example from
an RPi 5 (Cortex-A76, kernel 6.18):

    --- sleeper alone
    # all threads: waits=5910 preempt=15 mean=4.2us p50<=2us p99<=8us max=3862.7us
    --- sleeper beside a CPU hog
    # all threads: waits=386 preempt=2 mean=19501.4us p50<=32768us p99<=32768us max=27587.7us
    RESULT: PASS median wait alone <=2us, beside a hog <=32768us

At equal nice values the hog barely delays the sleeper, because the scheduler
favours tasks waking from sleep; nice 19 gives the sleeper a small share, so
the wait becomes visible. Exit 0 pass, 1 fail, 2 bad usage or setup failure.

## Reading a result

A long wait shows that a thread was ready and did not run; it does not show
that the wait slowed the application. Compare against the application's own
measure (latency, frames per second) with and without the load in question
before drawing a conclusion. `taskset` pins every thread of a process,
including its worker threads, to the given CPUs, so its threads can wait on
each other.

## Exit status and limits

Exit 0 complete, 1 runtime failure, 2 bad usage, 3 load or attach failure
(not root, or no kernel BTF), 4 incomplete (a map filled, the run was
interrupted, or the command was still running at the limit), 5 the command
exited non-zero. Up to 1024 threads, 4096 processes and 4096 pending wakeups
are tracked; a full map is counted in the summary line. A thread is its tid
and start time, so a reused tid gets its own row. The command runs in its own
process group: at the limit, or when the command exits and leaves processes
behind, the group gets SIGTERM and, 2 s later, SIGKILL. Nothing is pinned:
after exit, `bpftool prog show` lists no `sw_*` programs;
`edge-schedwait-validate` checks that by name, so a second `edge-schedwait`
running at the same time fails it.
