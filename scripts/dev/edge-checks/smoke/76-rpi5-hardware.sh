# shellcheck shell=bash
# Board capabilities come from MACHINE, so a missing driver cannot skip a check.

edge_check hw.rpi5.pmu cap:board:rpi5 "RPi 5 PMU" chk_rpi5_pmu
edge_check hw.rpi5.perf cap:board:rpi5:dev "RPi 5 hardware counters" chk_rpi5_perf
edge_check hw.rpi5.fan cap:board:rpi5 "RPi 5 fan cooling" chk_rpi5_fan
edge_check hw.rpi5.v3d cap:board:rpi5 "RPi 5 V3D" chk_rpi5_v3d
edge_check hw.rpi5.mmc cap:board:rpi5 "RPi 5 MMC numbering" chk_rpi5_mmc
edge_check hw.rpi5.tpm cap:board:rpi5:tpm "RPi 5 optional TPM" chk_rpi5_tpm
edge_check hw.rpi5.tpm-stack cap:board:rpi5:tpm "RPi 5 TPM userspace" chk_rpi5_tpm_stack
edge_check hw.rpi5.tpm-tools cap:board:rpi5:tpm:dev "RPi 5 TPM commands" chk_rpi5_tpm_tools

edge_cap_board_rpi5() {
    [ "${EDGE_MACHINE}" = raspberrypi5 ] && return 0
    echo "machine is ${EDGE_MACHINE:-unrecorded}"
    return 1
}

edge_cap_board_rpi5_dev() {
    edge_cap_board_rpi5 && edge_cap_dev_tools
}

# Declaring board:rpi5:tpm in the capability file requires a fitted TPM even
# if probing fails. The board also supports accelerator HATs without a TPM.
edge_cap_board_rpi5_tpm() {
    local root=${1:-}
    edge_cap_board_rpi5 || return 1
    [ -d "${root}/sys/class/tpm/tpm0" ] && return 0
    echo "optional TPM not detected; declare board:rpi5:tpm in the capabilities file to require it"
    return 1
}

edge_cap_board_rpi5_tpm_dev() {
    edge_cap_board_rpi5_tpm "$@" && edge_cap_dev_tools
}

# systemd-analyze has-tpm2 prints one +/- line per layer. firmware is not
# required: it reports EFI/ACPI TPM discovery, which a DT board may lack.
rpi5_has_tpm2_ok() {
    awk '
        /^[+-](driver|system|subsystem|libraries)$/ { state[substr($0, 2)] = substr($0, 1, 1) }
        END {
            exit !(state["driver"] == "+" && state["system"] == "+" &&
                   state["subsystem"] == "+" && state["libraries"] == "+")
        }'
}

# tpm2_getcap properties-fixed: the value line under TPM2_PT_MANUFACTURER.
rpi5_tpm_manufacturer() {
    awk '
        /^TPM2_PT_MANUFACTURER:/ { want = 1; next }
        want && /^[^ ]/ { exit }
        want && $1 == "value:" { gsub(/"/, "", $2); print $2; exit }'
}

# perf stat -x ';': counter value, unit, event, runtime, percentage.
rpi5_perf_counts() {
    awk -F';' '
        $3 == "cycles" || $3 == "instructions" {
            value=$1; gsub(/[[:space:]]/, "", value)
            if (value ~ /^[0-9]+$/ && value + 0 > 0) seen[$3]=1
        }
        END { exit !(seen["cycles"] && seen["instructions"]) }'
}

chk_rpi5_perf() {
    local output
    if ! command -v perf >/dev/null 2>&1; then
        fail "perf missing from the dev image"
        return
    fi
    if output=$(sudo -n env LC_ALL=C timeout 5 perf stat -x ';' -e cycles,instructions -- sleep 0.1 2>&1) \
            && printf '%s\n' "${output}" | rpi5_perf_counts; then
        pass "perf counted nonzero hardware cycles and instructions"
    else
        fail "perf could not count hardware cycles and instructions: ${output}"
    fi
}

# Optional root arguments allow host fixtures without accessing host devices.
chk_rpi5_pmu() {
    local root=${1:-} pmu type
    pmu=${root}/sys/bus/event_source/devices/armv8_cortex_a76
    if [ "$(tr -d '\0' 2>/dev/null < "${root}/proc/device-tree/arm-pmu/compatible")" = arm,cortex-a76-pmu ]; then
        pass "Cortex-A76 PMU declared in the running device tree"
    else
        fail "Cortex-A76 PMU device-tree node missing or incompatible"
    fi
    type=$(cat "${pmu}/type" 2>/dev/null)
    case "${type}" in
        ''|*[!0-9]*) fail "Cortex-A76 hardware PMU event source absent or unreadable" ;;
        *) pass "Cortex-A76 hardware PMU registered (type ${type})" ;;
    esac
}

