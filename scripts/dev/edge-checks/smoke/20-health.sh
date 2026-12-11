# shellcheck shell=bash
# System health: no failed units.

edge_check core.health core "System health" chk_health

chk_health() {
    local failed
    failed=$(systemctl --failed --no-legend 2>/dev/null | wc -l)
    if [ "${failed}" -eq 0 ]; then
        pass "no failed units"
    else
        fail "${failed} failed unit(s)"
        systemctl --failed --no-legend | sed 's/^/        /'
    fi

    info "uptime: $(awk '{print int($1)}' /proc/uptime)s, kernel: $(uname -r)"
}
