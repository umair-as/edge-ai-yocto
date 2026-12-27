# shellcheck shell=bash
# Hardware watchdog: the SoC driver bound and PID 1 holds the device.
# RuntimeWatchdogUSec reports the configured value even with no device.

edge_check core.watchdog core "Hardware watchdog" chk_watchdog

chk_watchdog() {
    local fds
    if [ ! -c /dev/watchdog0 ]; then
        fail "/dev/watchdog0 missing: no watchdog driver bound (dmesg | grep -i wdt)"
        return
    fi
    if ! fds=$(sudo -n ls -l /proc/1/fd 2>/dev/null); then
        info "/dev/watchdog0 present; no passwordless sudo: PID 1 hold not checked"
        return
    fi
    if printf '%s\n' "${fds}" | grep '/dev/watchdog' >/dev/null; then
        pass "PID 1 holds /dev/watchdog0 (RuntimeWatchdogUSec=$(systemctl show -P RuntimeWatchdogUSec 2>/dev/null))"
    else
        fail "/dev/watchdog0 present but PID 1 does not hold it (edge-watchdog policy)"
    fi
}
