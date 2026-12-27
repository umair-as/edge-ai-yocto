SUMMARY     = "podman + native overlay + netavark networking + rootless"
DESCRIPTION = "Podman with native overlay, netavark, aardvark-dns and pasta \
for rootless networking. The dev profile also includes skopeo and slirp4netns."
HOMEPAGE    = "https://github.com/umair-as/edge-ai-yocto"
SECTION     = "console/utils"
LICENSE     = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

PACKAGE_ARCH = "${MACHINE_ARCH}"

inherit packagegroup

# nftables: netavark is configured with firewall_driver = "nftables"
# (edge-containers-config) and execs the nft binary for every root
# container network; without it `podman run` as root fails with "unable
# to execute nft". Rootless containers (pasta) do not use it.
RDEPENDS:${PN} = " \
    podman \
    conmon \
    crun \
    netavark \
    aardvark-dns \
    nftables \
    passt \
    slirp4netns \
    catatonit \
    skopeo \
    shadow-uidmap \
    edge-containers-config \
    edge-ctr-user \
"

RDEPENDS:${PN}:remove:prod = "slirp4netns skopeo"
