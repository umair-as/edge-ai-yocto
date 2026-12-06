#!/usr/bin/env bash
# Manual target-side profiling; no acceptance threshold or service changes.
set -euo pipefail
set -o noclobber
PATH=$PATH:/usr/sbin:/sbin
export LC_ALL=C

usage() {
    cat <<'EOF'
Usage: dxm1-profile-capture.sh --model FILE --output NEW-DIRECTORY [options]
  --requests N       measured requests per phase (1000)
  --warmup N         warmups per phase (5)
  --run-cpu N        client CPU (3)
  --load-cpus LIST   contention CPUs (0-2)
  --workers N        stream workers and VM workers (3 each)
  --vm-bytes SIZE    total VM allocation (256M)
  --run-timeout S    timeout per client invocation (45)
  --load-timeout S   stress-ng dead-man timeout (90)
  --settle S         load settling interval (3)
  --ipc PATH        DXRT socket (/run/dxrt/ipc.sock)
  --task-clock-unit ns|ms|s  unit for bare perf task-clock output (ns)
Run as root on the target. Raw files and lifecycle events remain after failure.
EOF
}
model='' output='' requests=1000 warmup=5 run_cpu=3 load_cpus=0-2
workers=3 vm_bytes=256M run_timeout=45 load_timeout=90 settle=3
ipc=/run/dxrt/ipc.sock task_clock_unit=ns
while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --model|--output|--requests|--warmup|--run-cpu|--load-cpus|--workers|--vm-bytes|--run-timeout|--load-timeout|--settle|--ipc|--task-clock-unit)
            [ "$#" -ge 2 ] || { usage >&2; exit 2; }
            case "$1" in
                --model) model=$2 ;; --output) output=$2 ;;
                --requests) requests=$2 ;; --warmup) warmup=$2 ;;
                --run-cpu) run_cpu=$2 ;; --load-cpus) load_cpus=$2 ;;
                --workers) workers=$2 ;; --vm-bytes) vm_bytes=$2 ;;
                --run-timeout) run_timeout=$2 ;; --load-timeout) load_timeout=$2 ;;
                --settle) settle=$2 ;; --ipc) ipc=$2 ;;
                --task-clock-unit) task_clock_unit=$2 ;;
            esac
            shift 2 ;;
        *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done
if [ -z "$model" ] || [ -z "$output" ]; then usage >&2; exit 2; fi
for value in "$requests" "$workers" "$run_timeout" "$load_timeout"; do
    [[ $value =~ ^[1-9][0-9]*$ ]] || { echo 'Expected a positive integer' >&2; exit 2; }
done
for value in "$warmup" "$run_cpu" "$settle"; do
    [[ $value =~ ^(0|[1-9][0-9]*)$ ]] || { echo 'Expected a nonnegative integer' >&2; exit 2; }
