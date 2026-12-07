#!/usr/bin/env bash
# Host-only selftest for the on-device check suites (scripts/dev/edge-checks/):
# generated scripts are current, the parsers and the runner behave on
# fixtures, and the three invocation forms (file, `bash -s` on stdin, sourced)
# work. No root, no board.
#
#   scripts/ci/edge-checks-selftest.sh
# Settings such as EDGE_KCONFIG are read by the sourced suite functions.
# shellcheck disable=SC2034
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
EC=$ROOT/scripts/dev/edge-checks
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

pass=0 fail=0
ok()  { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*" >&2; }
# Blocks run in subshells (lib.sh sets -u/pipefail and PATH for itself);
# each hands its counts back through $T/counts.
block_end() { echo "$pass $fail" >> "$T/counts"; exit 0; }
# eq <label> <got> <want>
eq() { if [ "$2" = "$3" ]; then ok; else bad "$1: got '$2', want '$3'"; fi; }

# --- generated scripts are current -------------------------------------------

if "$EC/build.sh" --check; then ok; else bad "generated scripts stale"; fi

# --- parsers -------------------------------------------------------------------

(
    pass=0 fail=0
    . "$EC/lib.sh"
    cat > "$T/buildinfo" <<'EOF'
MACHINE=smarc-rzv2l
EDGE_ACCEL=drpai-v2l
IMAGE_NAME=edge-image-dev-smarc-rzv2l=x
EOF
    eq "buildinfo_get" "$(buildinfo_get MACHINE "$T/buildinfo")" smarc-rzv2l
    eq "buildinfo_get keeps '=' in value" "$(buildinfo_get IMAGE_NAME "$T/buildinfo")" "edge-image-dev-smarc-rzv2l=x"
    eq "buildinfo_get absent key" "$(buildinfo_get EDGE_ALLOW_NO_ACCEL "$T/buildinfo")" ""
    eq "buildinfo_get prefix is not a key" "$(buildinfo_get EDGE "$T/buildinfo")" ""

    cat > "$T/system.conf" <<'EOF'
[system]
compatible=edge-board
bootloader = custom
data-directory=/data/rauc

[keyring]
directory=/etc/rauc/certs
path=/etc/rauc/ca.cert.pem

[slot.rootfs.0]
device=/dev/disk/by-rauc-slot/rootfsA
type=raw
bootname=A

[slot.efi.0]
device=/dev/disk/by-partlabel/esp

[slot.rootfs.1]
bootname=B
device=/dev/disk/by-rauc-slot/rootfsB
EOF
    eq "rauc_conf_get spaces around =" "$(rauc_conf_get "$T/system.conf" system bootloader)" custom
    eq "rauc_conf_get first of keys in file order" "$(rauc_conf_get "$T/system.conf" keyring path directory)" /etc/rauc/certs
    eq "rauc_conf_get section-scoped" "$(rauc_conf_get "$T/system.conf" keyring compatible)" ""
    eq "rauc_conf_get missing file" "$(rauc_conf_get "$T/nope" system bootloader)" ""
    eq "rauc_slot_device A" "$(rauc_slot_device "$T/system.conf" A)" /dev/disk/by-rauc-slot/rootfsA
    eq "rauc_slot_device bootname before device" "$(rauc_slot_device "$T/system.conf" B)" /dev/disk/by-rauc-slot/rootfsB
    eq "rauc_slot_device unknown" "$(rauc_slot_device "$T/system.conf" C)" ""
    eq "rauc_slot_device empty bootname" "$(rauc_slot_device "$T/system.conf" "")" ""

    show=$'ActiveState=inactive\nResult=success\nExecMainStatus=0\nConditionResult=yes\nNRestarts=2'
    eq "unit_prop" "$(unit_prop "$show" NRestarts)" 2
    eq "unit_state unreadable" "$(unit_state_class "")" unreadable
    eq "unit_state completed" "$(unit_state_class "$show")" completed
    eq "unit_state condition" "$(unit_state_class "${show/ConditionResult=yes/ConditionResult=no}")" condition-unmet
    eq "unit_state running" "$(unit_state_class "${show/ActiveState=inactive/ActiveState=activating}")" running
    eq "unit_state active" "$(unit_state_class "${show/ActiveState=inactive/ActiveState=active}")" running
    eq "unit_state failed" "$(unit_state_class "${show/ActiveState=inactive/ActiveState=failed}")" failed
    eq "unit_state inactive+exit-code" "$(unit_state_class "${show/Result=success/Result=exit-code}")" failed

    links=$'  1 lo   loopback carrier  unmanaged\n  2 eth0 ether    off      unmanaged\n  3 eth1 ether    routable configured'
    eq "netlink operational" "$(printf '%s\n' "$links" | netlink_field eth1 4)" routable
    eq "netlink setup" "$(printf '%s\n' "$links" | netlink_field eth0 5)" unmanaged
    eq "netlink absent" "$(printf '%s\n' "$links" | netlink_field end0 4)" ""

    printf 'CONFIG_NF_TABLES=y\nCONFIG_NFT_NAT=m\n# CONFIG_IP_NF_IPTABLES is not set\nCONFIG_IPVLAN=y\nCONFIG_LOCALVERSION="-edge"\r\n' > "$T/config"
    cat > "$T/k.list" <<'EOF'
# nftables-only kernel
CONFIG_NF_TABLES=y
CONFIG_NFT_NAT=y
# CONFIG_IP_NF_IPTABLES is not set
# CONFIG_NETFILTER_XTABLES is not set
# CONFIG_IPVLAN is not set
CONFIG_IP_SET=n
CONFIG_LOCALVERSION="-edge"
EOF
    eq "kconfig_mismatches" "$(kconfig_mismatches "$T/k.list" "$T/config" | tr '\n' ';')" \
        "CONFIG_NFT_NAT y m;CONFIG_IPVLAN n y;"
    eq "kconfig_count" "$(kconfig_count "$T/k.list")" 7
    eq "kconfig_count no list" "$(kconfig_count "$T/none.list")" 0
    block_end
)

# --- check_bind against a stub findmnt -----------------------------------------

mkdir -p "$T/bin"
cat > "$T/bin/findmnt" <<'EOF'
#!/bin/sh
# --target <path> -no <COL>; table in $FINDMNT_TABLE: "<path> <SOURCE> <FSROOT>"
[ "$1" = --target ] || exit 1
awk -v p="$2" -v c="$4" '$1==p { print (c=="SOURCE" ? $2 : $3); f=1 } END { exit !f }' "$FINDMNT_TABLE"
EOF
chmod +x "$T/bin/findmnt"
cat > "$T/mounts" <<'EOF'
/var/log /dev/mmcblk0p5[/log] /log
/home /dev/mmcblk0p5 /
/var/lib/x /dev/sda3[/x] /x
/var/lib/x overlay /
EOF
(
    pass=0 fail=0
    . "$EC/lib.sh"
    . "$EC/smoke/31-binds.sh"
    PATH=$T/bin:$PATH FINDMNT_TABLE=$T/mounts
    export FINDMNT_TABLE
    eq "check_bind match" "$(check_bind /var/log /data/log)" "  PASS  /var/log <- /dev/mmcblk0p5[/log] (fsroot=/log)"
    eq "check_bind wrong fsroot" "$(check_bind /home /data/home)" \
        "  FAIL  /home: fsroot='/' source='/dev/mmcblk0p5' (wanted /data/home / fsroot /home)"
    eq "check_bind nothing mounted" "$(check_bind /var/lib/containers /data/containers)" "  FAIL  /var/lib/containers: nothing mounted"
    eq "check_bind first line of stacked mounts" "$(check_bind /var/lib/x /data/x)" "  PASS  /var/lib/x <- /dev/sda3[/x] (fsroot=/x)"
    block_end
)

# --- kernel config expectation lists -------------------------------------------

mkdir -p "$T/checks"
(
    pass=0 fail=0
    . "$EC/lib.sh"
    . "$EC/smoke/71-kernel-config.sh"
    EDGE_CHECKS_DIR=$T/checks EDGE_KCONFIG=$T/config
    out=$(chk_kernel_config)
    eq "kconfig no list" "$out" "  WARN  no kernel config expectation lists ($T/checks/kernel-config-*.list); check skipped"
    printf 'CONFIG_NF_TABLES=y\n# CONFIG_IP_NF_IPTABLES is not set\n' > "$T/checks/kernel-config-nft.list"
    eq "kconfig holds" "$(chk_kernel_config)" "  PASS  kernel-config-nft.list: 2 kernel config expectations hold"
    printf 'CONFIG_NFT_NAT=y\n# CONFIG_IPVLAN is not set\n' > "$T/checks/kernel-config-more.list"
    out=$(chk_kernel_config)
    eq "kconfig mismatch lines" "$out" "  FAIL  kernel-config-more.list: CONFIG_NFT_NAT is m, expected y
  FAIL  kernel-config-more.list: CONFIG_IPVLAN is y, expected not set
  PASS  kernel-config-nft.list: 2 kernel config expectations hold"
    EDGE_KCONFIG=$T/missing
    eq "kconfig unreadable" "$(chk_kernel_config | sed 's/config-[^)]*)/config-R)/')" \
        "  WARN  kernel config not readable (/proc/config.gz, /boot/config-R); 2 list(s) not checked"
    block_end
)

# --- RPi 5 hardware: expected devices and missing/incorrect state -------------

(
    pass=0 fail=0
    . "$EC/lib.sh"
    . "$EC/smoke/75-devtools.sh"
    . "$EC/smoke/76-rpi5-hardware.sh"
    EDGE_MACHINE=raspberrypi5 EDGE_IMAGE=edge-image-dev
    edge_cap_board_rpi5 && ok || bad "RPi5 capability absent"
    printf '           PID: 1234 (sleep)\n       Storage: /var/lib/systemd/coredump/core.sleep.1000.x.1234.1.zst (present)\n' \
        | coredump_storage_present && ok || bad "present core dump rejected"
    for storage in 'Storage: /var/lib/systemd/coredump/core.x.zst (missing)' 'Storage: none' 'Storage: /var/lib/systemd/coredump/core.x.zst (inaccessible)' 'PID: 1234 (sleep)'; do
        printf '%s\n' "$storage" | coredump_storage_present && bad "core dump accepted: $storage" || ok
    done
    edge_cap_board_rpi5_dev && ok || bad "RPi5 dev capability absent"
    EDGE_MACHINE=smarc-rzv2l
    edge_cap_board_rpi5 >/dev/null && bad "RPi5 checks selected on RZ/V2L" || ok
    EDGE_MACHINE=raspberrypi5 EDGE_IMAGE=edge-image-prod
    edge_cap_board_rpi5_dev >/dev/null && bad "perf selected on prod" || ok

    printf '123;;cycles;100;100.00\n456;;instructions;100;100.00\n' | rpi5_perf_counts && ok || bad "perf positive counters rejected"
    for counters in '0;;cycles;\n456;;instructions;' '123;;cycles;' '<not supported>;;cycles;\n456;;instructions;' '123;;cycles;\n<not counted>;;instructions;'; do
        printf '%b\n' "$counters" | rpi5_perf_counts && bad "perf accepted missing/unsupported/zero counter" || ok
    done

    r=$T/rpi5
    mkdir -p "$r/proc/device-tree/arm-pmu" "$r/sys/bus/event_source/devices/armv8_cortex_a76"
    printf 'arm,cortex-a76-pmu\0' > "$r/proc/device-tree/arm-pmu/compatible"
    printf '7\n' > "$r/sys/bus/event_source/devices/armv8_cortex_a76/type"
    eq "PMU good" "$(chk_rpi5_pmu "$r" | grep -c '  PASS ')" 2
    printf 'arm,wrong-pmu\0' > "$r/proc/device-tree/arm-pmu/compatible"
    eq "PMU wrong compatible" "$(chk_rpi5_pmu "$r" | grep -c '  FAIL ')" 1
    printf 'arm,cortex-a76-pmu\0' > "$r/proc/device-tree/arm-pmu/compatible"
    printf 'unavailable\n' > "$r/sys/bus/event_source/devices/armv8_cortex_a76/type"
    eq "PMU invalid event source" "$(chk_rpi5_pmu "$r" | grep -c '  FAIL ')" 1
    eq "PMU missing" "$(chk_rpi5_pmu "$T/absent" | grep -c '  FAIL ')" 2

    zone=$r/sys/class/thermal/thermal_zone3
    cooling=$r/sys/class/thermal/cooling_device7
    hwmon=$r/sys/class/hwmon/hwmon5
    mkdir -p "$zone" "$cooling" "$hwmon"
    printf 'cpu-thermal\n' > "$zone/type"
    printf '62000\n' > "$zone/temp"
    printf 'pwm-fan\n' > "$cooling/type"
    printf '4\n' > "$cooling/max_state"
    printf '2\n' > "$cooling/cur_state"
    ln -s "$cooling" "$zone/cdev0"
    printf 'pwmfan\n' > "$hwmon/name"
    printf '125\n' > "$hwmon/pwm1"
    printf '2\n' > "$hwmon/pwm1_enable"
    i=0
    for temp in 50000 60000 67500 75000; do
        printf 'active\n' > "$zone/trip_point_${i}_type"
        printf '%s\n' "$temp" > "$zone/trip_point_${i}_temp"
        i=$((i + 1))
    done
    eq "fan good" "$(chk_rpi5_fan "$r" | grep -c '  PASS ')" 4
    printf '1\n' > "$hwmon/pwm1_enable"
    eq "fan off-mode that disables the PWM" "$(chk_rpi5_fan "$r" | grep -c '  FAIL ')" 1
    printf '2\n' > "$hwmon/pwm1_enable"
    for i in 1 2 3 4; do ln -s "$cooling" "$zone/cdev$i"; done
    eq "five thermal maps report one fan" "$(chk_rpi5_fan "$r" | grep -c '  PASS ')" 4
    eq "fan missing" "$(chk_rpi5_fan "$T/absent" | grep -c '  FAIL ')" 3
    printf '50000\n' > "$zone/trip_point_3_temp"
    eq "fan duplicate trip cannot hide missing threshold" "$(chk_rpi5_fan "$r" | grep -c '  FAIL ')" 1
    printf '75000\n' > "$zone/trip_point_3_temp"
    printf '5\n' > "$cooling/cur_state"
    eq "fan cooling state out of range" "$(chk_rpi5_fan "$r" | grep -c '  FAIL ')" 2
    printf '2\n' > "$cooling/cur_state"
    printf '256\n' > "$hwmon/pwm1"
    eq "fan PWM out of range" "$(chk_rpi5_fan "$r" | grep -c '  FAIL ')" 2

    render=$r/sys/class/drm/renderD129
    mkdir -p "$render/device" "$r/dev/dri" "$r/drivers/v3d" "$r/drivers/panfrost"
    ln -s "$r/drivers/v3d" "$render/device/driver"
    ln -s /dev/null "$r/dev/dri/renderD129"
    eq "V3D matches driver rather than render index" "$(chk_rpi5_v3d "$r")" "  PASS  V3D bound with /dev/dri/renderD129"
    ln -sfn "$r/drivers/panfrost" "$render/device/driver"
    eq "another GPU cannot satisfy V3D" "$(chk_rpi5_v3d "$r" | grep -c '  FAIL ')" 1
    eq "V3D missing" "$(chk_rpi5_v3d "$T/absent" | grep -c '  FAIL ')" 1

    sd=$r/sys/class/mmc_host/mmc0/mmc0:0001
    wifi=$r/sys/class/mmc_host/mmc1/mmc1:0001
    mkdir -p "$sd" "$wifi" "$r/sys/class/block/mmcblk0"
    ln -s "$sd" "$r/sys/class/block/mmcblk0/device"
    printf 'SD\n' > "$sd/type"
    printf 'SDIO\n' > "$wifi/type"
    eq "MMC good" "$(chk_rpi5_mmc "$r" | grep -c '  PASS ')" 2
    printf 'MMC\n' > "$sd/type"
    eq "eMMC cannot satisfy SD check" "$(chk_rpi5_mmc "$r" | grep -c '  FAIL ')" 1
    printf 'SD\n' > "$wifi/type"
    ln -sfn "$wifi" "$r/sys/class/block/mmcblk0/device"
    eq "wrong MMC hosts" "$(chk_rpi5_mmc "$r" | grep -c '  FAIL ')" 2
    eq "MMC missing" "$(chk_rpi5_mmc "$T/absent" | grep -c '  FAIL ')" 2

    EDGE_MACHINE=raspberrypi5
    edge_cap_board_rpi5_tpm "$r" >/dev/null && bad "absent TPM auto-selected" || ok
    tpm=$r/sys/class/tpm/tpm0
    mkdir -p "$tpm/device" "$r/drivers/tpm_tis_spi"
    printf '2\n' > "$tpm/tpm_version_major"
    ln -s "$r/drivers/tpm_tis_spi" "$tpm/device/driver"
    ln -s /dev/null "$r/dev/tpm0"
    ln -s /dev/null "$r/dev/tpmrm0"
    edge_cap_board_rpi5_tpm "$r" >/dev/null && ok || bad "present TPM not selected"
    eq "TPM good" "$(chk_rpi5_tpm "$r" | grep -c '  PASS ')" 4
    printf '1\n' > "$tpm/tpm_version_major"
    eq "TPM wrong version" "$(chk_rpi5_tpm "$r" | grep -c '  FAIL ')" 1
    eq "required TPM absent fails" "$(chk_rpi5_tpm "$T/absent" | grep -c '  FAIL ')" 4
    EDGE_IMAGE=edge-image-dev
    edge_cap_board_rpi5_tpm_dev "$r" >/dev/null && ok || bad "TPM tools not selected on dev"
    edge_cap_board_rpi5_tpm_dev "$T/absent" >/dev/null && bad "TPM tools selected without a TPM" || ok
    EDGE_IMAGE=edge-image-prod
    edge_cap_board_rpi5_tpm_dev "$r" >/dev/null && bad "TPM tools selected on prod" || ok
    # Built without tpm2 (the pre-port image), then complete; firmware optional.
    printf 'partial\n+firmware\n+driver\n-system\n+subsystem\n-libraries\n  -libtss2-esys.so.0\n' \
        | rpi5_has_tpm2_ok && bad "has-tpm2 accepted a systemd without TPM2 support" || ok
    printf 'yes\n+firmware\n+driver\n+system\n+subsystem\n+libraries\n  +libtss2-esys.so.0\n' \
        | rpi5_has_tpm2_ok && ok || bad "has-tpm2 rejected complete support"
    printf 'partial\n-firmware\n+driver\n+system\n+subsystem\n+libraries\n' \
        | rpi5_has_tpm2_ok && ok || bad "has-tpm2 required EFI/ACPI firmware discovery"
    printf 'partial\n+firmware\n-driver\n+system\n+subsystem\n+libraries\n' \
        | rpi5_has_tpm2_ok && bad "has-tpm2 accepted a missing driver" || ok
    printf '' | rpi5_has_tpm2_ok && bad "has-tpm2 accepted empty output" || ok
    caps='TPM2_PT_FAMILY_INDICATOR:\n  raw: 0x322E3000\n  value: "2.0"\nTPM2_PT_MANUFACTURER:\n  raw: 0x49465800\n  value: "IFX"\nTPM2_PT_VENDOR_STRING_1:\n  raw: 0x534C4239\n  value: "SLB9"\n'
    eq "TPM manufacturer" "$(printf '%b' "$caps" | rpi5_tpm_manufacturer)" IFX
    eq "TPM manufacturer absent" "$(printf 'TPM2_PT_FAMILY_INDICATOR:\n  value: "2.0"\nTPM2_PT_VENDOR_STRING_1:\n  value: "SLB9"\n' | rpi5_tpm_manufacturer)" ""
    block_end
)

# --- runner: capabilities, selection, results, skip report --------------------

cat > "$T/suite.sh" <<'EOF'
edge_check t.core core "Core" t_core
edge_check t.on cap:feature-on "On" t_on
edge_check t.off cap:feature-off "Off" t_off
edge_check t.noprobe cap:unprobed "No probe" t_on
edge_cap_feature_on() { return 0; }
edge_cap_feature_off() { echo "feature absent"; return 1; }
edge_load_facts() { :; }
t_core() { pass "core ok"; }
t_on() { warn "on ran"; }
t_off() { fail "off ran"; }
EOF
(
    pass=0 fail=0
    . "$EC/lib.sh"
    . "$T/suite.sh"
    EDGE_CHECKS_DIR=$T/nocaps EDGE_CHECK_RESULTS=$T/results
    out=$(edge_main); rc=$?
    eq "runner exit" "$rc" 0
    eq "runner output" "$out" "
== Core ==
  PASS  core ok

== On ==
  WARN  on ran

== Skipped (capability not declared by this image) ==
  t.off: feature absent
  t.noprobe: no probe for capability 'unprobed'

==================== summary ====================
  PASS: 1   WARN: 1   FAIL: 0"
    eq "results file" "$(cat "$T/results")" "t.core	PASS	core ok
t.on	WARN	on ran
t.off	SKIP	feature absent
t.noprobe	SKIP	no probe for capability 'unprobed'"
    EDGE_CHECK_RESULTS=""
    eq "selection" "$(EDGE_CHECK_IDS='t.o*' edge_main | grep -E '^==|PASS|WARN|FAIL' | tr '\n' ';')" \
        "== On ==;  WARN  on ran;== Skipped (capability not declared by this image) ==;==================== summary ====================;  PASS: 0   WARN: 1   FAIL: 0;"
    mkdir -p "$T/caps"; printf 'feature-off\nunprobed\n' > "$T/caps/capabilities"
    out=$(EDGE_CHECKS_DIR=$T/caps edge_main); rc=$?
    eq "capabilities file adds to probes (exit)" "$rc" 1
    eq "capabilities file adds to probes" "$(printf '%s\n' "$out" | grep -E '^  (t\.|PASS |WARN |FAIL )' | tr '\n' ';')" \
        "  PASS  core ok;  WARN  on ran;  FAIL  off ran;  WARN  on ran;"
    out=$(EDGE_CHECKS_DIR=$T/nocaps EDGE_CHECK_IDS='t.off t.noprobe' edge_main 2>&1); rc=$?
    eq "all selected skipped exits 3" "$rc/$(printf '%s\n' "$out" | tail -1)" \
        "3/every selected check was skipped; nothing was verified"
    out=$(EDGE_CHECKS_DIR=$T/nocaps EDGE_CHECK_IDS='t.off t.core' edge_main 2>&1); rc=$?
    eq "one check ran beside a skip exits 0" "$rc" 0
    out=$(EDGE_CHECK_IDS='nothing.*' edge_main 2>&1); rc=$?
    eq "empty selection exits 2" "$rc/$out" "2/no check id matches EDGE_CHECK_IDS='nothing.*' (--list shows them)"
    # A pattern that matches file names in the cwd still matches ids only.
    mkdir -p "$T/cwd"; : > "$T/cwd/t.zzz"
    eq "selection does not glob files" "$(cd "$T/cwd" && EDGE_CHECK_IDS='t.*' edge_main | grep -c '^== [A-Z]')" 3
    block_end
)

# --- invocation forms of the generated scripts --------------------------------

for s in edge-smoke-test.sh edge-verity-check.sh; do
    f=$ROOT/scripts/dev/$s
    a=$(bash "$f" --list); ra=$?
    b=$(bash -s -- --list < "$f"); rb=$?
    eq "$s --list as file" "$ra" 0
    eq "$s --list on stdin" "$rb/$b" "0/$a"
    [ -n "$a" ] && ok || bad "$s --list empty"
    # Sourced: everything defined, nothing run, no output.
    c=$(EDGE_CHECKS_SOURCE_ONLY=1 bash -c '. "$1" && declare -F edge_main >/dev/null && echo defined' _ "$f")
    eq "$s sourced" "$c" defined
    # Every cap: tier has a probe; a missing one would skip its checks silently.
    c=$(EDGE_CHECKS_SOURCE_ONLY=1 bash -c '. "$1"
        for e in "${EDGE_CHECK_REG[@]}"; do
            IFS="|" read -r id tier _ fn <<< "$e"
            declare -F "$fn" >/dev/null || echo "$id: no function $fn"
            case $tier in cap:*) c=${tier#cap:}; declare -F "edge_cap_${c//[^A-Za-z0-9_]/_}" >/dev/null || echo "$id: no probe for $c" ;; esac
        done' _ "$f")
    eq "$s probes and functions" "$c" ""
    # Ids are unique and stable-looking (lowercase dotted).
    eq "$s ids unique" "$(printf '%s\n' "$a" | awk '{print $1}' | sort | uniq -d)" ""
    eq "$s ids well-formed" "$(printf '%s\n' "$a" | awk '{print $1}' | grep -vE '^[a-z0-9-]+(\.[a-z0-9-]+)+$')" ""
done

while read -r p f; do pass=$((pass + p)); fail=$((fail + f)); done < "$T/counts"
[ "$(wc -l < "$T/counts")" -eq 5 ] || bad "a test block did not finish"
echo "edge-checks selftest: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
