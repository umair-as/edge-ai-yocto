# shellcheck shell=bash
# DEEPX DX-M1 (Raspberry Pi 5): run_model single-input latency idle and under
# stream+vm load on the other cores. The card computes from its own memory;
# input and output still cross host DDR and PCIe, so end-to-end latency is the
# compared figure and NPU processing time the witness.

edge_check load.dxm1 cap:load:dxm1 "DX-M1 latency under memory load" chk_load_dxm1

EDGE_LOAD_DXM1_MODEL=${EDGE_LOAD_DXM1_MODEL:-/data/dxm1/model/model.dxnn}
EDGE_LOAD_DXM1_ITERS=${EDGE_LOAD_DXM1_ITERS:-200}
EDGE_LOAD_DXM1_WARMUP=${EDGE_LOAD_DXM1_WARMUP:-5}
# Idle latency bound in ms; the model is operator-staged, so none by default.
EDGE_LOAD_DXM1_IDLE_MAX_MS=${EDGE_LOAD_DXM1_IDLE_MAX_MS:-}

edge_cap_load_dxm1() {
    accel_is dxm1 || return 1
    load_tools_present || return 1
    command -v run_model >/dev/null 2>&1 || { echo "run_model absent (edge-dxm1-runtime)"; return 1; }
    sudo -n test -f "${EDGE_LOAD_DXM1_MODEL}" 2>/dev/null \
        || { echo "no compiled model at ${EDGE_LOAD_DXM1_MODEL} (or sudo -n unavailable)"; return 1; }
}

# dx_values <label>: per-run values of one "  - <label> : N ms" result line
# of run_model -v output on stdin.
dx_values() {
    awk -F: -v l="$1" '{ k = $1; sub(/^[ \t]*-[ \t]*/, "", k); sub(/[ \t]+$/, "", k) }
        k == l { split($2, a, " "); print a[1] }'
}

# aer_count: PCIe AER error reports in a kernel log on stdin: the
# "AER: ... error" summary lines (Correctable, Uncorrectable (Non-Fatal),
# Uncorrectable (Fatal)) and the "PCIe Bus Error:" detail lines.
aer_count() { grep -cE 'AER: .*[Ee]rror|PCIe Bus Error' || true; }

# dx_aer_errors: AER error reports in the kernel log so far; empty when the
# log cannot be read (dmesg_restrict without sudo -n).
dx_aer_errors() {
    local log
    log=$(sudo -n dmesg 2>/dev/null) || return 0
    printf '%s\n' "${log}" | aer_count
}

# dxm1_run <cpu>: run_model as edge-ctr from / (edge-ctr cannot enter the
# caller's home); the env reaches dxrtd's socket as the Quadlet does.
dxm1_run() {
    (cd / && sudo -n -u edge-ctr env DXRT_DYNAMIC_IPC_ENDPOINT=/run/dxrt/ipc.sock \
        taskset -c "$1" run_model -m "${EDGE_LOAD_DXM1_MODEL}" --single -v \
        -l "${EDGE_LOAD_DXM1_ITERS}" -w "${EDGE_LOAD_DXM1_WARMUP}" </dev/null 2>&1)
}

# dxm1_measure <label> <cpu>: sets DX_LAT and DX_NPU ("median p95 n"); a
# short or missing result fails and returns 1. The card's DMA completion
# interrupt (dx-dma_0) fires at least once per inference.
dxm1_measure() {
    local out runs=$((EDGE_LOAD_DXM1_ITERS + EDGE_LOAD_DXM1_WARMUP)) i0 i1 d
    i0=$(irq_count dx-dma_0)
    out=$(dxm1_run "$2")
    i1=$(irq_count dx-dma_0)
    DX_LAT=$(printf '%s\n' "${out}" | dx_values Latency | num_stats)
    DX_NPU=$(printf '%s\n' "${out}" | dx_values 'NPU Processing Time' | num_stats)
    if [ "${DX_LAT##* }" != "${EDGE_LOAD_DXM1_ITERS}" ] || [ "${DX_NPU##* }" != "${EDGE_LOAD_DXM1_ITERS}" ]; then
        fail "$1 run: expected ${EDGE_LOAD_DXM1_ITERS} results, got '${DX_LAT##* }': $(printf '%s\n' "${out}" | grep -m1 -iE 'error|fail|denied|cannot' || printf '%s\n' "${out}" | tail -1)"
        return 1
    fi
    if [ -z "${i0}" ] || [ -z "${i1}" ]; then
        warn "$1: dx-dma_0 interrupt not in /proc/interrupts; ${EDGE_LOAD_DXM1_ITERS} results without a hardware witness"
        return 0
    fi
    d=$((i1 - i0))
    if [ "${d}" -ge "${runs}" ]; then
        pass "$1: dx-dma_0 +${d} over ${runs} runs (the card completed every inference)"
    else
        fail "$1: dx-dma_0 +${d} over ${runs} runs — fewer card completions than inferences"
        return 1
    fi
}

