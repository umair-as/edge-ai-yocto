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
    out=$(EDGE_CHECK_IDS='nothing.*' edge_main 2>&1); rc=$?
    eq "empty selection exits 2" "$rc/$out" "2/no check id matches EDGE_CHECK_IDS='nothing.*' (--list shows them)"
    # A pattern that matches file names in the cwd still matches ids only.
    mkdir -p "$T/cwd"; : > "$T/cwd/t.zzz"
    eq "selection does not glob files" "$(cd "$T/cwd" && EDGE_CHECK_IDS='t.*' edge_main | grep -c '^== [A-Z]')" 3
    block_end
)

# --- load suite parsers ----------------------------------------------------------

(
    pass=0 fail=0
    . "$EC/lib.sh"
    . "$EC/load/00-load-lib.sh"
    # drpai-runner output as captured on an RZ/V2L, current and older formats.
    run='=== resnet18_onnx ===
  load: 2410.1 ms   warmup: 5   iters: 1000
  Run() latency ms:  min 28.33  median 40.00  mean 41.31  p95 57.77  stddev 7.68
  mac_nmlint IRQ: before=207 after=1212 delta=1005 over 1005 runs (1.00/run) -- NPU confirmed'
    old='  Run() latency ms:  min 187.21  median 187.78  mean 201.80  p95 329.80  stddev 43.01
  mac_nmlint IRQ: before=10 after=65 delta=55'
    eq "latency_field median" "$(printf '%s\n' "$run" | latency_field median)" 40.00
    eq "latency_field p95" "$(printf '%s\n' "$run" | latency_field p95)" 57.77
    eq "latency_field min" "$(printf '%s\n' "$old" | latency_field min)" 187.21
    eq "latency_field no line" "$(printf 'load: 1.0 ms\n' | latency_field median)" ""
    eq "irq_delta" "$(printf '%s\n' "$run" | irq_delta)" 1005
    eq "irq_delta older format" "$(printf '%s\n' "$old" | irq_delta)" 55
    eq "irq_delta absent" "$(printf 'no witness\n' | irq_delta)" ""
    eq "ratio" "$(ratio 40.00 24.90)" 1.61
    eq "ratio empty operand" "$(ratio "" 24.90)" ""
    eq "ratio zero denominator" "$(ratio 40 0)" ""
    if num_gt 2.01 2.00; then ok; else bad "num_gt 2.01 > 2.00"; fi
    if num_gt 1.61 2.00; then bad "num_gt 1.61 > 2.00"; else ok; fi
    eq "cpu split 1" "$(load_cpu_split 1)" ""
    eq "cpu split 2" "$(load_cpu_split 2)" "0 1"
    eq "cpu split 4" "$(load_cpu_split 4)" "0-2 3"
    cat > "$T/interrupts" <<'EOF'
           CPU0       CPU1
 11:     123456     654321     GICv3  27 Level     arch_timer
 86:          0          0     GICv3 473 Level     drpa errint
 87:       2222          5     GICv3 474 Level     drpa mac_nmlint
 88:          3          1     GICv3 475 Level     drpa mac_errint
IPI0:      1000       2000       Rescheduling interrupts
EOF
    eq "irq_count" "$(irq_count 'drpa mac_nmlint' "$T/interrupts")" 2227
    eq "irq_count zero" "$(irq_count 'drpa errint' "$T/interrupts")" 0
    eq "irq_count matches whole words (not mac_errint)" "$(irq_count 'errint' "$T/interrupts")" 0
    eq "irq_count mac_errint" "$(irq_count 'drpa mac_errint' "$T/interrupts")" 4
    eq "irq_count absent" "$(irq_count 'drpa nmlint' "$T/interrupts")" ""
    printf '%s\n' '           CPU0       CPU1       CPU2       CPU3' \
        '152:          0          0          0        415  MIP-MSI-PCI-MSI-0001:01:00.0   0 Edge      dx-dma_0' > "$T/interrupts4"
    eq "irq_count MSI line, 4 CPUs" "$(irq_count dx-dma_0 "$T/interrupts4")" 415
    eq "num_stats" "$(printf '%s\n' 5 1 4 2 3 | num_stats)" "3 5 5"
    eq "num_stats even count" "$(seq 1 20 | num_stats)" "10 19 20"
    eq "num_stats empty" "$(printf '' | num_stats)" ""
    # run_model --single -v output as captured on an RPi 5 with a DX-M1.
    . "$EC/load/20-dxm1.sh"
    dx='modelFile: /data/dxm1/model/model.dxnn
Run model target mode : Single Mode
* Benchmark Result (single input)
  - NPU Processing Time  : 5.619 ms          (Actual NPU core computation time for a single request)
  - Latency              : 8.751 ms          (End-to-end time per request including data transfer and overheads)
  - FPS                  : 112.10            (Overall user-observed inference throughput (inputs/second), reflecting perceived speed)
* Benchmark Result (single input)
  - NPU Processing Time  : 5.621 ms          (Actual NPU core computation time for a single request)
  - Latency              : 8.747 ms          (End-to-end time per request including data transfer and overheads)
  - FPS                  : 112.17            (Overall user-observed inference throughput (inputs/second), reflecting perceived speed)'
    eq "dx_values Latency" "$(printf '%s\n' "$dx" | dx_values Latency | tr '\n' ' ')" "8.751 8.747 "
    eq "dx_values NPU" "$(printf '%s\n' "$dx" | dx_values 'NPU Processing Time' | tr '\n' ' ')" "5.619 5.621 "
    eq "dx_values ignores other keys" "$(printf '%s\n' "$dx" | dx_values Run | wc -l)" 0
    # Kernel AER report lines (drivers/pci/pcie/aer.c) plus boot noise.
    aer='pcieport 0001:00:00.0: AER: enabled with IRQ 40
pcieport 0001:00:00.0: AER: Correctable error message received from 0001:01:00.0
pcieport 0001:00:00.0: AER: Uncorrectable (Non-Fatal) error message received from 0001:01:00.0
pcieport 0001:00:00.0: AER: Uncorrectable (Fatal) error message received from 0001:01:00.0
dx_dma 0001:01:00.0: PCIe Bus Error: severity=Uncorrectable (Fatal), type=Inaccessible, (Unregistered Agent ID)
dx_dma 0001:01:00.0: AER: Corrected error received: 0001:01:00.0'
    eq "aer_count all severities" "$(printf '%s\n' "$aer" | aer_count)" 5
    eq "aer_count boot line only" "$(printf '%s\n' "$aer" | head -1 | aer_count)" 0
    eq "aer_count empty log" "$(printf '' | aer_count)" 0
    block_end
)

# --- invocation forms of the generated scripts --------------------------------

for s in edge-smoke-test.sh edge-verity-check.sh edge-load-check.sh; do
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
