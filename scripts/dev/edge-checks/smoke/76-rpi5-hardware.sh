# shellcheck shell=bash
# RPi 5 fan: the cooling policy and the PWM off-mode, which the kernel config
# gates cannot show. Board capabilities come from MACHINE.

edge_check hw.rpi5.fan cap:board:rpi5 "RPi 5 fan cooling" chk_rpi5_fan

edge_cap_board_rpi5() {
    [ "${EDGE_MACHINE}" = raspberrypi5 ] && return 0
    echo "machine is ${EDGE_MACHINE:-unrecorded}"
    return 1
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
