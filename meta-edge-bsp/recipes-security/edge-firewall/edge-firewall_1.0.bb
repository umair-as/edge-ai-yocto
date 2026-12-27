SUMMARY = "Host firewall: drop inbound traffic except SSH"
DESCRIPTION = "nftables input ruleset for every image, loaded before the \
network comes up. It has its own table, so container rules stay separate."
HOMEPAGE = "https://github.com/umair-as/edge-ai-yocto"
SECTION = "net"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = " \
    file://edge-firewall.nft \
    file://edge-firewall.service \
"

S = "${UNPACKDIR}"

inherit allarch systemd

SYSTEMD_SERVICE:${PN} = "edge-firewall.service"

RDEPENDS:${PN} = "nftables"

do_install() {
    install -D -m 0644 ${UNPACKDIR}/edge-firewall.nft ${D}${sysconfdir}/nftables/edge-firewall.nft
    install -D -m 0644 ${UNPACKDIR}/edge-firewall.service \
        ${D}${systemd_system_unitdir}/edge-firewall.service
}

FILES:${PN} = " \
    ${sysconfdir}/nftables/edge-firewall.nft \
    ${systemd_system_unitdir}/edge-firewall.service \
"
