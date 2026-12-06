# shellcheck shell=bash
# Bring-up tooling shipped in the dev image (packagegroup-edge-hwtools).

edge_check devtools.bringup cap:dev-tools "Bring-up tooling (dev image)" chk_devtools
edge_check devtools.coredump cap:dev-tools "Core dumps captured on /data (dev image)" chk_coredump

edge_cap_dev_tools() {
    case "${EDGE_IMAGE}" in
        *-dev) return 0 ;;
        *) echo "image ${EDGE_IMAGE:-unrecorded} is not a dev image"; return 1 ;;
    esac
}

chk_devtools() {
    local tool
    for tool in dtc fdtdump fdtget tune2fs e2label; do
        if command -v "${tool}" >/dev/null 2>&1; then
            pass "${tool} available at $(command -v "${tool}")"
        else
            warn "${tool} not on PATH"
        fi
    done
}

# coredumpctl info: the Storage line ends in "(present)" once the dump file
# is on disk; "(missing)", "(inaccessible)" or "none" mean it was not kept.
coredump_storage_present() {
    awk '$1 == "Storage:" { found = 1; ok = ($NF == "(present)") } END { exit !(found && ok) }'
}

chk_coredump() {
    local pattern pid info start
    pattern=$(cat /proc/sys/kernel/core_pattern 2>/dev/null)
    case "${pattern}" in
        '|'*systemd-coredump*) pass "core_pattern hands dumps to systemd-coredump" ;;
        *) fail "core_pattern is '${pattern:-unreadable}', not systemd-coredump"; return ;;
    esac
    if ! command -v coredumpctl >/dev/null 2>&1; then
        fail "coredumpctl missing from the dev image"
        return
    fi
    # A throwaway process killed with SIGSEGV leaves one small dump. --since
    # keeps an older dump of a reused PID from matching.
    start=$(date +%s)
    sleep 30 &
    pid=$!
    kill -SEGV "${pid}" 2>/dev/null
    wait "${pid}" 2>/dev/null
    info=""
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        info=$(sudo -n coredumpctl --no-pager -q --since="@$((start - 1))" info "${pid}" 2>/dev/null)
        printf '%s\n' "${info}" | coredump_storage_present && break
        sleep 1
    done
    if printf '%s\n' "${info}" | coredump_storage_present; then
        pass "SIGSEGV dump of pid ${pid} stored ($(printf '%s\n' "${info}" | awk '$1 == "Storage:" { print $2; exit }'))"
    else
        fail "no stored core dump for pid ${pid}: $(printf '%s' "${info}" | grep -E 'Storage:|Signal:' | tr '\n' ' ')"
    fi
}
