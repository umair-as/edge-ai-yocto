# shellcheck shell=bash
# DRP-AI (RZ/V2L): drpai-runner latency idle and under stream+vm load on the
# other cores, AI-MAC completion witness, DRP-AI error interrupts.

edge_check load.drpai-v2l cap:load:drpai-v2l "DRP-AI latency under memory load" chk_load_drpai

EDGE_LOAD_DRPAI_MODEL=${EDGE_LOAD_DRPAI_MODEL:-/data/drpai/resnet18_onnx}
EDGE_LOAD_DRPAI_LIB=${EDGE_LOAD_DRPAI_LIB:-/data/drpai/lib}
EDGE_LOAD_DRPAI_ITERS=${EDGE_LOAD_DRPAI_ITERS:-200}
EDGE_LOAD_DRPAI_WARMUP=${EDGE_LOAD_DRPAI_WARMUP:-5}
# Idle median bound; the default fits the default model only (ResNet-18
# measures about 25 ms), so another model gets none unless one is given.
if [ -z "${EDGE_LOAD_DRPAI_IDLE_MAX_MS+set}" ] && [ "${EDGE_LOAD_DRPAI_MODEL}" = /data/drpai/resnet18_onnx ]; then
    EDGE_LOAD_DRPAI_IDLE_MAX_MS=27.0
fi

edge_cap_load_drpai_v2l() {
    accel_is drpai-v2l || return 1
    load_tools_present || return 1
    command -v drpai-runner >/dev/null 2>&1 || { echo "drpai-runner absent (packagegroup-edge-ai-test, dev images)"; return 1; }
    sudo -n test -f "${EDGE_LOAD_DRPAI_MODEL}/deploy.so" 2>/dev/null \
        || { echo "no compiled model at ${EDGE_LOAD_DRPAI_MODEL} (or sudo -n unavailable)"; return 1; }
}

# drpai_run <cpu>: drpai-runner as edge-ctr, the production principal, from /
# (edge-ctr cannot enter the caller's home).
drpai_run() {
    (cd / && sudo -n -u edge-ctr env LD_LIBRARY_PATH="${EDGE_LOAD_DRPAI_LIB}" \
        taskset -c "$1" drpai-runner "${EDGE_LOAD_DRPAI_MODEL}" \
        -n "${EDGE_LOAD_DRPAI_ITERS}" -w "${EDGE_LOAD_DRPAI_WARMUP}" </dev/null 2>&1)
}

# drpai_witness <label> <runner output>: every run raised the AI-MAC
# completion IRQ (a whole multiple per run; steps per run are model-specific).
drpai_witness() {
    local runs=$((EDGE_LOAD_DRPAI_ITERS + EDGE_LOAD_DRPAI_WARMUP)) d
    d=$(printf '%s\n' "$2" | irq_delta)
    if [ -n "${d}" ] && [ "${d}" -ge "${runs}" ] && [ $((d % runs)) -eq 0 ]; then
        pass "$1: mac_nmlint +${d} over ${runs} runs (NPU ran every inference)"
    else
        fail "$1: mac_nmlint delta '${d:-?}' over ${runs} runs — not every run reached the NPU"
    fi
}

chk_load_drpai() {
    local busy unit split load_cpus run_cpu workers out_idle out_load
    local idle_med idle_p95 load_med load_p95 err0 merr0 err1 merr1

    busy=$(load_busy)
    unit=$(ectr_unit_show drpai-inference.service ActiveState)
    case "$(unit_prop "${unit}" ActiveState)" in
        active | activating) busy="${busy:+${busy}; }drpai-inference.service is $(unit_prop "${unit}" ActiveState)" ;;
    esac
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
    info "model ${EDGE_LOAD_DRPAI_MODEL}, ${EDGE_LOAD_DRPAI_ITERS} runs after ${EDGE_LOAD_DRPAI_WARMUP} warmup on CPU ${run_cpu}; load ${workers}x stream + ${workers}x vm (${EDGE_LOAD_VM_BYTES}) on CPU ${load_cpus}"

    err0=$(irq_count 'drpa errint'); merr0=$(irq_count 'drpa mac_errint')

    out_idle=$(drpai_run "${run_cpu}")
    idle_med=$(printf '%s\n' "${out_idle}" | latency_field median)
    idle_p95=$(printf '%s\n' "${out_idle}" | latency_field p95)
    if [ -z "${idle_med}" ]; then
        fail "idle run produced no latency: $(printf '%s\n' "${out_idle}" | grep -m1 -iE 'error|fail|denied|cannot' || printf '%s\n' "${out_idle}" | tail -1)"
        return
    fi
    drpai_witness idle "${out_idle}"

    load_start "${load_cpus}" "${workers}"
    out_load=$(drpai_run "${run_cpu}")
    load_stop
    load_med=$(printf '%s\n' "${out_load}" | latency_field median)
    load_p95=$(printf '%s\n' "${out_load}" | latency_field p95)
    if [ -z "${load_med}" ]; then
        fail "loaded run produced no latency: $(printf '%s\n' "${out_load}" | grep -m1 -iE 'error|fail|denied|cannot' || printf '%s\n' "${out_load}" | tail -1)"
        return
    fi
    drpai_witness loaded "${out_load}"

    info "idle   median ${idle_med} ms  p95 ${idle_p95} ms"
    info "loaded median ${load_med} ms  p95 ${load_p95} ms"
    load_idle_note "${idle_med}" "${idle_p95}"
    if [ -n "${EDGE_LOAD_DRPAI_IDLE_MAX_MS:-}" ]; then
        if num_gt "${idle_med}" "${EDGE_LOAD_DRPAI_IDLE_MAX_MS}"; then
            warn "idle median ${idle_med} ms above ${EDGE_LOAD_DRPAI_IDLE_MAX_MS} ms (governor, clocks or runtime changed?)"
        else
            pass "idle median ${idle_med} ms within ${EDGE_LOAD_DRPAI_IDLE_MAX_MS} ms"
        fi
    fi
    load_verdict "DRP-AI" "${idle_med}" "${load_med}"

    err1=$(irq_count 'drpa errint'); merr1=$(irq_count 'drpa mac_errint')
    if [ -z "${err0}${err1}${merr0}${merr1}" ]; then
        warn "DRP-AI error interrupts not found in /proc/interrupts"
    elif [ "${err1:-0}" -eq "${err0:-0}" ] && [ "${merr1:-0}" -eq "${merr0:-0}" ]; then
        pass "no DRP-AI error interrupts (errint, mac_errint) during the runs"
    else
        fail "DRP-AI error interrupts during the runs: errint +$((${err1:-0} - ${err0:-0})), mac_errint +$((${merr1:-0} - ${merr0:-0}))"
    fi
}
