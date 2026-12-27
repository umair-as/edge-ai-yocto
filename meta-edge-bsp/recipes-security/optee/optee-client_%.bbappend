# Opt smarc-rzv2l into meta-arm's optee-client. The base recipe sets
# COMPATIBLE_MACHINE ?= "invalid" (see
# meta-arm/meta-arm/recipes-security/optee/optee.inc:6) and expects
# BSP layers to opt in per machine.
#
# This recipe ships:
#   - libteec.so + tee_client_api.h (CA-side userspace API)
#   - tee-supplicant daemon (handles REE-side service calls from TAs)
#   - tee-supplicant@.service systemd unit (templated, started by udev
#     when /dev/teepriv0 appears)
#   - tee / teepriv / teesuppl system users+groups
#
# ABI: meta-arm pins this to v4.9.0; optee-os here is on the Renesas
# 4.8.0/rz fork. OP-TEE's client-side SMC ABI is stable across minor
# versions — the vendor AI SDK pairs an upstream-master optee-client
# with the same 4.8.0 OP-TEE OS fork, so 4.9 client + 4.8 OS is a
# documented vendor combination.
COMPATIBLE_MACHINE:smarc-rzv2l = "smarc-rzv2l"

# Provide /etc/default/tee-supplicant so the unit's EnvironmentFile= line
# resolves OPTARGS. Without it, systemd prints "Referenced but unset
# environment variable evaluates to an empty string: OPTARGS" at every
# template-instance start.
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI:append = " file://tee-supplicant.default"
SRC_URI:append:smarc-rzv2l = " file://tee-supplicant-data.conf"

do_install:append() {
    install -d ${D}${sysconfdir}/default
    install -m 0644 ${UNPACKDIR}/tee-supplicant.default \
        ${D}${sysconfdir}/default/tee-supplicant
}

FILES:${PN} += "${sysconfdir}/default/tee-supplicant"

# Secure storage lives on /data/tee; the drop-in creates it before the daemon.
do_install:append:smarc-rzv2l() {
    sed -i 's|^OPTARGS=.*|OPTARGS="--fs-parent-path /data/tee"|' \
        ${D}${sysconfdir}/default/tee-supplicant
    grep -q '/data/tee' ${D}${sysconfdir}/default/tee-supplicant || \
        bbfatal "OPTARGS not set in /etc/default/tee-supplicant"
    install -D -m 0644 ${UNPACKDIR}/tee-supplicant-data.conf \
        ${D}${systemd_system_unitdir}/tee-supplicant@.service.d/10-edge-data.conf
}
FILES:${PN}:append:smarc-rzv2l = " ${systemd_system_unitdir}/tee-supplicant@.service.d"
