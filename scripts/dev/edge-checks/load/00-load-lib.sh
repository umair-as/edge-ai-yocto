# shellcheck shell=bash
# Helpers shared by the load modules; registers no check. The parsers are
# pure and covered by scripts/ci/edge-checks-selftest.sh.

# Loaded-to-idle median ratio above which a module warns.
EDGE_LOAD_WARN_RATIO=${EDGE_LOAD_WARN_RATIO:-2.00}
# vm stressor footprint, split across its instances by stress-ng.
EDGE_LOAD_VM_BYTES=${EDGE_LOAD_VM_BYTES:-256M}
# Dead-man: stress-ng stops on its own even if the trap never runs.
EDGE_LOAD_DEADMAN_S=${EDGE_LOAD_DEADMAN_S:-300}
EDGE_LOAD_PID=""

# ---------------- parsers ----------------

# latency_field <field>: value of min|median|mean|p95|stddev from a
# "Run() latency ms:  min X  median Y ..." line on stdin.
latency_field() {
    awk -v f="$1" '/latency ms:/ { for (i = 1; i < NF; i++) if ($i == f) { print $(i + 1); exit } }'
}

# irq_delta: N from the "delta=N" of a runner's IRQ witness line on stdin.
irq_delta() { sed -n 's/.*[^a-z]delta=\([0-9][0-9]*\).*/\1/p' | head -1; }

# num_stats: "<median> <p95> <count>" of the numbers on stdin, one per line
# (nearest-rank); empty when there are none.
num_stats() {
    sort -n | awk '{ v[NR] = $1 } END {
        if (NR == 0) exit
        p = int(NR * 0.95); if (p < NR * 0.95) p++
        printf "%s %s %d\n", v[int((NR + 1) / 2)], v[p], NR
    }'
}

# ratio <num> <den>: num/den to two decimals; empty when either is not a
# positive number.
ratio() {
    awk -v n="$1" -v d="$2" 'BEGIN { if (n + 0 > 0 && d + 0 > 0) printf "%.2f\n", n / d }'
}

# num_gt <a> <b>: 0 when a > b numerically.
num_gt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 > b + 0) }'; }

# load_cpu_split <ncpu>: "<load cpu list> <measure cpu>", the last CPU kept
# for the measurement; empty below two CPUs.
load_cpu_split() {
    [ "$1" -ge 2 ] 2>/dev/null || return 0
    if [ "$1" -eq 2 ]; then echo "0 1"; else echo "0-$(($1 - 2)) $(($1 - 1))"; fi
}

# irq_count <name> [file]: count of the /proc/interrupts line whose action
# name (the line's tail, after a blank) is <name>, summed over CPUs; empty
# when absent. Chip and trigger columns vary by controller, so the name is
# matched from the end.
irq_count() {
    awk -v n="$1" '
        NR == 1 { ncpu = NF; next }
        {
            l = $0; sub(/[ \t\r]+$/, "", l); k = length(l) - length(n)
            if (k < 1 || substr(l, k + 1) != n || substr(l, k, 1) !~ /[ \t]/) next
            s = 0; for (i = 2; i <= ncpu + 1; i++) s += $i; print s; exit
        }
    ' "${2:-/proc/interrupts}" 2>/dev/null
}

# ---------------- load ----------------

# load_tools_present: capability helper for every load module.
load_tools_present() {
    local t
    for t in stress-ng taskset; do
        command -v "${t}" >/dev/null 2>&1 || { echo "${t} absent (dev images ship stress-ng)"; return 1; }
    done
}

# load_busy: prints why the board cannot be measured; empty when idle.
load_busy() {
    pgrep -x stress-ng >/dev/null 2>&1 && echo "another stress-ng is running"
}

# load_start <cpu list> <workers>: one stream and one vm worker per load CPU,
# pinned off the measured CPU. /tmp is tmpfs and writable by every user.
load_start() {
    taskset -c "$1" stress-ng --temp-path /tmp --stream "$2" --vm "$2" \
        --vm-bytes "${EDGE_LOAD_VM_BYTES}" --timeout "${EDGE_LOAD_DEADMAN_S}s" \
        </dev/null >/dev/null 2>&1 &
    EDGE_LOAD_PID=$!
    trap load_stop EXIT
    trap 'load_stop; exit 130' INT
    trap 'load_stop; exit 143' TERM
    trap 'load_stop; exit 129' HUP
    # stress-ng spends its first second allocating and forking workers.
    sleep 3
}

load_stop() {
    [ -n "${EDGE_LOAD_PID}" ] || return 0
    kill -TERM "${EDGE_LOAD_PID}" 2>/dev/null
    wait "${EDGE_LOAD_PID}" 2>/dev/null
    EDGE_LOAD_PID=""
}

# load_idle_note <idle median> <idle p95>: a spread idle run means something
# else ran during it; its numbers are not a baseline.
load_idle_note() {
    num_gt "$(ratio "$2" "$1")" 1.10 \
        && info "idle p95 is $(ratio "$2" "$1")x the median: the idle run was disturbed; rerun before trusting the ratio"
    return 0
}

# load_verdict <label> <idle median> <loaded median>: pass, or warn above
# EDGE_LOAD_WARN_RATIO.
load_verdict() {
    local r
    r=$(ratio "$3" "$2")
    if [ -z "${r}" ]; then
        fail "$1: no latency to compare (idle '${2}', loaded '${3}')"
    elif num_gt "${r}" "${EDGE_LOAD_WARN_RATIO}"; then
        warn "$1: loaded median ${3} ms is ${r}x idle ${2} ms (warn above ${EDGE_LOAD_WARN_RATIO}x)"
    else
        pass "$1: loaded median ${3} ms is ${r}x idle ${2} ms (warn above ${EDGE_LOAD_WARN_RATIO}x)"
    fi
}
