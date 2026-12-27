RDEPENDS:${PN} += "lvm2"

# Upstream fix for boot-emmc slot hooks (rauc a75bbb2b), merged after
# v1.15.2. Drop the patch and the PR suffix with the first meta-rauc wrynose
# RAUC release that contains it.
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI:append = " file://0001-src-update_handler-fix-assertion-slot-name-failed-er.patch"
# Package revision marks the patched build on the target (rpm -q rauc).
PR:append = ".edge1"

# Limit who may call the root installer over D-Bus, and sandbox its unit.
SRC_URI:append = " \
    file://de.pengutronix.rauc-edge.conf \
    file://20-edge-hardening.conf \
"
do_install:append() {
    install -D -m 0644 ${UNPACKDIR}/de.pengutronix.rauc-edge.conf \
        ${D}${sysconfdir}/dbus-1/system.d/de.pengutronix.rauc-edge.conf
    install -D -m 0644 ${UNPACKDIR}/20-edge-hardening.conf \
        ${D}${sysconfdir}/systemd/system/rauc.service.d/20-edge-hardening.conf
}
FILES:${PN}-service:append = " \
    ${sysconfdir}/dbus-1/system.d/de.pengutronix.rauc-edge.conf \
    ${sysconfdir}/systemd/system/rauc.service.d/20-edge-hardening.conf \
"