chk_load_dxm1() {
    local busy unit split load_cpus run_cpu workers aer0 aer1 idle_lat idle_npu
    busy=$(load_busy)
    unit=$(ectr_unit_show dxm1-inference.service ActiveState)
    case "$(unit_prop "${unit}" ActiveState)" in
        active | activating) busy="${busy:+${busy}; }dxm1-inference.service is $(unit_prop "${unit}" ActiveState)" ;;
    esac
    systemctl is-active dxrtd.service >/dev/null 2>&1 || busy="${busy:+${busy}; }dxrtd.service is not active"
    if [ -n "${busy}" ]; then
        warn "not measured: ${busy}"
        return
    fi
    split=$(load_cpu_split "$(nproc)")
    if [ -z "${split}" ]; then
        warn "not measured: one CPU, no core left to load"
        return
    fi
    load_cpus=${split% *} run_cpu=${split#* }
    workers=$(($(nproc) - 1))
    info "model ${EDGE_LOAD_DXM1_MODEL}, ${EDGE_LOAD_DXM1_ITERS} single-input runs after ${EDGE_LOAD_DXM1_WARMUP} warmup on CPU ${run_cpu}; load ${workers}x stream + ${workers}x vm (${EDGE_LOAD_VM_BYTES}) on CPU ${load_cpus}"
    aer0=$(dx_aer_errors)

    dxm1_measure idle "${run_cpu}" || return
    idle_lat=${DX_LAT} idle_npu=${DX_NPU}
    load_start "${load_cpus}" "${workers}"
    if ! dxm1_measure loaded "${run_cpu}"; then
        load_stop
        return
    fi
    load_stop

    info "idle   latency median ${idle_lat%% *} ms  p95 $(echo "${idle_lat}" | cut -d' ' -f2) ms  (NPU ${idle_npu%% *} ms)"
    info "loaded latency median ${DX_LAT%% *} ms  p95 $(echo "${DX_LAT}" | cut -d' ' -f2) ms  (NPU ${DX_NPU%% *} ms)"
    load_idle_note "${idle_lat%% *}" "$(echo "${idle_lat}" | cut -d' ' -f2)"
    if [ -n "${EDGE_LOAD_DXM1_IDLE_MAX_MS}" ]; then
        if num_gt "${idle_lat%% *}" "${EDGE_LOAD_DXM1_IDLE_MAX_MS}"; then
            warn "idle latency median ${idle_lat%% *} ms above ${EDGE_LOAD_DXM1_IDLE_MAX_MS} ms"
        else
            pass "idle latency median ${idle_lat%% *} ms within ${EDGE_LOAD_DXM1_IDLE_MAX_MS} ms"
        fi
    fi
    load_verdict "DX-M1 end-to-end" "${idle_lat%% *}" "${DX_LAT%% *}"
    info "NPU processing time ratio $(ratio "${DX_NPU%% *}" "${idle_npu%% *}")x (card-side compute; the rest is host and PCIe)"

    aer1=$(dx_aer_errors)
    if [ -z "${aer0}" ] || [ -z "${aer1}" ]; then
        warn "PCIe AER not checked: kernel log not readable (sudo -n dmesg)"
    elif [ "${aer1}" -eq "${aer0}" ]; then
        pass "no PCIe AER errors during the runs"
    else
        fail "PCIe AER errors during the runs: +$((aer1 - aer0)) (dmesg | grep AER)"
    fi
}