done
case "$task_clock_unit" in ns|ms|s) ;; *) echo 'Invalid task-clock unit' >&2; exit 2 ;; esac
[[ $load_cpus =~ ^[0-9]+([,-][0-9]+)*$ ]] || { echo 'Invalid load CPU list' >&2; exit 2; }
IFS=, read -r -a ranges <<< "$load_cpus"
for range in "${ranges[@]}"; do
    first=${range%-*} last=${range#*-}
    if ((run_cpu >= 10#$first && run_cpu <= 10#$last)); then
        echo 'Client CPU overlaps contention CPUs' >&2; exit 2
    fi
done
[[ $vm_bytes =~ ^[1-9][0-9]*[kKmMgG]?$ ]] || { echo 'Invalid VM allocation' >&2; exit 2; }
for value in "$model" "$output" "$ipc"; do
    [[ $value != *$'\n'* && $value != *$'\t'* ]] || { echo 'Paths cannot contain tabs/newlines' >&2; exit 2; }
done
[ "$(id -u)" -eq 0 ] || { echo 'Root is required' >&2; exit 2; }
model=$(readlink -f "$model")
[ -r "$model" ] || { echo 'Model is unreadable' >&2; exit 2; }
for command in dxrun dxrt-cli perf stress-ng taskset timeout sha256sum pgrep systemctl vcgencmd; do
    command -v "$command" >/dev/null || { echo "Missing command: $command" >&2; exit 2; }
done
if pgrep -x 'stress-ng|dxrun|run_model' >/dev/null; then
    echo 'Another stressor or inference client is running; not captured' >&2
    exit 2
fi
daemon=$(systemctl show -p MainPID --value dxrtd.service)
if ! [[ $daemon =~ ^[1-9][0-9]*$ ]] || [ "$daemon" -le 1 ]; then
    echo 'dxrtd is not running' >&2; exit 2
fi
taskset -c "$run_cpu" true
taskset -c "$load_cpus" true
mkdir -m 0700 -- "$output"
output=$(readlink -f "$output")
script=$(readlink -f "$0")
cd "$output"
export DXRT_DYNAMIC_IPC_ENDPOINT=$ipc
load_supervisor=''
event() { printf '%s\t%s\t%s\n' "$(cut -d' ' -f1 /proc/uptime)" "$1" "$2" >> events.tsv; }

# The supervisor records natural exits while the client is still running.
stop_load() {
    [ -n "$load_supervisor" ] || return 0
    if [ -f load.pid ] && [ ! -f load.exit ]; then
        local pid
        pid=$(cat load.pid)
        event load_stop_requested "$pid"
        kill -TERM "$pid" 2>/dev/null || true
    fi
    wait "$load_supervisor" 2>/dev/null || true
    load_supervisor=''
}
# shellcheck disable=SC2317
finish() {
    local rc=$?
    trap - EXIT INT TERM HUP
    stop_load
    printf '%s\n' "$rc" > capture.exit
    event capture_exited "$rc"
    echo "Capture exit=$rc; raw output: $output"
    exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
event capture_started "$$"
printf '%s\t%s\n' schema_version 1 requests "$requests" warmup "$warmup" \
    run_cpu "$run_cpu" load_cpus "$load_cpus" workers "$workers" vm_bytes "$vm_bytes" \
    run_timeout_s "$run_timeout" load_timeout_s "$load_timeout" settle_s "$settle" \
    task_clock_unit "$task_clock_unit" model "$model" ipc "$ipc" \
    mode single npu_binding 1 device 0 prime_requests 20 > settings.tsv
sha256sum "$script" > capture-script.sha256
{
    date -Is
    uname -a
    cat /etc/buildinfo
    rauc status
    perf version
    getconf CLK_TCK
    cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor
    taskset -pc "$daemon"
    sha256sum "$model"
} > identity.txt 2>&1
dxrt-cli -s > accelerator-before.txt 2>&1
dmesg > dmesg-before.txt

snapshot() {
    local label=$1 path
    test "$(systemctl show -p MainPID --value dxrtd.service)" = "$daemon"
    cat "/proc/$daemon/stat" > "$label.daemon-stat"
    for path in /proc/"$daemon"/task/*; do
        printf '%s ' "${path##*/}"
        cat "$path/schedstat"
    done > "$label.daemon-schedstat"
    cat /proc/interrupts > "$label.interrupts"
    {
        date -Is
        cat /proc/uptime
        cat /sys/class/thermal/thermal_zone0/temp
        vcgencmd measure_clock arm
        vcgencmd get_throttled
    } > "$label.environment"
}
measure() {
    local label=$1 rc
    event "${label}_started" "$requests"
    snapshot "$label.before"
    printf '%q ' perf stat --no-big-num -o "$label.stat" -e task-clock,cycles,instructions,context-switches,page-faults -- \
        taskset -c "$run_cpu" timeout "$run_timeout" dxrun -m "$model" --single \
        --npu 1 --devices 0 --loops "$requests" --warmup-runs "$warmup" --verbose > "$label.command"
    printf '\n' >> "$label.command"
    set +e
    perf stat --no-big-num -o "$label.stat" \
        -e task-clock,cycles,instructions,context-switches,page-faults -- \
        taskset -c "$run_cpu" timeout "$run_timeout" dxrun -m "$model" --single \
        --npu 1 --devices 0 --loops "$requests" --warmup-runs "$warmup" --verbose > "$label.log" 2>&1
    rc=$?
    set -e
    printf '%s\n' "$rc" > "$label.exit"
    snapshot "$label.after"
    event "${label}_finished" "$rc"
    return "$rc"
}
taskset -c "$run_cpu" timeout "$run_timeout" dxrun -m "$model" --single --npu 1 --devices 0 \
    --loops 20 --warmup-runs "$warmup" --verbose > prime.log 2>&1
sleep "$settle"
measure idle
(
    trap - EXIT INT TERM HUP
    set +e
    taskset -c "$load_cpus" stress-ng --temp-path "$output" --stream "$workers" --vm "$workers" \
        --vm-bytes "$vm_bytes" --timeout "${load_timeout}s" --metrics-brief > load.log 2>&1 &
    pid=$!
    printf '%s\n' "$pid" > load.pid
    event load_started "$pid"
    wait "$pid"
    rc=$?
    event load_exited "$rc"
    printf '%s\n' "$rc" > load.exit
) &
load_supervisor=$!
for _ in {1..100}; do [ -f load.pid ] && break; sleep 0.05; done
[ -f load.pid ] || { echo 'Load failed to start' >&2; exit 1; }
sleep "$settle"
[ ! -f load.exit ] || { echo 'Stressor exited before measurement' >&2; exit 1; }
pgrep -a -P "$(cat load.pid)" > load-workers.before
test "$(wc -l < load-workers.before)" -eq "$((workers * 2))"
measure contention
pgrep -a -P "$(cat load.pid)" > load-workers.after || true
[ ! -f load.exit ] || { echo 'Stressor exited early' >&2; exit 1; }
stop_load
dmesg > dmesg-after.txt
dxrt-cli -s > accelerator-after.txt 2>&1