chk_rpi5_fan() {
    local root=${1:-} zone cdev target hwmon state max pwm trip temp mode
    local cooling=0 control=0 trips=""
    local -A seen_cdev=()
    for zone in "${root}"/sys/class/thermal/thermal_zone*; do
        [ "$(cat "${zone}/type" 2>/dev/null)" = cpu-thermal ] || continue
        temp=$(cat "${zone}/temp" 2>/dev/null)
        info "cpu-thermal temperature: ${temp:-unreadable} mC"
        for trip in "${zone}"/trip_point_*_type; do
            [ "$(cat "${trip}" 2>/dev/null)" = active ] || continue
            temp=$(cat "${trip%_type}_temp" 2>/dev/null)
            trips="${trips}${temp}"$'\n'
        done
        for cdev in "${zone}"/cdev[0-9]*; do
            [ "$(cat "${cdev}/type" 2>/dev/null)" = pwm-fan ] || continue
            target=$(readlink -f "${cdev}" 2>/dev/null)
            [ -n "${target}" ] || continue
            [ -z "${seen_cdev[${target}]:-}" ] || continue
            seen_cdev[${target}]=1
            state=$(cat "${cdev}/cur_state" 2>/dev/null)
            max=$(cat "${cdev}/max_state" 2>/dev/null)
            case "${max}:${state}" in
                4:[0-4]) pass "pwm-fan bound to cpu-thermal (state ${state}/4)"; cooling=1 ;;
                *) fail "pwm-fan cooling state invalid (${state:-?}/${max:-?})" ;;
            esac
        done
    done
    if [ "$(printf '%s' "${trips}" | sort -n | tr '\n' ' ')" = '50000 60000 67500 75000 ' ]; then
        pass "four active fan trips at 50/60/67.5/75 C"
    else
        fail "cpu-thermal fan trip policy differs from 50/60/67.5/75 C"
    fi
    [ "${cooling}" -eq 1 ] || fail "no working pwm-fan cooling device bound to cpu-thermal"
    for hwmon in "${root}"/sys/class/hwmon/hwmon*; do
        [ "$(cat "${hwmon}/name" 2>/dev/null)" = pwmfan ] || continue
        pwm=$(cat "${hwmon}/pwm1" 2>/dev/null)
        # 2 keeps the PWM running at state 0; 1 disables it, and the disabled
        # RP1 line runs the inverted fan at full speed (edge-io-udev rule).
        mode=$(cat "${hwmon}/pwm1_enable" 2>/dev/null)
        [ "${mode}" = 2 ] && pass "pwmfan off-mode keeps the PWM running (pwm1_enable 2)" \
            || fail "pwmfan pwm1_enable is ${mode:-unreadable}, expected 2: the fan runs full speed at state 0"
        case "${pwm}" in
            ''|*[!0-9]*) fail "pwmfan PWM duty unreadable" ;;
            *)
                if [ "${pwm}" -le 255 ]; then
                    pass "pwmfan hwmon available (PWM duty ${pwm}/255)"; control=1
                else
                    fail "pwmfan PWM duty out of range (${pwm})"
                fi ;;
        esac
    done
    [ "${control}" -eq 1 ] || fail "no working pwmfan hwmon control"
    info "fan rotation and thermal response require the separate load test"
}

chk_rpi5_v3d() {
    local root=${1:-} render driver found=0
    for render in "${root}"/sys/class/drm/renderD*; do
        driver=$(readlink -f "${render}/device/driver" 2>/dev/null)
        [ "${driver##*/}" = v3d ] || continue
        found=1
        if [ -c "${root}/dev/dri/${render##*/}" ]; then
            pass "V3D bound with /dev/dri/${render##*/}"
        else
            fail "V3D bound but /dev/dri/${render##*/} missing"
        fi
    done
    [ "${found}" -eq 1 ] || fail "V3D has no bound DRM render device"
}

