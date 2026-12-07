SUMMARY     = "eBPF bench tools: per-service egress allowlist and activity capture"
DESCRIPTION = "edge-netguard pins a cgroup/connect4 allowlist for systemd BPFProgram=, \
with a probe and a self-cleaning demo; edge-observe is a bounded, read-only \
tracepoint capture of process, file and TCP activity by systemd unit."
HOMEPAGE    = "https://github.com/umair-as/edge-ai-yocto"
SECTION     = "devel"
LICENSE     = "MIT & GPL-2.0-only"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302 \
                    file://${COMMON_LICENSE_DIR}/GPL-2.0-only;md5=801f80980d171dd6425610833a22dbe6"

SRC_URI = " \
    file://netguard.bpf.c \
    file://edge-netguard-ctl.c \
    file://edge-netguard-probe.c \
    file://edge-netguard-demo \
    file://README-netguard.md \
    file://observe.h \
    file://observe.bpf.c \
    file://edge-observe.c \
    file://README-observe.md \
"

DEPENDS = "clang-native bpftool-native libbpf"

S = "${UNPACKDIR}"

# glibc's bits/wordsize.h reports 64 bits only for __aarch64__, which clang's
# BPF target does not define; without it the multilib asm/types.h wrapper
# includes asm/types-32.h, which a 64-bit sysroot lacks.
COMPATIBLE_HOST = "aarch64.*-linux"
# clang does not accept gcc's -fcanon-prefix-map from DEBUG_PREFIX_MAP.
BPF_CFLAGS = "-g -O2 -target bpf -D__aarch64__ -nostdinc -isystem ${STAGING_INCDIR} \
    ${@' '.join(f for f in d.getVar('DEBUG_PREFIX_MAP').split() if f != '-fcanon-prefix-map')}"

do_compile() {
    ${STAGING_BINDIR_NATIVE}/clang ${BPF_CFLAGS} -c ${S}/netguard.bpf.c -o ${B}/netguard.bpf.o
    ${STAGING_SBINDIR_NATIVE}/bpftool gen skeleton ${B}/netguard.bpf.o name netguard_bpf > ${B}/netguard.skel.h
    ${CC} ${CFLAGS} -I${B} ${S}/edge-netguard-ctl.c -o ${B}/edge-netguard-ctl ${LDFLAGS} -lbpf
    ${CC} ${CFLAGS} ${S}/edge-netguard-probe.c -o ${B}/edge-netguard-probe ${LDFLAGS} -lbpf
    ${STAGING_BINDIR_NATIVE}/clang ${BPF_CFLAGS} -c ${S}/observe.bpf.c -o ${B}/observe.bpf.o
    ${STAGING_SBINDIR_NATIVE}/bpftool gen skeleton ${B}/observe.bpf.o name observe_bpf > ${B}/observe.skel.h
    ${CC} ${CFLAGS} -I${B} ${S}/edge-observe.c -o ${B}/edge-observe ${LDFLAGS} -lbpf
}

do_install() {
    install -d ${D}${bindir} ${D}${datadir}/${BPN}
    install -m 0755 ${B}/edge-netguard-ctl ${B}/edge-netguard-probe ${S}/edge-netguard-demo ${D}${bindir}/
    install -m 0755 ${B}/edge-observe ${D}${bindir}/
    install -m 0644 ${S}/README-netguard.md ${S}/README-observe.md ${D}${datadir}/${BPN}/
}

PACKAGES =+ "${PN}-netguard ${PN}-observe"
LICENSE:${PN}-netguard = "MIT & GPL-2.0-only"
FILES:${PN}-netguard = " \
    ${bindir}/edge-netguard-ctl \
    ${bindir}/edge-netguard-probe \
    ${bindir}/edge-netguard-demo \
    ${datadir}/${BPN}/README-netguard.md \
"
RDEPENDS:${PN}-netguard = "bash systemd"

LICENSE:${PN}-observe = "MIT & GPL-2.0-only"
FILES:${PN}-observe = " \
    ${bindir}/edge-observe \
    ${datadir}/${BPN}/README-observe.md \
"
