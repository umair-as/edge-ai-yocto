FILESEXTRAPATHS:prepend := "${THISDIR}/${PN}:"

SRC_URI += "file://CVE-2026-10536.patch"

# OE-Core marks HTTP/2 builds unpatched. Let the patch header supply the
# disposition for both target and native builds.
unset CVE_STATUS[CVE-2026-10536]