chk_rpi5_mmc() {
    local root=${1:-} device type card found=0
    device=$(readlink -f "${root}/sys/class/block/mmcblk0/device" 2>/dev/null)
    type=$(cat "${root}/sys/class/block/mmcblk0/device/type" 2>/dev/null)
    case "${device}:${type}" in
        */mmc_host/mmc0/mmc0:*:SD) pass "SD card is mmcblk0 on host mmc0" ;;
        *) fail "mmcblk0 is not an SD card on host mmc0 (${type:-absent})" ;;
    esac
    for card in "${root}"/sys/class/mmc_host/mmc1/mmc1:*; do
        [ "$(cat "${card}/type" 2>/dev/null)" = SDIO ] || continue
        found=1
    done
    [ "${found}" -eq 1 ] && pass "Wi-Fi SDIO card is on host mmc1" \
        || fail "Wi-Fi SDIO card missing from host mmc1"
}

chk_rpi5_tpm() {
    local root=${1:-} node version driver
    for node in tpm0 tpmrm0; do
        [ -c "${root}/dev/${node}" ] && pass "/dev/${node} present" \
            || fail "/dev/${node} missing"
    done
    version=$(cat "${root}/sys/class/tpm/tpm0/tpm_version_major" 2>/dev/null)
    [ "${version}" = 2 ] && pass "TPM version 2" || fail "TPM version is ${version:-unreadable}, expected 2"
    driver=$(readlink -f "${root}/sys/class/tpm/tpm0/device/driver" 2>/dev/null)
    [ "${driver##*/}" = tpm_tis_spi ] && pass "SPI TPM driver bound" \
        || fail "TPM driver is ${driver##*/}, expected tpm_tis_spi"
}

chk_rpi5_tpm_stack() {
    local output mode
    output=$(systemd-analyze has-tpm2 2>&1)
    if printf '%s\n' "${output}" | rpi5_has_tpm2_ok; then
        pass "systemd TPM2 support complete (driver, system, subsystem, libraries)"
    else
        fail "systemd TPM2 support incomplete: $(printf '%s' "${output}" | tr '\n' ' ')"
    fi
    mode=$(stat -c '%U:%G %a' /dev/tpmrm0 2>/dev/null)
    [ "${mode}" = "root:tss 660" ] && pass "/dev/tpmrm0 is root:tss 0660" \
        || fail "/dev/tpmrm0 is ${mode:-missing}, expected root:tss 660"
    mode=$(stat -c '%U:%G %a' /dev/tpm0 2>/dev/null)
    [ "${mode}" = "tss:root 660" ] && pass "/dev/tpm0 is tss:root 0660" \
        || fail "/dev/tpm0 is ${mode:-missing}, expected tss:root 660"
}

# Read-only TPM commands: capability query and RNG output. No hierarchy,
# NV or PCR state is changed.
chk_rpi5_tpm_tools() {
    local caps vendor random output
    if ! command -v tpm2_getcap >/dev/null 2>&1; then
        fail "tpm2-tools missing from the dev image"
        return
    fi
    if caps=$(sudo -n tpm2_getcap properties-fixed 2>&1) \
            && vendor=$(printf '%s\n' "${caps}" | rpi5_tpm_manufacturer) && [ -n "${vendor}" ]; then
        pass "TPM answers capability queries (manufacturer ${vendor})"
    else
        fail "tpm2_getcap properties-fixed failed: $(printf '%s' "${caps}" | head -3 | tr '\n' ' ')"
    fi
    if ! command -v tpm-ops >/dev/null 2>&1; then
        fail "tpm-ops missing from the dev image"
    elif output=$(sudo -n tpm-ops selftest 2>&1) && printf '%s\n' "${output}" | grep -q '^TPM self-test: PASSED'; then
        pass "tpm-ops self-test passed"
    else
        fail "tpm-ops selftest failed: $(printf '%s' "${output}" | grep -v ' INFO ' | head -3 | tr '\n' ' ')"
    fi
    random=$(sudo -n tpm2_getrandom --hex 16 2>&1)
    case "${random}" in
        *[!0-9a-f]*|'') fail "tpm2_getrandom failed: ${random}" ;;
        *) [ "${#random}" -eq 32 ] && pass "TPM RNG returned 16 bytes" \
               || fail "tpm2_getrandom returned ${#random} hex digits, expected 32" ;;
    esac
}
