# Manual DX-M1 profiling

Two standalone commands capture and summarize an idle-versus-contention pair.
They measure the current model/runtime; they are outside CI and board acceptance.
There is no latency threshold, performance verdict or automatic follow-up trace.

## Capture on the target

Copy `scripts/dev/dxm1-profile-capture.sh` to the board and run it as root:

```bash
sudo bash /tmp/dxm1-profile-capture.sh \
  --model /data/models/model.dxnn --output /data/dxm1-profile-example
```

The output directory must be new. It is private to root; all raw files remain
there even if the command fails. Archive it from a privileged shell, then copy
the archive to the analysis host. Keep the original archive alongside reports.
The script needs a dev image with DXRT, perf, stress-ng, taskset, timeout and
vcgencmd, a running `dxrtd.service`, and access to daemon scheduler counters.
It refuses an existing stress-ng, dxrun or run_model process.

Defaults match the reference experiment: 1000 measured requests after 5 warmups,
single mode, NPU binding 1/device 0, client CPU3, contention on CPUs0-2 with
three stream and three VM workers, 256 MB total VM allocation. A short priming
run warms the file cache. Each phase uses the same model and client options;
per-request verbose output goes to a file rather than the terminal.

`--help` lists the settings. `--requests`, `--warmup`, `--run-cpu`, `--load-cpus`,
`--workers` and `--vm-bytes` select the experiment. `--run-timeout` bounds each
client invocation (45 seconds); `--load-timeout` is the stress-ng dead-man
timeout (90 seconds); `--settle` controls settling time (3 seconds). The default
IPC endpoint is `/run/dxrt/ipc.sock`; `--ipc` selects another configured socket.
Bare perf task-clock output is interpreted as nanoseconds by default, as in
this image's perf 6.18.65 build; `--task-clock-unit ns|ms|s` records another
build's bare unit. Explicit units in perf output take precedence.

The script preserves the current governor, daemon affinity and thermal policy.
Only its own load process receives a termination signal. The timeout bounds
the load if the capture shell disappears. Signals caught by the shell write a
nonzero `capture.exit`; an uncatchable termination leaves that record missing.

## Summarize offline

After extracting the archive on the host:

```bash
uv run --script scripts/dev/dxm1-profile-summary.py /path/to/capture
```

`--json` produces machine-readable output. The summarizer reads files only;
it does not connect to a board, run inference or modify the raw capture.

The report separates two kinds of measurement:

- **Request latency/NPU distributions:** median and nearest-rank p95 of measured
  request timings. An even-length median averages the middle two observations.
- **Whole-batch time averaged over measured requests:** client CPU, daemon CPU
  and aggregate daemon runqueue wait. These are batch totals divided by the
  request count, including initialization, warmups and teardown; they are not
  per-request CPU measurements or percentiles.

Client CPU comes from perf task-clock. Daemon CPU and runnable wait come from
summed per-thread schedstat deltas; the daemon PID/starttime and thread set must
remain stable within each measurement. Aggregate wait spans daemon threads and
cannot be subtracted directly from request latency. The separate daemon is
outside the client's perf counters. DMA interrupt deltas provide a hardware
witness, not a request-to-interrupt correlation.

Status `complete` describes capture integrity, not acceptable performance.
Missing required records, nonzero exits, incomplete timing counts, counter resets and
missing DMA completions produce a visible `incomplete` report and exit code 2.
The load supervisor records start/exit events while inference runs; an early
load exit or a changed worker set makes the pair incomplete even if all request
timings exist. Reports retain available metrics alongside the integrity issues.
Nonzero throttle flags also make the comparison incomplete for interpretation.

A complete capture requires a valid producer SHA256 record and both client
command records. The summarizer checks that those commands agree with the
hashed model's path and the recorded client CPU, timeout, request/warmup counts,
single mode, NPU binding and device. The client CPU must be outside the recorded
contention CPU ranges. Command records are parsed as data and never executed.
The producer fingerprint is included in the report; it identifies the recorded
producer but does not authenticate the archive or verify its source against an
external trusted copy. Capture integrity does not establish accelerator health
or causal isolation.

Original captures made before lifecycle records require `--legacy-settings FILE`.
That file is a tab-separated settings sidecar containing `requests`, `warmup`
and `task_clock_unit`, plus the known load settings. Its provenance must be
retained separately. Such a summary says `legacy-unverified`: it can reproduce
the recorded metrics but cannot establish producer exit or continuous stressor
coverage from those old files. It never labels an old capture `complete`.

## Recorded evidence

`identity.txt` holds the board/build record, kernel/perf versions, model path
and SHA256, governor, daemon affinity and slot state. `settings.tsv` records
the selected model, request counts, CPU placement, load and timeouts;
`capture-script.sha256` identifies the producer script.

Each phase retains DXRT output, perf output, command, exit status, daemon process
and thread counters, DMA counters and thermal/clock observations. `load.log`,
the before/after worker lists, load PID/exit, `events.tsv` and `capture.exit`
preserve the load lifecycle. Accelerator status and kernel logs bracket the pair.

One idle-first pair under a dynamic governor is not causal isolation. A stable
NPU time with higher request latency localizes the change beyond NPU compute;
client/daemon CPU and runnable wait distinguish possible host contributions.
The measurements do not identify a particular buffer, memory controller or
request-completion wait, and synthetic inputs do not establish model accuracy.

## Tool tests

The focused tests are manual and do not run inference:

```bash
uv run --no-project --with pytest pytest -q scripts/dev/tests/test_dxm1_profile.py
```

Setting `DXM1_PROFILE_REFERENCE` to a directory containing `pair/`,
`legacy-settings.tsv` and `reported-summary.json` also checks every field against
an independently retained reference summary. Raw board captures are not source
fixtures or public artifacts.
