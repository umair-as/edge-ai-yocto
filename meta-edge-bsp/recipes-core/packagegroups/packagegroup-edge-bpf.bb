SUMMARY     = "eBPF / CO-RE lab userspace tooling"
DESCRIPTION = "bpftool for BTF inspection and BPF program/map introspection, \
the libbpf runtime that CO-RE skeleton loaders link against, and the eBPF \
bench demos; pairs with the kernel BTF enabled by EDGE_ENABLE_BTF_CORE_DEV."
HOMEPAGE    = "https://github.com/umair-as/edge-ai-yocto"
SECTION     = "devel"
LICENSE     = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

# bpftool is built from the kernel source — machine-arch, not allarch. Set
# before inherit so packagegroup.bbclass does not pull in allarch.
PACKAGE_ARCH = "${MACHINE_ARCH}"

inherit packagegroup

RDEPENDS:${PN} = " \
    bpftool \
    libbpf \
    edge-bpf-bench-netguard \
    edge-bpf-bench-observe \
    edge-bpf-bench-schedwait \
"
