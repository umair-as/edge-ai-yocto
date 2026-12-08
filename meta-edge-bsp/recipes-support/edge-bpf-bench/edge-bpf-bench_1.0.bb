SUMMARY     = "eBPF bench tools: egress allowlist, activity capture, run-queue wait"
DESCRIPTION = "edge-netguard pins a cgroup/connect4 allowlist for systemd BPFProgram=, \
with a probe and demo; edge-observe captures process, file and TCP activity by \
systemd unit; edge-schedwait measures per-thread run-queue wait, with a validator."
HOMEPAGE    = "https://github.com/umair-as/edge-bpf-tools"
SECTION     = "devel"
LICENSE     = "MIT"
LIC_FILES_CHKSUM = "file://LICENSE;md5=13410be1caae14890d1c1a981fee4482"

SRC_URI = "git://github.com/umair-as/edge-bpf-tools.git;protocol=https;branch=main"
SRCREV = "0ea533430af676feb81b2a7fbf1ca6b655ed833b"
PV = "1.0+git"

DEPENDS = "clang-native bpftool-native libbpf"

inherit pkgconfig

B = "${WORKDIR}/build"
COMPATIBLE_HOST = "aarch64.*-linux"

EXTRA_OEMAKE = " \
    O=${B} \
    BPF_CLANG=${STAGING_BINDIR_NATIVE}/clang \
    BPFTOOL=${STAGING_SBINDIR_NATIVE}/bpftool \
    BPF_ARCH=aarch64 SYSROOT= BPF_INCLUDEDIR=${STAGING_INCDIR} BPF_MULTIARCH= \
    BPF_DEBUG_PREFIX_MAP='${DEBUG_PREFIX_MAP}' \
    PREFIX=${prefix} BINDIR=${bindir} DATADIR=${datadir} DOCDIR=${datadir}/${BPN} \
"

do_compile() {
    oe_runmake -C ${S} all
}

do_install() {
    oe_runmake -C ${S} DESTDIR=${D} install
}

PACKAGES =+ "${PN}-netguard ${PN}-observe ${PN}-schedwait"
FILES:${PN}-netguard = " \
    ${bindir}/edge-netguard-ctl \
    ${bindir}/edge-netguard-probe \
    ${bindir}/edge-netguard-demo \
    ${datadir}/${BPN}/README-netguard.md \
"
RDEPENDS:${PN}-netguard = "bash bpftool systemd systemd-extra-utils"

FILES:${PN}-observe = " \
    ${bindir}/edge-observe \
    ${datadir}/${BPN}/README-observe.md \
"

FILES:${PN}-schedwait = " \
    ${bindir}/edge-schedwait \
    ${bindir}/edge-schedwait-load \
    ${bindir}/edge-schedwait-validate \
    ${datadir}/${BPN}/README-schedwait.md \
"
RDEPENDS:${PN}-schedwait = "bash bpftool"
